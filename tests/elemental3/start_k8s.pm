# Copyright 2023-2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Test installation and boot of Elemental OS image.
#
# Maintainer: unified-core@suse.com, ldevulder@suse.com

use Mojo::Base 'opensusebasetest';
use testapi;
use lockapi;
use elemental3;
use serial_terminal qw(select_serial_terminal);
use utils qw(file_content_replace validate_script_output_retry);
use Mojo::File qw(path);
use Carp qw(croak);

=head2 prepare_test_framework

 prepare_test_framework( arch => <value>, k8s => <value> );

Prepare for K8s tests to be done with ECM's distro-test-framework.
It can be executed on different architectures and K8s distributions.

=cut

sub prepare_test_framework {
    my (%args) = @_;
    my $hostname = script_output('hostnamectl hostname');

    croak('Arch should be defined!') unless (defined $args{arch} && $args{arch} ne '');
    croak('K8s should be defined!') unless (defined $args{k8s} && $args{k8s} ne '');

    # Define architecture
    my $arch;
    $arch = 'arm' if ($args{arch} eq 'aarch64');
    $arch = 'amd64' if ($args{arch} eq 'x86_64');

    # Only needed on first master node
    if ($hostname eq 'node01') {
        # Get some informations from the cluster
        my ($k8s_version) = script_output('kubectl version') =~ /[Ss]erver.*:\s*(.*)/;
        my $k8s_yaml = "/etc/rancher/$args{k8s}/$args{k8s}.yaml";

        # We have to use this dirty workaround, as the result of this command
        # is way too big for 'file_content_replace' function
        assert_script_run("sed 's/127\.0\.0\.1/$hostname/g' $k8s_yaml | base64 -w0 > /tmp/k8s.config");

        # Get number of nodes
        my $nb_server_nodes = script_output('kubectl get nodes --no-headers | wc -l');
        my $nb_worker_nodes = script_output(
            q@kubectl get nodes --no-headers | awk 'BEGIN {N=0} $3=="agent" {N++} END {print N}'@
        );
        $nb_server_nodes -= $nb_worker_nodes;

        # Framework configuration files
        foreach my $file ('/tmp/env', '/tmp/tfvars') {
            assert_script_run(
                "curl -sf -o $file "
                  . data_url('elemental3/test-framework/' . path($file)->basename)
            );
            file_content_replace(
                $file, '--sed-modifier' => 'g',
                '%ARCH%' => $arch,
                '%ACCESS_KEY%' => '/root/.ssh/id_rsa',
                '%FQDN%' => $hostname,
                '%K8S%' => $args{k8s},
                '%K8S_VERSION%' => $k8s_version,
                '%NB_SERVER_NODES%' => $nb_server_nodes,
                '%NB_WORKER_NODES%' => $nb_worker_nodes
            );

            # Dirty workaround, see above for more details
            assert_script_run("sed -E \"s|%K8S_CONFIG%|\$(</tmp/k8s.config)|\" -i $file");
        }
    }

    # Tells the master that it can download the files
    barrier_wait('FILES_READY');

    # mutex_lock/unlock are used to avoid a sporadic crash with
    #  next 'barrier_wait' when master stopped too quickly
    mutex_lock('wait_nodes') if ($hostname eq 'node01');

    # Record K8s status (we want all, stderr as well)
    record_info('K8s status', script_output('kubectl get pod -A 2>&1')) unless ($hostname eq 'node04');

    # Wait for tests to be executed on master node
    barrier_wait('TEST_FRAMEWORK_DONE');
    mutex_unlock('wait_nodes') if ($hostname eq 'node01');
}

sub run {
    my ($self) = @_;
    my $arch = get_required_var('ARCH');
    my $k8s = get_required_var('K8S');
    my $k8s_dir = "/etc/rancher/$k8s";
    my $default_timeout = 120;
    my $long_timeout = 1800;

    # Skip the test with if the OS image is not generated with 'customize'
    unless (check_var('TESTED_CMD', 'customize')) {
        record_info('SKIP', 'Skip test - No K8s installed in basic container image');
        $self->result('skip');
        return;
    }

    # No GUI, easier and quicker to use the serial console
    select_serial_terminal();

    # Wait for system to be in running state
    # NOTE: a lot of things are done through systemd at firstboot,
    #       so this is why we have to wait quite a long time.
    validate_script_output_retry(
        'systemctl is-system-running',
        sub { m/running/ },
        retry => 45,
        delay => $default_timeout,
        die => 1,
        fail_message => 'systemd not in running state!'
    );
    barrier_wait('WAIT_SYSTEMD_RUNNING') if (get_var('CLUSTER_TYPE') =~ /(singlenode|multinode)/);

    # Cannot be defined with the other variables, as we need terminal access
    my $hostname = get_var('HOSTNAME', script_output('hostnamectl hostname'));

    # Wait for K8s directory and configuration file to appear
    wait_on_cmd(cmd => "test -d $k8s_dir", timeout => $default_timeout);
    wait_on_cmd(cmd => "test -f $k8s_dir/$k8s.yaml", timeout => $default_timeout) unless ($hostname eq 'node04');

    # Record K8s configuration files
    record_info("$k8s_dir config files", "ls -l $k8s_dir; echo; cat $k8s_dir/*");

    # Wait for kubectl command to be available
    wait_kubectl_cmd(timeout => $long_timeout);

    unless ($hostname eq 'node04') {
        # Check K8s status
        wait_k8s_state(regex => 'status.*restarts|[0-9]/[0-9].*running|[0-9]/[0-9].*completed', timeout => $long_timeout);

        # Record K8s status (we want all, stderr as well)
        record_info('K8s status', script_output('kubectl get pod -A 2>&1'));

        # Wait until node(s) is/are in Ready state
        wait_nodes_ready(timeout => $long_timeout);

        # Record K8s version/nodes
        record_info('K8s version/nodes', script_output('kubectl version; kubectl get nodes -o wide'));

        # Record K8s services
        record_info('K8s services', script_output('kubectl get services -A'));

        # Check toolkit version
        record_info('Elemental version', script_output('elemental3ctl version'));

        # Check that test namespace has been created
        kubectl_cmd(cmd => 'get namespace openqa-ns', timeout => $default_timeout);
        record_info('Test Namespace creation', 'Namespace created!');
    }

    # Only in single-node/multi-node tests
    prepare_test_framework(arch => $arch, k8s => $k8s)
      if (get_var('CLUSTER_TYPE') =~ /(singlenode|multinode)/);
}

sub post_fail_hook {
    my ($self) = @_;

    record_info(__PACKAGE__ . ':' . 'post_fail_hook');

    # No GUI, easier and quicker to use the serial console
    select_serial_terminal();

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

    # Execute the common part
    $self->SUPER::post_fail_hook;
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;
