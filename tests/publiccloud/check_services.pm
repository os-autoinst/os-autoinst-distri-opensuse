# SUSE's openQA tests
#
# Copyright 2024 - 2025 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Check public cloud specific services
# Maintainer: QE-C team <qa-c@suse.de>

# waagent.service starts only after guestregister.service finishes, so on Azure we wait for it (poo#205311).

use Mojo::Base 'publiccloud::basetest';
use serial_terminal 'select_serial_terminal';
use registration;
use testapi;
use utils;
use version_utils;
use publiccloud::utils;
use publiccloud::ssh_interactive 'select_host_console';
use Utils::Architectures qw(is_aarch64);

sub run {
    my ($self, $args) = @_;
    select_host_console();

    my $instance = $args->{my_instance};
    my %known_failing_services = (
        'systemd-vconsole-setup' => 'bsc#1249902 - systemd-vconsole-setup.service failed to load',
        augenrules => 'bsc#1250320 - augenrules.service fails at startup on Hardened Images',
        cleanoldsepoldir => 'bsc#1271814 - snapper is intentionally not installed on Public Cloud images',
        guestregister => 'bsc#1264275 - guestregister.service fails to register the instance against the update infrastructure',
        aidecheck => 'bsc#1276228 - gcry_md_enable 3 failed in aidecheck.service',
    );
    $known_failing_services{'audit-rules'} = 'bsc#1266383 - audit-rules.service fails to load b32 rules on aarch64' if is_aarch64;
    $known_failing_services{guestregister} = 'Custom ignore of guestregister via openQA variable' if (get_var('PUBLIC_CLOUD_IGNORE_UNREGISTERED'));
    my $failed_services_output = $instance->ssh_script_output(
        'sudo systemctl --failed --no-legend --plain --no-pager | awk "{print \\$1}"'
    );
    my @failed_services = split /\s+/, $failed_services_output;
    if (!@failed_services) {
        record_info("All SVCs good", "No failed services found.");
    } else {
        my $failed = 0;
        foreach my $service (@failed_services) {
            $service =~ s/\.service//;    # Removes .service if exists
            if (exists($known_failing_services{$service})) {
                my $reference = $known_failing_services{$service};
                record_soft_failure($reference);
            }
            else {
                my $log_output = $instance->ssh_script_output(
                    "sudo journalctl -u $service --no-pager"
                );
                record_info(
                    "Failing services!", "SVC $service FAILED:\n$log_output"
                );
                $failed = 1;
            }
        }
        die('Some services failed to start.') if ($failed);
    }

    # waagent, cloud-init, google agents not available in sle micro <= 5.4, according to bsc#1280068
    unless (is_sle_micro('<=5.4')) {
        if (is_azure) {
            # waagent (Azure Linux VM Agent)
            # guestregister.service takes up to ~60 s on PAYG and waagent starts after it (poo#205311)
            $instance->ssh_script_retry('systemctl is-active waagent.service', retry => 9, delay => 10, die => 0);
            record_info('waagent', $instance->ssh_script_output('systemctl --no-pager --full status waagent*', proceed_on_failure => 1));
            $instance->ssh_assert_script_run('systemctl is-active waagent.service');
        }
        if ((is_azure || is_ec2) && !is_container_host()) {
            # cloud-init
            # cloud-init.target/cloud-config.target only become active once cloud-final has
            # completed, which can still be running when this module executes (poo#204852).
            # Wait for cloud-init to settle first; the exit code is only informational here,
            # actual pass/fail is judged by the is-active checks below and by check_cloudinit.
            my $rc = $instance->ssh_script_run(cmd => 'sudo cloud-init status --wait', timeout => 300);
            if ($rc) {
                my $cloud_final = $instance->ssh_script_output('systemctl --no-pager --full status cloud-init* cloud-final.service', proceed_on_failure => 1);
                record_info('cloud-init', "cloud-init status --wait returned '$rc'\n\n$cloud_final");
            }
            $instance->ssh_assert_script_run('systemctl is-active cloud-init.service');
            $instance->ssh_script_retry('systemctl is-active cloud-init.target', retry => 6, delay => 10);
            $instance->ssh_assert_script_run('systemctl is-active cloud-init-local.service');
            # cloud-config
            record_info('cloud-config', $instance->ssh_script_output('systemctl --no-pager --full status cloud-config*', proceed_on_failure => 1));
            $instance->ssh_assert_script_run('systemctl is-active cloud-config.service');
            $instance->ssh_script_retry('systemctl is-active cloud-config.target', retry => 6, delay => 10);
        }
        if (is_gce) {
            # google-guest-agent & google-osconfig-agent
            record_info('google', $instance->ssh_script_output('systemctl --no-pager --full status google*', proceed_on_failure => 1));
            $instance->ssh_assert_script_run('systemctl is-active google-guest-agent.service');
            $instance->ssh_assert_script_run('systemctl is-active google-osconfig-agent.service');
            $instance->ssh_assert_script_run('systemctl is-active google-oslogin-cache.timer');
            # Wait until google-startup-scripts.service is inactive (exited) with status=0/SUCCESS
            $instance->ssh_script_retry('! systemctl is-active google-startup-scripts.service', retry => 3, delay => 5);
            $instance->ssh_assert_script_run('! systemctl is-failed google-startup-scripts.service');
            # Check that google-shutdown-scripts.service is active (exited)
            $instance->ssh_assert_script_run('systemctl is-active google-shutdown-scripts.service');
        }
    }
    # cloud-netconfig
    # in GCE from 15-SP4 (see bsc#1227507, bsc#1227508)
    unless ((is_sle('<15-SP4') && is_gce) || is_container_host || is_ecs) {
        record_info('cloud-netconfig', $instance->ssh_script_output('systemctl --no-pager --full status cloud-netconfig*', proceed_on_failure => 1));
        $instance->ssh_assert_script_run('systemctl is-enabled cloud-netconfig.service');
        $instance->ssh_assert_script_run('systemctl is-active cloud-netconfig.timer');
    }
}

sub test_flags {
    return {fatal => 0};
}

1;
