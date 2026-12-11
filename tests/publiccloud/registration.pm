# SUSE's openQA tests
#
# Copyright 2019-2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: cloud-regionsrv-client
# Summary: Register addons in the remote system
#   Registration is in registration_lifecycle test module
#
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'publiccloud::basetest';
use version_utils;
use registration;
use testapi;
use utils;
use publiccloud::utils;
use publiccloud::zypper qw(pc_pkg_call pc_wait_quit);
use publiccloud::ssh_interactive "select_host_console";
use File::Basename 'basename';

sub run {
    my ($self, $args) = @_;

    select_host_console();    # select console on the host, not the PC instance

    pc_wait_quit($args->{my_instance});
    check_dns($args->{my_instance}, die => !check_var('PUBLIC_CLOUD_SLES4SAP', '1'));
    # Unified instance registration for BYOS and OnDemand. Run registercloudguest unconditionally when PUBLIC_CLOUD_FORCE_REGISTRATION is set.
    if (is_byos() || get_var('PUBLIC_CLOUD_FORCE_REGISTRATION')) {
        registercloudguest($args->{my_instance});
    } elsif (is_ondemand()) {
        $args->{my_instance}->wait_for_guestregister();
    }


    # https://progress.opensuse.org/issues/196370 workaround for a known issue on 15-SP5
    if (is_sle('=15-SP5')) {
        pc_pkg_call($args->{my_instance}, "update -y", retry => 10, delay => 60, timeout => 1800);
        $args->{my_instance}->softreboot(timeout => 3600);
    }

    pc_wait_quit($args->{my_instance});
    register_addons_in_pc($args->{my_instance});
    pc_wait_quit($args->{my_instance});
    # Double confirm system is correctly registered, and quit earlier if anything wrong
    # see bsc#1253777, we may need have to rerun the failed job in this case
    record_info('Check registration status');
    # bsc#1246995: the system can be dropped from SCC shortly after a successful
    # registration. SUSEConnect -s then returns 67 and retrying cannot help, so
    # clean up and register once more instead of waiting out the retry loop.
    if ($args->{my_instance}->ssh_script_run(cmd => "sudo SUSEConnect -s") == 67) {
        record_info('Registration lost', 'SUSEConnect -s returned 67, the system is gone from SCC. Re-registering.');
        $args->{my_instance}->ssh_script_run(cmd => 'sudo SUSEConnect --cleanup', timeout => 180);
        registercloudguest($args->{my_instance});
    }
    # Workaround for sporadic issue 'System management is locked by the application with pid xxx (/usr/bin/zypper)'
    $args->{my_instance}->ssh_script_retry(cmd => "sudo SUSEConnect -s", retry => 10, delay => 60);
    my $reg_status = $args->{my_instance}->ssh_script_output("sudo SUSEConnect -s");
    die "System is not correctly registered" if ($reg_status =~ /Not Registered/m);
    # Since SLE 15 SP6 CHOST images don't have curl and we need it for testing
    if (is_sle('>15-SP5') && is_container_host()) {
        pc_pkg_call($args->{my_instance}, "in --force-resolution -y curl");
    }
}

sub test_flags {
    return {fatal => 1};
}

1;
