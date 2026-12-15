# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Upgrade K8s manifest (OS and K8s images)
#
# Maintainer: unified-core@suse.com, ldevulder@suse.com

use Mojo::Base 'opensusebasetest';
use testapi;
use elemental3;
use serial_terminal qw(select_serial_terminal);
use utils qw(file_content_replace script_retry);

sub run {
    my ($self) = @_;
    my $arch = get_required_var('ARCH');
    my $k8s = get_required_var('K8S');
    my $k8s_version_prefix = get_required_var('K8S_VERSION_PREFIX');
    my $totest_path = get_required_var('TOTEST_PATH');
    my $timeout = bmwqemu::scale_timeout(300);
    my $long_timeout = bmwqemu::scale_timeout(900);

    # Add static hosts if needed
    # TODO: use a support-server to add a DNS server with internal LAN access?
    my $static_hosts = script_output('sed -n \'/^# BEGIN_STATIC_HOSTS$/,/^# END_STATIC_HOSTS$/p\' /etc/hosts | grep -v ^#');
    if ($static_hosts ne '' && $k8s eq 'rke2') {
        my $ns = '-n kube-system';
        my $configmap = 'rke2-coredns-rke2-coredns';
        my $yaml_file = 'coredns-configmap.yaml';
        my $s = ' ' x 4;

        # Remove the last newline and replace the other ones with '@', otherwise sed will fail
        chomp($static_hosts);
        $static_hosts =~ s/\R/@/g;
        $static_hosts = '@' . ${static_hosts};

        # Get the configmap to patch
        kubectl_cmd(cmd => "${ns} get configmap ${configmap} -o yaml >${yaml_file}");
        assert_script_run(
            "sed -i -e 's/\\(\\.:53.*\\)/\\1\\n${s}${s}hosts {${static_hosts}\\n${s}${s}${s}fallthrough\\n${s}${s}}/' -e 's/@/\\n${s}${s}${s}/g' ${yaml_file}"
        );

        # Apply the patch
        # NOTE: kubectl_cmd cannot be used for the 'rollout status' command!
        kubectl_cmd(cmd => "${ns} apply -f ${yaml_file}");
        kubectl_cmd(cmd => "${ns} rollout restart deployment -l k8s-app=kube-dns");
        assert_script_run("kubectl ${ns} rollout status deployment -l k8s-app=kube-dns", timeout => $timeout);
    }

    my $uri = get_var('CONTAINER_IMAGE_TO_TEST', '');
    $uri = get_artifact_uri(
        url => $totest_path,
        arch => $arch,
        regex =>
          ".*${k8s}-manifest-\(${k8s_version_prefix}.*\)-\(.*\)"
    ) if check_var('CONTAINER_IMAGE_TO_TEST', '');
    my ($url, $version) = split(/:/, $uri);
    record_info('Upgrade URI', "url: ${url} / version: ${version}");

    # Add an upgrade plan
    my $upgrade_file = 'upgrade-manifest.yaml';
    assert_script_run(
        "curl -sf -o ${upgrade_file} "
          . data_url("elemental3/${upgrade_file}")
    );
    file_content_replace(
        $upgrade_file,
        '%MANIFEST_URL%' => "$url",
        '%MANIFEST_VERSION%' => "$version"
    );
    # Force the LCM image from the LCM upgrade phase, only if LCM_REGISTRY is
    # defined. Without it, the release LCM runs the next phases (e.g. it starts
    # the OS upgrade) before the LCM charts are patched below.
    # NOTE: 'spec' is the last block of the Release, so the
    #       'componentConfiguration' block can be added at the end of the file
    if (my $lcm_registry = get_var('LCM_REGISTRY')) {
        my $lcm_file = 'upgrade-manifest-lcm.yaml';
        assert_script_run("curl -sf -o ${lcm_file} " . data_url("elemental3/${lcm_file}"));
        file_content_replace(
            $lcm_file,
            '%LCM_REGISTRY%' => $lcm_registry,
            # Image tag, not a chart version: 'latest' can be used here
            '%LCM_TAG%' => get_var('LCM_TAG', 'latest')
        );
        assert_script_run("cat ${lcm_file} >>${upgrade_file}");
    }
    record_info('Upgrade Plan', script_output("cat ${upgrade_file}"));

    # Record the versions before the upgrade, to check them after it
    my $versions_before = get_versions();
    record_info('Versions before', format_versions($versions_before));

    # Apply upgrade plan. Keep the kubectl output in a file so the error
    # message is available in the logs when the apply fails
    my $apply_log = 'upgrade-manifest-apply.log';
    my $apply_ok = eval { kubectl_cmd(cmd => "apply -f ${upgrade_file} >${apply_log} 2>&1"); 1 };
    record_info('Upgrade apply', script_output("cat ${apply_log}", proceed_on_failure => 1));
    die $@ unless $apply_ok;
    record_info('Upgrade Plan status', script_output('kubectl get release upgrade-manifest -o yaml 2>&1'));

    # Force the LCM version, only if LCM_REGISTRY is defined. This is done only
    # after the LCM upgrade phase: this phase sets the LCM HelmCharts to the
    # charts and version of the release manifest, so an earlier patch would be
    # overwritten.
    # NOTE: LCM_REGISTRY is the full image repository, as in generate_image.pm
    if (my $lcm_registry = get_var('LCM_REGISTRY')) {
        # Without LCM_TAG, use the newest chart version and its appVersion as
        # image tag: Helm does not accept 'latest' as a chart version, and an
        # empty image tag makes the chart use its appVersion
        my $lcm_tag = get_var('LCM_TAG', '');
        my $version = $lcm_tag ? "\"${lcm_tag}\"" : 'null';
        # Charts are published in a 'charts' tree next to the 'containers' one:
        #   <prj>/containers/<path>/<name> => <prj>/charts/<path>/charts/<name>
        my $chart_registry = get_var('LCM_CHART_REGISTRY');
        unless ($chart_registry) {
            ($chart_registry = $lcm_registry) =~ s{/containers/(.*)/[^/]+$}{/charts/$1/charts}
              or die "Cannot find the LCM charts path from '${lcm_registry}', set LCM_CHART_REGISTRY!";
        }

        # Patch as soon as the LCM upgrade phase is done, to limit what the
        # release LCM does before the forced one takes over
        script_retry(
            q{kubectl get release upgrade-manifest -o jsonpath='{.status.conditions[?(@.type=="LCMUpgraded")].status}' | grep -qx True},
            delay => 2,
            retry => int($timeout / 2),
            fail_message => 'LCM upgrade phase did not complete'
        );
        # The LCM image that runs the next phases: if it is already the forced
        # one, the 'componentConfiguration' of the Release works
        record_info('LCM after LCM phase', script_output(q{kubectl get deployment -n elemental-system elemental-lifecycle-manager -o jsonpath='{.spec.template.spec.containers[0].image}'}));
        # The CRDs chart has to match the LCM version as well
        foreach my $chart ('elemental-lifecycle-manager-crds', 'elemental-lifecycle-manager') {
            my $set = ($chart eq 'elemental-lifecycle-manager')
              ? ", \"set\": {\"image.repository\": \"${lcm_registry}\", \"image.tag\": \"${lcm_tag}\"}"
              : '';
            kubectl_cmd(
                cmd => "patch helmchart ${chart} -n kube-system --type merge -p "
                  . "'{\"spec\": {\"chart\": \"oci://${chart_registry}/${chart}\", "
                  . "\"insecureSkipTLSVerify\": true, \"version\": ${version}${set}}}'"
            );
        }
        record_info('LCM charts patched',
            "charts: oci://${chart_registry} / image: ${lcm_registry} / version: " . ($lcm_tag || 'newest chart, image tag is its appVersion'));
    }

    # Select SUT for bootloader
    select_console('sut');

    # OS upgrade is done automatically as well as the reboot after upgrade.
    # Use the reboot as the sign that the upgrade progresses: polling the
    # Release status on the serial terminal fails when the node goes down.
    # NOTE: the last kernel lines before the reset ('reboot: Restarting system')
    #       are not always visible on the serial console, so also accept the
    #       systemd-shutdown messages.
    unless (wait_serial(qr/systemd-shutdown\[\d+\]:|reboot: Restarting system/, timeout => $long_timeout)) {
        # No reboot: the node is still up, so record the LCM state to explain why
        select_serial_terminal();
        record_info('Upgrade stuck', script_output(
                'kubectl get release upgrade-manifest -o yaml 2>&1; '
                  . 'kubectl get pods -n elemental-system -o wide 2>&1; '
                  . 'kubectl get events -n elemental-system --sort-by=.lastTimestamp 2>&1 | tail -n 50; '
                  . 'kubectl logs -n elemental-system deploy/elemental-lifecycle-manager --tail=200 2>&1',
                proceed_on_failure => 1));
        die 'Node did not reboot for the OS upgrade';
    }

    # The release 'status.version' is only set once all the upgrade phases
    # (OS, K8s and Helm charts) are completed, so the VM has to reboot first
    # before we can expect the upgrade to be done
    $self->wait_boot(bootloader_time => $long_timeout, textmode => 1, nologin => 1);

    # Set default root password
    $testapi::password = get_required_var('TEST_PASSWORD');

    # No GUI, easier and quicker to use the serial console
    select_serial_terminal();

    # Wait for the upgrade to be fully applied: status.version is only set once
    # the OS, K8s and Helm chart phases are all done
    wait_on_cmd(
        cmd => "test -n \"\$(kubectl get release upgrade-manifest -o jsonpath={.status.version})\"",
        timeout => $long_timeout
    );

    # Check K8s status
    # NOTE: the upgrade job pod that runs when the node reboots for the OS
    #       upgrade stays in 'Unknown' state, its job retries in a new pod
    wait_k8s_state(
        regex => 'status.*restarts|[0-9]/[0-9].*running|[0-9]/[0-9].*completed|^cattle-system\s+apply-\S+\s+[0-9]/[0-9]\s+unknown',
        timeout => $long_timeout
    );

    # Check upgrade status after reboot
    my $upgrade_version = script_output('kubectl get release upgrade-manifest -o jsonpath={.status.version}');
    record_info('Upgrade version', "Expected '${version}', got '${upgrade_version}'");
    die "Upgrade version mismatch: expected '${version}', got '${upgrade_version}'"
      unless ($upgrade_version eq $version);

    # Check that all the components have been upgraded
    my $versions_after = get_versions();
    record_info('Versions after', format_versions($versions_after));
    check_versions($versions_before, $versions_after);

    # Record upgrade status
    record_info('Upgrade done', "Upgrade to version '${upgrade_version}' done successfully!");
    record_info('Upgrade status', script_output('kubectl get release upgrade-manifest -o yaml 2>&1'));
}

