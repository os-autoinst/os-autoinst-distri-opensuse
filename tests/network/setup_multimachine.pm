# SUSE's openQA tests
#
# Copyright 2016-2020 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Test preparing the static IP and hostname for simple multimachine tests
# Maintainer: Pavel Dostal <pdostal@suse.cz>

use Mojo::Base 'consoletest';
use testapi;
use lockapi;
use mm_network 'setup_static_mm_network';
use utils qw(zypper_call permit_root_ssh set_hostname ping_size_check);
use Utils::Systemd qw(disable_and_stop_service systemctl check_unit_file);
use version_utils qw(is_sle is_opensuse is_transactional);
use serial_terminal 'select_serial_terminal';

sub run {
    my ($self) = @_;
    my $hostname = get_var('HOSTNAME');
    my $is_server = ($hostname =~ /server|master/);

    if ($is_server) {
        barrier_create 'MM_SETUP_DONE', 2;
        barrier_create 'MM_SETUP_PING_CHECK_DONE', 2;
        mutex_create 'barrier_setup_mm_done';
    }
    mutex_wait 'barrier_setup_mm_done';

    select_serial_terminal;
    # Do not use external DNS for our internal hostnames
    assert_script_run('echo "10.0.2.101 server master" >> /etc/hosts');
    assert_script_run('echo "10.0.2.102 client minion" >> /etc/hosts');

    # Configure static network, disable firewall
    disable_and_stop_service($self->firewall) if check_unit_file($self->firewall);
    disable_and_stop_service('apparmor', ignore_failure => 1);

    # Configure the static internal network
    setup_static_mm_network($is_server ? '10.0.2.101/24' : '10.0.2.102/24');

    # Set the hostname to identify both minions
    set_hostname $hostname;

    # Make sure that PermitRootLogin is set to yes
    # This is needed only when the new SSH config directory exists
    # See: poo#93850
    permit_root_ssh();

    barrier_wait 'MM_SETUP_DONE';
    ping_size_check('server') unless $is_server;
    if (is_transactional) {
        # The resolver is not reliable right away even after all network
        # configuration is done and package installation will fail with
        # "Could not resolve host".
        # https://bugzilla.suse.com/show_bug.cgi?id=1297376
        my $host = 'updates.suse.com';
        my $required_successes = 5;
        my $consecutive_successes = 0;
        my $deadline = time + 180;
        while ($consecutive_successes < $required_successes && time < $deadline) {
            my $ret = script_run("timeout -k 5 10 getent ahosts $host >/dev/null", timeout => 25);
            $consecutive_successes = (defined $ret && $ret == 0) ? $consecutive_successes + 1 : 0;
            sleep 2;
        }
        if ($consecutive_successes < $required_successes) {
            record_info('network', script_output('cat /etc/resolv.conf; ip route show', proceed_on_failure => 1));
            die "Name resolution of $host is not stable after the network setup";
        }
    }
    barrier_wait 'MM_SETUP_PING_CHECK_DONE';
}

sub test_flags {
    return {fatal => 1, milestone => 0};
}

1;

