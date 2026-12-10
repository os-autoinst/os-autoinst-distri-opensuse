# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Elemental3 helper functions
#
# Maintainer: unified-core@suse.com, ldevulder@suse.com

package elemental3;

use strict;
use warnings;
use Mojo::Base qw(Exporter);
use Mojo::UserAgent;
use Mojo::DOM;
use testapi;
use Carp qw(croak);
use serial_terminal qw(select_serial_terminal);
use utils qw(script_retry script_output_retry validate_script_output_retry);

our @EXPORT = qw(
  collect_k8s_logs
  elemental3_cmd
  elemental3ctl_cmd
  get_artifact_uri
  get_sysext
  get_values
  kubectl_cmd
  split_image_ref
  wait_k8s_state
  wait_kubectl_cmd
  wait_nodes_ready
  wait_on_cmd
  wait_script_output
  wait_serial_or_emergency
);

=head2 collect_k8s_logs

 collect_k8s_logs();

Collect the K8s debug data: pods status, journal of the K8s services and
list of all K8s resources. Use it in the post-fail hooks.

Return 1 if the data is collected. Return 0 if the serial console cannot
be used (e.g. the node is not logged in): nothing is collected then.

=cut

sub collect_k8s_logs {
    # No GUI, easier and quicker to use the serial console
    unless (eval { select_serial_terminal(); 1 }) {
        record_info('Post Fail', "No serial login: ${@}", result => 'softfail');
        return 0;
    }

    # Record the pods status, to find which one is not ready
    record_info('K8s pods', script_output('kubectl get pods -A -o wide 2>&1', proceed_on_failure => 1));

    # Useful to debug K8s starting issues
    foreach my $svc ('k8s-config-installer', 'k8s-resource-installer', 'k3s', 'rke2-server', 'rke2-agent') {
        my $log_file = "/tmp/${svc}_log";
        script_run("journalctl -q -xeu ${svc}.service >${log_file}");
        # Upload only if the file is not empty
        upload_logs($log_file, failok => 1) unless (script_run("[[ -s ${log_file} ]]"));
    }

    # Log all resources for debugging
    # NOTE: only if kubectl is available and the API server answers, otherwise
    #       the error message would be parsed as a list of resources
    my $res_file = '/tmp/k8s_api_resources';
    my @resources;
    @resources = split(/\n/, script_output("cat ${res_file}"))
      if (script_run("kubectl api-resources --verbs=list -o name >${res_file} 2>/dev/null") == 0);
    foreach my $res (@resources) {
        my $log_file = "/tmp/k8s_get_${res}.log";
        script_run("kubectl get ${res} -A --ignore-not-found >${log_file} 2>&1");
        # Upload only if the file is not empty
        upload_logs($log_file, failok => 1) unless (script_run("[[ -s ${log_file} ]]"));
    }

    return 1;
}

=head2 elemental3_cmd

 elemental3_cmd( config_dir => <value>, cmd => <value>, uri => <value>
                 [, timeout => <value> ] );

Execute elemental3 command from container.

=cut

sub elemental3_cmd {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $runtime = get_required_var('CONTAINER_RUNTIMES');

    croak('Missing required argument!') unless (%args);

    # This 'ca_vol' is needed to be able to pull images from internal
    # registry as, for security reasons, internal SUSE CAs are not
    # installed in Elemental CLI container. As the VM image used to
    # generate UnifiedCore OS image has the CAs we can simply use them as-is.
    # NOTE: ':z' is needed because of SELinux!
    my $ca_vol = '--volume /var/lib/ca-certificates:/var/lib/ca-certificates:ro,z --volume /etc/ssl:/etc/ssl:ro,z';

    assert_script_run(
        "$runtime run --rm ${ca_vol} --volume $args{config_dir}:/config:z $args{uri} $args{cmd}",
        timeout => $timeout
    );
}

=head2 elemental3ctl_cmd

 elemental3ctl_cmd( cmd => <value>, uri => <value> [, config_dir => <value> ]
                    [, device => <value> ] [, overlay_dir => <value> ]
                    [, timeout => <value> ] );

Execute elemental3ctl command from container.

=cut

