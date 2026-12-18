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

# poo#211907: distinguish "the update server serves repositories" from "it knows the system".
# A 401 on /connect/systems together with a working repository refresh means the system
# record is missing upstream of the repository path.
sub probe_registration {
    my ($instance) = @_;
    my $out = eval {
        $instance->ssh_script_output(
            cmd => 'set +e; sudo cat /etc/SUSEConnect; grep susecloud /etc/hosts; '
              . 'sudo zypper -n --gpg-auto-import-keys ref -f; sudo SUSEConnect -s 2>&1; echo "rc=$?"',
            timeout => 600, apply_graceful_timeout => 1);
    };
    record_info('Registration probe', defined $out ? $out : "probe failed: $@");
}

sub run {
    my ($self, $args) = @_;
    my $instance = $self->{my_instance} = $args->{my_instance};

    select_host_console();    # select console on the host, not the PC instance

    pc_wait_quit($args->{my_instance});
    check_dns($args->{my_instance}, die => !check_var('PUBLIC_CLOUD_SLES4SAP', '1'));
    # Unified instance registration for BYOS and OnDemand. Run registercloudguest unconditionally when PUBLIC_CLOUD_FORCE_REGISTRATION is set.
    if (is_byos() || get_var('PUBLIC_CLOUD_FORCE_REGISTRATION')) {
        # poo#211907: the boot-time unit registers without a registration code, fails on BYOS and then
        # deregisters what it created, so wait for it to finish and let that deregistration settle.
        $args->{my_instance}->ssh_script_retry(cmd => '! systemctl is-active --quiet guestregister', retry => 24, delay => 5, die => 0);
        my $settle = get_var('PUBLIC_CLOUD_REGISTRATION_SETTLE', 0);
        sleep $settle if $settle;
        registercloudguest($args->{my_instance});
    } elsif (is_ondemand()) {
        $args->{my_instance}->wait_for_guestregister();
    }
    probe_registration($instance);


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
    # Workaround for sporadic issue 'System management is locked by the application with pid xxx (/usr/bin/zypper)'
    # Every attempt is recorded: exit code 67 alone cannot tell a 401 from any other API error (poo#211907)
    my $reg_status = '';
    for my $attempt (1 .. 10) {
        $reg_status = $instance->ssh_script_output(cmd => '{ sudo SUSEConnect -s 2>&1; echo "rc=$?"; } || true');
        record_info("SUSEConnect -s attempt $attempt", $reg_status);
        last if ($reg_status =~ /^rc=0$/m);
        sleep 60 unless ($attempt == 10);
    }
    die "System is not correctly registered: $reg_status" if ($reg_status !~ /^rc=0$/m || $reg_status =~ /Not Registered/m);
    # Since SLE 15 SP6 CHOST images don't have curl and we need it for testing
    if (is_sle('>15-SP5') && is_container_host()) {
        pc_pkg_call($args->{my_instance}, "in --force-resolution -y curl");
    }
}

sub post_fail_hook {
    my ($self) = @_;
    if (exists($self->{my_instance})) {
        probe_registration($self->{my_instance});
        my $diag = eval {
            $self->{my_instance}->ssh_script_output(
                cmd => q{set +e; sudo ss -tnp; ps auxf | grep -E 'registercloudguest|SUSEConnect|zypper' | grep -v grep; }
                  . q{sudo journalctl -u guestregister.service --no-pager -n 100},
                timeout => 120, apply_graceful_timeout => 1);
        };
        record_info('Registration diagnostics', defined $diag ? $diag : "diagnostics failed: $@");
    }
    $self->SUPER::post_fail_hook();
}

sub test_flags {
    return {fatal => 1};
}

1;
