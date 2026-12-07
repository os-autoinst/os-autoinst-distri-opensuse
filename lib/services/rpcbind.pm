# SUSE's openQA tests
#
# Copyright 2019-2022 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Package for rpcbind service tests
#
# Maintainer: Alynx Zhou <alynx.zhou@suse.com>

package services::rpcbind;
use base 'opensusebasetest';
use testapi;
use utils;
use strict;
use warnings;

my $service_type = 'Systemd';
my $nfs_server = 'nfs-server';

sub install_service {
    # rpcbind needs nfs-server for testing.
    zypper_call('in rpcbind');
    zypper_call('in nfs-kernel-server');
}

sub check_install {
    assert_script_run("rpm -q rpcbind");
    assert_script_run("rpm -q nfs-kernel-server");
}

sub config_service {
    assert_script_run("mkdir -p /rpcbindtest");
    assert_script_run("echo '/rpcbindtest *(ro,root_squash,sync,no_subtree_check)' >> /etc/exports");
    assert_script_run("echo 'nfs is working' > /rpcbindtest/test");
}

sub enable_service {
    common_service_action('rpcbind.socket', $service_type, 'enable');
    common_service_action($nfs_server, $service_type, 'enable');
}

sub start_service {
    common_service_action('rpcbind.socket', $service_type, 'start');
    common_service_action($nfs_server, $service_type, 'start');
}

sub stop_service {
    common_service_action($nfs_server, $service_type, 'stop');
    common_service_action('rpcbind.service', $service_type, 'stop');
    # nfsdcld busy-loops after nfs-server stops on kernel 7.3.7+ and
    # floods the serial console, breaking later modules. Stop it explicitly
    # (bsc#1293799).
    systemctl('stop nfsdcld.service', ignore_failure => 1);
}

sub check_enabled {
    common_service_action('rpcbind.socket', $service_type, 'is-enabled');
    common_service_action($nfs_server, $service_type, 'is-enabled');
}

sub check_service {
    common_service_action('rpcbind.socket', $service_type, 'is-enabled');
    common_service_action('rpcbind.socket', $service_type, 'is-active');
    common_service_action($nfs_server, $service_type, 'is-enabled');
    common_service_action($nfs_server, $service_type, 'is-active');
}

sub check_function {
    assert_script_run("rpcinfo");
    # Wait for updated rpcinfo.
    sleep(5);
    assert_script_run('rpcinfo | grep nfs');
    assert_script_run('mkdir -p /tmp/nfs');
    assert_script_run('mount -t nfs localhost:/rpcbindtest /tmp/nfs');
    sleep(3);
    assert_script_run('grep working /tmp/nfs/test');
    assert_script_run('umount -f /tmp/nfs');
}

# Check rpcbind service before and after migration.
# Stage is 'before' or 'after' system migration.
sub full_rpcbind_check {
    my (%hash) = @_;
    my ($stage, $type) = ($hash{stage}, $hash{service_type});
    $service_type = $type;
    $nfs_server = 'nfsserver' if ($type eq 'SystemV');
    if ($stage eq 'before') {
        install_service();
        config_service();
        enable_service();
        check_enabled();
        start_service();
    }
    check_service();
    check_function();
}

1;