sub elemental3ctl_cmd {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $runtime = get_required_var('CONTAINER_RUNTIMES');

    croak('Missing required argument!') unless (%args);

    # These volumes are needed to be able to pull images from internal
    # registry as, for security reasons, internal SUSE CAs are not
    # installed in OS image container. As the VM image used to generate
    # UnifiedCore OS image has the CAs we can simply use them as-is.
    # NOTE: Run privileged with unconfined_t SELinux domain so elemental3ctl
    # can perform disk partitioning (systemd-repart) and file relabeling (setfiles).
    my $opts = '--privileged --security-opt label=type:unconfined_t';
    $opts .= ' --volume /var/lib/ca-certificates:/var/lib/ca-certificates:ro --volume /etc/ssl:/etc/ssl:ro';

    # Check if specific directories need to be mounted
    $opts .= " --volume $args{config_dir}:/config" if ($args{config_dir});
    $opts .= " --volume $args{overlay_dir}:/extensions" if ($args{overlay_dir});

    # Is device sharing needed?
    $opts .= ' --volume /dev:/dev --volume /run/udev:/run/udev' if ($args{device});

    assert_script_run(
        "$runtime run --rm ${opts} $args{uri} elemental3ctl $args{cmd}",
        timeout => $timeout
    );
}

=head2 get_artifact_uri

 get_artifact_uri( url => <value>, regex => <value>, [arch => <value>,] [dir => <value>,] [prefix => <value>]);

Get URI from registry file.

=cut

sub get_artifact_uri {
    my (%args) = @_;

    croak('Missing required argument!') unless (%args);

    # Define directory to use
    $args{dir} //= '/containers';
    $args{url} .= $args{dir};

    # Define prefix regex to use
    $args{prefix} //= "\\.$args{arch}-.*\\.tar\\.registry\\.txt\$";
    $args{regex} .= $args{prefix};

    my ($fn, $version, $build) = get_values(
        url => $args{url},
        regex => $args{regex}
    );

    # For chart file we don't need to do more
    return ("$args{url}/$fn") if ($args{dir} =~ m/charts/);

    # Update the regex for container image
    my $regex = "pull\\s+\(.*:${version}-${build}\)";

    # Open webpage
    my $res = Mojo::UserAgent->new->get("$args{url}/${fn}")->result;
    if ($res->is_success) {
        # Return the found URI
        return ($1) if ($res->body =~ m/${regex}/);
    }
    else {
        croak("Cannot get '$args{url}/${fn}': " . $res->message);
    }

    # If we reach this point, no match was found
    croak("Could not find any URI matching the regex in '$args{url}'");
}

=head2 get_sysext

 get_sysext( tmpdir => <value>, uri => <value> [, timeout => <value> ] );

Get systemd system extensions from SYSEXT_IMAGES_TO_TEST list and
prepare them to be used by elemental tool.

=cut

sub get_sysext {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);

    croak('Missing required argument!') unless (%args);

    my $overlay_dir = "$args{tmpdir}/overlays";
    my $sysext_dir = "$overlay_dir/etc/extensions";

    record_info('SYSEXT', 'Download and configure systemd system extensions');

    # Create directories
    assert_script_run("mkdir -p $sysext_dir");

    # Get the system extensions
    foreach my $img (split(/,/, get_var('SYSEXT_IMAGES_TO_TEST', ''))) {
        elemental3ctl_cmd(
            cmd => "--debug unpack-image --image ${img} --target /extensions",
            uri => $args{uri},
            overlay_dir => ${sysext_dir},
            timeout => $args{timeout}
        );
    }

    # Return systemd-sysexts file name
    return ($overlay_dir);
}

=head2 get_values

 get_values( url => <value>, regex => <value> );

Get values from filelist webpage based on provided regex.

=cut

sub get_values {
    my (%args) = @_;

    croak('Missing required argument!') unless (%args);

    # If needed add '/' at the end of the URL as without it connection will fail
    $args{url} .= '/' unless $args{url} =~ m{/\z};

    # Open webpage
    my $res = Mojo::UserAgent->new->get($args{url})->result;
    if ($res->is_success) {
        # Extract information from the webpage
        my $dom = Mojo::DOM->new($res->body);

        # Get the first more recent occurence found
        foreach (${dom}->find('a[href]')->reverse->each) {
            my @matches = ($_->{href} =~ /$args{regex}/);
            return ($_->text, @matches) if (@matches);
        }
    }
    else {
        croak("Cannot get '$args{url}': " . $res->message);
    }

    # If we reach this point, no match was found
    croak("Could not find any file matching the regex in '$args{url}'");
}

=head2 kubectl_cmd

 kubectl_cmd( cmd => <value> [, timeout => <value> ] );

Checks for up to B<$timeout> seconds whether kubectl command is executed.
Returns command status if command is successful or die on timeout.

=cut

sub kubectl_cmd {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    croak('Missing required argument <cmd>!') unless $args{cmd};

    return script_retry(
        "kubectl $args{cmd}",
        delay => $delay,
        retry => $retry,
        fail_message => "kubectl command '$args{cmd}' failed!"
    );
}

