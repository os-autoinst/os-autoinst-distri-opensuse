# Copyright 2019 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Package: libvirt-daemon xen-tools nmap
# Summary: Export XML from virsh and create new guests in xl stack
# Maintainer: QE-Virtualization <qe-virt@suse.de>

use Mojo::Base 'consoletest';
use virt_autotest::common;
use virt_autotest::utils qw(collect_virt_system_logs);
use testapi;
use utils;
use version_utils;

# Run "xl create" for one guest and keep the full output in /tmp/xl_create_<guest>.log.
# On failure, record the output, Xen memory, domain list, guest config and Xen logs, then die.
sub xl_create_guest {
    my ($guest) = @_;
    my $log = "/tmp/xl_create_$guest.log";
    # Limit xl create on the SUT below the script_run timeout (both scaled by
    # TIMEOUT_SCALE), so a hang returns exit code 124 instead of making script_run
    # throw before the diagnostics below are recorded.
    my $limit = 80 * get_var('TIMEOUT_SCALE', 1);
    my $ret = script_run("timeout $limit xl -vvv create $guest.xml.cfg > $log 2>&1", timeout => 90);
    return if defined $ret && $ret == 0;

    $ret = "124 (timed out after ${limit}s)" if defined $ret && $ret == 124;
    $ret //= 'undef (script_run returned no exit code)';
    record_info("xl create $guest", script_output("tail -n 50 $log", proceed_on_failure => 1), result => 'fail');
    record_info('xl info', script_output("xl info | grep -E 'xen_version|total_memory|free_memory'", proceed_on_failure => 1), result => 'fail');
    record_info('xl list', script_output('xl list', proceed_on_failure => 1), result => 'fail');
    record_info("$guest.xml.cfg", script_output("cat $guest.xml.cfg", proceed_on_failure => 1), result => 'fail');
    foreach my $xen_log ("/var/log/xen/xl-xl-$guest.log", "/var/log/xen/qemu-dm-xl-$guest.log") {
        next if script_run("test -f $xen_log");
        record_info($xen_log, script_output("tail -n 50 $xen_log", proceed_on_failure => 1), result => 'fail');
    }
    die "xl create failed for guest $guest with exit code $ret";
}

sub run {
    record_info "XML", "Export the XML from virsh and convert it into Xen config file";
    assert_script_run "virsh dumpxml $_ > $_.xml" foreach (keys %virt_autotest::common::guests);
    assert_script_run "virsh domxml-to-native xen-xl $_.xml > $_.xml.cfg" foreach (keys %virt_autotest::common::guests);
    # Add network configuration to xen-xl cfg files
    record_info "Name", "Change the name by adding suffix _xl";
    assert_script_run "sed -rie 's/(name = \\W)/\\1xl-/gi' $_.xml.cfg" foreach (keys %virt_autotest::common::guests);
    assert_script_run "cat $_.xml.cfg | grep name" foreach (keys %virt_autotest::common::guests);

    record_info "UUID", "Change the UUID by using f00 as three first characters";
    assert_script_run "sed -rie 's/(uuid = \\W)(...)/\\1f00/gi' $_.xml.cfg" foreach (keys %virt_autotest::common::guests);
    assert_script_run "cat $_.xml.cfg | grep uuid" foreach (keys %virt_autotest::common::guests);

    record_info "Start", "Start the new VM";
    xl_create_guest($_) foreach (keys %virt_autotest::common::guests);
    assert_script_run "xl list xl-$_" foreach (keys %virt_autotest::common::guests);

    record_info "SSH", "Test that the new VM listens on SSH";
    script_retry "nmap $_ -PN -p ssh | grep open", delay => 30, retry => 12 foreach (keys %virt_autotest::common::guests);

}

sub post_fail_hook {
    my ($self) = @_;
    # Upload the xl create logs and run the inherited hook before the system log
    # collection, which can hang (supportconfig timed out in a verification run).
    upload_logs($_, failok => 1) foreach (split(/\s+/, script_output('ls /tmp/xl_create_*.log 2>/dev/null', proceed_on_failure => 1)));
    $self->SUPER::post_fail_hook;
    collect_virt_system_logs();
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;

