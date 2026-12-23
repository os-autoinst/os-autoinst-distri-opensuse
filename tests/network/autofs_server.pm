# SUSE's openQA tests
#
# Copyright 2019-2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: nfs-kernel-server nfs-client
# Summary: It shares a dir via nfs for autofs testing, and another dir
#          for testing nfsidmap functionality.
# - If opensuse, enables repository 1 (zypper modifyrepo -e 1) and refresh
# - Install package nfs-kernel-server
# - Create directory /tmp/nfs/server
# - Create file "file.txt" inside above directory with contents "It worked"
# - Add "/tmp/nfs/server *(ro)" to end of /etc/exports
# - Start nfs-server
# - Run "systemctl --no-pager status nfs-server", check output for
# "Active:\s*active"
# - Run "echo N > /sys/module/nfsd/parameters/nfs4_disable_idmapping"
# - Install nfsidmap
# - Restart service nfs-idmapd
# - Clear nfsidmap keyring "nfsidmap -c || true"
# - Add user tux "useradd -m -d /var/mnt/tux tux"
# - Write "Hi tux" to /var/mnt/tux/tux.txt
# - Run "chown tux:users" to /var/mnt/tux/tux.txt
# - Append "/var/mnt/tux *(ro)" to /etc/exports
# - Run "cat /etc/exports"
# - Restart nfs-server
# - Call AUTOFS_SUITE_READY
# - Call AUTOFS_FINISHED
# Maintainer: Antonio Caristia <acaristia@suse.com> (autofs)
# Maintainer: Timo Jyrinki <tjyrinki@suse.com> (nfsidmap)

use Mojo::Base 'consoletest';
use testapi;
use lockapi;
use serial_terminal 'select_serial_terminal';
use utils qw(systemctl zypper_call);
use package_utils 'install_package';
use version_utils qw(is_leap is_sle);
use mmapi 'wait_for_children';

sub run {
    # MM tests autofs requires barrier_create
    barrier_create('AUTOFS_SUITE_READY', 2);
    barrier_create('AUTOFS_FINISHED', 2);
    mutex_create 'barrier_setup_done';

    select_serial_terminal;
    my $test_share_dir = "/tmp/nfs/server";
    # /home is part of the read-only root file system on immutable systems
    my $nfsidmap_share_dir = "/var/mnt/tux";
    if (!is_sle) {
        zypper_call('modifyrepo -e 1');
        zypper_call('ref');
    }

    # autofs
    install_package('nfs-kernel-server', trup_apply => 1);
    assert_script_run "mkdir -p $test_share_dir";
    assert_script_run "echo It worked > $test_share_dir/file.txt";
    assert_script_run "echo $test_share_dir *(ro) >> /etc/exports";
    systemctl 'start nfs-server';
    validate_script_output("systemctl --no-pager status nfs-server", sub { m/Active:\s*active/ }, 180);

    # nfsidmap
    assert_script_run "echo N > /sys/module/nfsd/parameters/nfs4_disable_idmapping";
    my $nfsidmap_pkg = (is_leap('<15.6') || is_sle('<15-SP6')) ? 'nfsidmap' : 'libnfsidmap1';
    install_package($nfsidmap_pkg, trup_apply => 1);
    systemctl 'restart nfs-idmapd';
    assert_script_run "nfsidmap -c || true";
    assert_script_run "mkdir -p /var/mnt";
    assert_script_run "useradd -m -d $nfsidmap_share_dir tux";
    assert_script_run "chmod -R 755 $nfsidmap_share_dir";
    assert_script_run "echo Hi tux > $nfsidmap_share_dir/tux.txt";
    assert_script_run "chown tux:users $nfsidmap_share_dir/tux.txt";
    assert_script_run "echo '$nfsidmap_share_dir *(ro)' >> /etc/exports";

    # common
    assert_script_run "cat /etc/exports";
    systemctl 'restart nfs-server';
    # check for bsc#1215649
    # https://progress.opensuse.org/issues/136004
    if (script_output("systemctl --no-pager status nfs-server") =~ m/status=1\/FAILURE/) {
        record_info("bsc#1215649", "NFS server service is not able to bind port");
        systemctl 'stop nfs-server';
        systemctl 'start nfs-server';
    }
    barrier_wait 'AUTOFS_SUITE_READY';
    barrier_wait 'AUTOFS_FINISHED';
    wait_for_children;
}
1;