=head2 split_image_ref

 my ($name, $tag) = split_image_ref( <image reference> );

Split a container image reference into its name and its tag.
A registry port (e.g. 'host:5000/repo:tag') stays in the name.
Returns an empty tag if the reference has no tag.

=cut

sub split_image_ref {
    my ($ref) = @_;

    croak('Missing image reference!') unless (defined $ref && $ref ne '');

    my ($name, $tag) = ($ref =~ m{^(.+?)(?::([^:/]+))?$});
    return ($name, $tag // '');
}

=head2 wait_k8s_state

 wait_k8s_state( regex => <value> [, timeout => <value> ] );

Checks for up to B<$timeout> seconds whether K8s cluster is running.
Returns 0 if cluster is running or croaks on timeout.

=cut

sub wait_k8s_state {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    croak('A regex should be defined!') unless (defined $args{regex} && $args{regex} ne '');

    my $chk_cmd = 'kubectl get pod -A 2>&1';
    return script_retry(
        "$chk_cmd | grep -Eivq '$args{regex}'",
        delay => $delay,
        expect => 1,
        retry => $retry,
        fail_message => "K8s cluster did not reach the required state within $timeout seconds!"
    );
}

=head2 wait_kubectl_cmd

 wait_kubectl_cmd( [ timeout => <value> ] );

Wait for kubectl command to be available.

=cut

sub wait_kubectl_cmd {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    return script_retry(
        'which kubectl',
        delay => $delay,
        retry => $retry,
        fail_message => "kubectl command did not appear within $timeout seconds!"
    );
}

=head2 wait_nodes_ready

 wait_nodes_ready( [ timeout => <value> ] );

Wait for up to B<$timeout> seconds until K8s nodes are ready.
Returns 0 if nodes are ready or die on timeout.

=cut

sub wait_nodes_ready {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    # Use a negative lookahead to ensure 'NotReady' is not in the output.
    # The /s modifier allows '.' to match newline characters.
    return validate_script_output_retry(
        'kubectl get nodes 2>&1',
        qr/^(?!.*\bNotReady\b)/s,
        delay => $delay,
        retry => $retry,
        fail_message => "K8s nodes not ready within $timeout seconds!"
    );
}

=head2 wait_on_cmd

 wait_on_cmd( cmd => <value> [, timeout => <value> ] );

Checks for up to B<$timeout> seconds whether command is executed.
Returns command status if command is successful or die on timeout.

=cut

sub wait_on_cmd {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    croak('Missing required argument <cmd>!') unless $args{cmd};

    return script_retry(
        $args{cmd},
        delay => $delay,
        retry => $retry,
        fail_message => "Command '$args{cmd}' did not appear within $timeout seconds!"
    );
}

=head2 wait_script_output

 wait_script_output( cmd => <value> [, timeout => <value> ] );

Checks for up to B<$timeout> seconds whether command is executed.
Returns command output if successful or die on timeout.

=cut

sub wait_script_output {
    my (%args) = @_;
    my $timeout = bmwqemu::scale_timeout($args{timeout} // 120);
    my $retry = 10;
    my $delay = $timeout / $retry;

    croak('Missing required argument <cmd>!') unless $args{cmd};

    return script_output_retry(
        cmd => $args{cmd},
        delay => $delay,
        retry => $retry,
        fail_message => "Command '$args{cmd}' timed out after $timeout seconds!"
    );
}

=head2 wait_serial_or_emergency

 wait_serial_or_emergency( regexp => <value>, what => <value>, deadline => <value> );

Wait for B<$regexp> on the serial0 output (kernel console ttyS0), until
B<$deadline> (a time in seconds since the epoch, as returned by 'time').
Die if emergency mode shows on the screen, or on timeout. B<$what> describes
the expected output in the error messages.

This reads serial0 only while the current console is not a serial terminal
(for example 'sut'). The serial buffer is cleared at module start and a failed
wait does not move the read offset, so output printed before the call is still
found.

=cut

sub wait_serial_or_emergency {
    my (%args) = @_;

    croak('Missing required argument!') unless ($args{regexp} && $args{what} && $args{deadline});

    while (1) {
        return if wait_serial($args{regexp}, timeout => 10, quiet => 1);
        die "Emergency mode detected while waiting for $args{what}"
          if check_screen([qw(emergency-mode emergency-shell)], 1);
        die "Timeout waiting for $args{what}" if time > $args{deadline};
    }
}

1;