# Get the versions of the components that the upgrade changes
sub get_versions {
    my %versions;

    # OS: the snapshot used to boot, the kernel and the Elemental tools
    $versions{os_snapshot} = script_output(q{grep -o 'snapshots/[0-9]*' /proc/cmdline | cut -d/ -f2});
    $versions{kernel} = script_output('uname -r');
    $versions{elemental} = script_output('elemental3ctl version');

    # K8s: the kubelet version of each node, as '<node>=<version>' lines
    $versions{k8s} = script_output(q{kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}={.status.nodeInfo.kubeletVersion}{"\n"}{end}'});

    # LCM: the controller image, and the version of all the Helm charts
    $versions{lcm} = script_output(q{kubectl get deployment -n elemental-system elemental-lifecycle-manager -o jsonpath='{.spec.template.spec.containers[0].image}'});
    $versions{charts} = script_output(q{kubectl get helmcharts -A -o custom-columns=NAME:.metadata.name,VERSION:.spec.version --no-headers | sort});

    # Helm: the revision of each release, it changes even if the chart
    # version does not, so it shows if a chart has been redeployed
    $versions{helm} = script_output(q{kubectl get secrets -A -l owner=helm -o custom-columns=NAME:.metadata.name --no-headers | sort});
    # Helm: the chart actually deployed for each Helm managed Deployment, as
    # the HelmChart version can be empty (newest chart used)
    $versions{deployed_charts} = script_output(q{kubectl get deployments -A -l app.kubernetes.io/managed-by=Helm -o custom-columns='NAME:.metadata.name,CHART:.metadata.labels.helm\.sh/chart' --no-headers | sort});

    return \%versions;
}

sub format_versions {
    my ($versions) = @_;
    return join("\n", map { "$_:\n$versions->{$_}\n" } sort keys %$versions);
}

# Get the target version of a system-upgrade-controller plan created by LCM
sub get_plan_version {
    my ($prefix) = @_;
    my $plans = script_output(q{kubectl get plans.upgrade.cattle.io -n cattle-system -o jsonpath='{range .items[*]}{.metadata.name}={.spec.version}{"\n"}{end}'});
    my ($version) = $plans =~ /^\Q$prefix\E\S*=(\S+)$/m;
    return $version // '';
}

sub check_versions {
    my ($before, $after) = @_;
    my @errors;

    # OS: the node must boot on the new snapshot created by the OS upgrade.
    # There is no OS version tag, but the Elemental tools version must change
    push @errors, "OS: node still boots on snapshot $before->{os_snapshot}"
      if ($after->{os_snapshot} eq $before->{os_snapshot});
    push @errors, "OS: Elemental version is still $before->{elemental}"
      if ($after->{elemental} eq $before->{elemental});

    # K8s: all the nodes must run the target version of the K8s upgrade plan
    my $k8s_target = get_plan_version('elemental-kubernetes-');
    if ($k8s_target eq '') {
        push @errors, 'K8s: no upgrade plan found';
    } else {
        foreach my $node (split(/\n/, $after->{k8s})) {
            my ($name, $version) = split(/=/, $node);
            push @errors, "K8s: node $name runs $version, expected $k8s_target"
              unless ($version eq $k8s_target);
        }
    }

    # Report the changes of all components, the LCM and Helm charts targets
    # are only in the release manifest so they are logged but not compared
    my $report = "OS target: " . get_plan_version('elemental-os-') . "\nK8s target: $k8s_target\n\n";
    foreach my $key (sort keys %$after) {
        my ($old, $new) = ($before->{$key}, $after->{$key});
        if ($old eq $new) {
            # Show the value only if it fits on one line
            $report .= ($new =~ /\n/) ? "$key (unchanged)\n" : "$key (unchanged): $new\n";
        } elsif ($old =~ /\n/ || $new =~ /\n/) {
            # Multi-line value: only show the removed and added lines
            my %old_lines = map { $_ => 1 } split(/\n/, $old);
            my %new_lines = map { $_ => 1 } split(/\n/, $new);
            $report .= "$key (changed):\n";
            $report .= "  - $_\n" foreach (grep { !$new_lines{$_} } split(/\n/, $old));
            $report .= "  + $_\n" foreach (grep { !$old_lines{$_} } split(/\n/, $new));
        } else {
            $report .= "$key (changed):\n  before: $old\n  after: $new\n";
        }
    }
    record_info('Versions check', $report . (@errors ? "\nErrors:\n" . join("\n", @errors) : ''), result => (@errors ? 'fail' : 'ok'));
    die join("\n", 'Upgrade did not update all components:', @errors) if @errors;
}

sub post_fail_hook {
    my ($self) = @_;

    record_info(__PACKAGE__ . ':' . 'post_fail_hook');

    # No GUI, easier and quicker to use the serial console. If the console
    # cannot be used (e.g. the node is not logged in), record it and skip the
    # diagnostics that need a shell
    my $logged_in = eval { select_serial_terminal(); 1 };
    unless ($logged_in) {
        record_info('Post Fail', "No serial login: ${@}", result => 'softfail');
        return $self->SUPER::post_fail_hook;
    }

    # Useful to debug K8s starting issues
    foreach my $svc ('k8s-config-installer', 'k8s-resource-installer', 'k3s', 'rke2-server', 'rke2-agent') {
        my $log_file = "/tmp/${svc}_log";
        script_run("journalctl -xeu $svc.service >$log_file");
        # Upload only if the file is not empty
        upload_logs($log_file, failok => 1) unless (script_run("[[ -s $log_file ]]"));
    }

    # Log all resources for debugging
    # NOTE: only if kubectl is available and the API server answers, otherwise
    #       the error message would be parsed as a list of resources
    my $res_file = '/tmp/k8s_api_resources';
    my @resources;
    @resources = split(/\n/, script_output("cat $res_file"))
      if (script_run("kubectl api-resources --verbs=list -o name >$res_file 2>/dev/null") == 0);
    foreach my $res (@resources) {
        my $log_file = "/tmp/k8s_get_${res}.log";
        script_run("kubectl get $res -A --ignore-not-found >$log_file 2>&1");
        # Upload only if the file is not empty
        upload_logs($log_file, failok => 1) unless (script_run("[[ -s $log_file ]]"));
    }

    # Check upgrade status
    record_info('Post Fail Upgrade', script_output('kubectl get release upgrade-manifest -o yaml 2>&1', proceed_on_failure => 1));

    # Check the LCM and K8s state: pods (image pulls, crashes) and recent events (webhook errors)
    record_info('Post Fail Pods', script_output('kubectl get pods -A -o wide 2>&1', proceed_on_failure => 1));
    record_info('Post Fail Events', script_output('kubectl get events -A --sort-by=.lastTimestamp 2>&1 | tail -n 50', proceed_on_failure => 1));

    # Execute the common part
    $self->SUPER::post_fail_hook;
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;
