# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Upgrade K8s manifest (OS and K8s images)
#
# Maintainer: unified-core@suse.com, ldevulder@suse.com

use Mojo::Base 'opensusebasetest';
use testapi;
use elemental3;
use serial_terminal qw(select_serial_terminal);
use utils qw(file_content_replace);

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
    record_info('Upgrade Plan', script_output("cat ${upgrade_file}"));

    # Apply upgrade plan. Keep the kubectl output in a file so the error
    # message is available in the logs when the apply fails
    my $apply_log = 'upgrade-manifest-apply.log';
    my $apply_ok = eval { kubectl_cmd(cmd => "apply -f ${upgrade_file} >${apply_log} 2>&1"); 1 };
    record_info('Upgrade apply', script_output("cat ${apply_log}", proceed_on_failure => 1));
    die $@ unless $apply_ok;
    record_info('Upgrade Plan status', script_output('kubectl get release upgrade-manifest -o yaml 2>&1'));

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

    # Record upgrade status
    record_info('Upgrade done', "Upgrade to version '${upgrade_version}' done successfully!");
    record_info('Upgrade status', script_output('kubectl get release upgrade-manifest -o yaml 2>&1'));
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
