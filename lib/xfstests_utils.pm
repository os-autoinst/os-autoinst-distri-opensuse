# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Some functions to run test for xfstests
# Maintainer: Kernel QE <kernel-qa@suse.de>
package xfstests_utils;

use base Exporter;
use 5.018;
use strict;
use warnings;
use testapi;
use utils;
use base 'opensusebasetest';
use File::Basename;
use Utils::Backends qw(is_pvm is_svirt);
use serial_terminal 'select_serial_terminal';
use power_action_utils qw(power_action prepare_system_shutdown);
use filesystem_utils 'format_partition';
use version_utils 'is_public_cloud';
use Kernel::block_dev 'attach_loop_device';
use bugzilla;
use autotest 'query_isotovideo';

# Paths on the SUT, shared by the xfstests test modules
our $TEST_WRAPPER = '/opt/wrapper.sh';
our $STATUS_LOG = '/opt/status.log';
our $INST_DIR = '/opt/xfstests';
our $LOG_DIR = '/opt/log';
our $KDUMP_DIR = '/opt/kdump';
our $TEST_FOLDER = '/opt/test';
our $SCRATCH_FOLDER = '/opt/scratch';

# Worker-side buffer for status log entries, survives VM snapshot rollbacks
my @_worker_status_log;

our @EXPORT = qw(
  $TEST_WRAPPER
  $STATUS_LOG
  $INST_DIR
  $LOG_DIR
  $KDUMP_DIR
  $TEST_FOLDER
  $SCRATCH_FOLDER
  test_name
  log_add
  tests_from_category
  exclude_grouplist
  include_grouplist
  tests_from_ranges
  get_xfstests_command
  test_run
  save_kdump
  copy_log
  copy_fsxops
  raw_dump
  collect_fs_status
  copy_all_log
  reload_loop_device
  recover_after_crash
  has_snapshots
  mkfs_options
  format_xfstests_dev
  umount_xfstests_dev
  config_debug_option
  check_bugzilla_status
  get_status_log_content);

=head2 test_name

Format the name of a subtest, because we don't want / to be seen like directory (e.g. xfs-005)
test - specific test (e.g. xfs/005)

=cut

sub test_name {
    my $test = shift;
    return $test =~ s/\//-/gr;
}

=head2 log_add

Add one test result to log file
file   - log file
test   - specific test (e.g. xfs/008)
status - test status
time   - time consumed

=cut

sub log_add {
    my ($file, $test, $status, $time) = @_;
    my $name = test_name($test);
    unless ($name and $status) { return; }
    my $cmd = "echo '$name ... ... $status (${time}s)' | tee -a $file";
    my $ret = script_output($cmd, 60, type_command => 1, proceed_on_failure => 1);
    # Buffer on worker side to survive VM snapshot rollbacks
    push @_worker_status_log, "$name ... ... $status (${time}s)";
    return $ret;
}

=head2 get_status_log_content

Return the complete status log content from worker-side buffer.
This buffer survives VM snapshot rollbacks since it lives in the
worker process memory, not on the SUT filesystem.

=cut

sub get_status_log_content {
    return join("\n", @_worker_status_log) . "\n" if @_worker_status_log;
    return '';
}

=head2 tests_from_category

Return all the tests of a specific xfstests category
category - xfstests category (e.g. generic)
dir      - xfstests installation dir (e.g. /opt/xfstests)

=cut

sub tests_from_category {
    my ($category, $dir) = @_;
    my $cmd = "find '$dir/tests/$category' -regex '.*/[0-9]+'";
    my $output = script_output($cmd, 120, type_command => 1, proceed_on_failure => 1);
    my @tests = split(/\n/, $output);
    foreach my $test (@tests) {
        $test = basename($test);
    }
    return @tests;
}

=head2 grouplist_tests

Return the tests of one xfstests group (e.g. quick). If TEST_RANGES contain
generic tests, take them from the generic folder, else from the filesystem type
folder.

=cut

sub grouplist_tests {
    my ($test_ranges, $group_name, $fstype) = @_;
    my $test_folder = $test_ranges =~ /generic/ ? "generic" : $fstype;
    my $cmd = "awk '/$group_name/' $INST_DIR/tests/$test_folder/group.list | awk '{printf \"$test_folder/\"}{printf \$1}{printf \",\"}' > tmp.group";
    script_run($cmd);
    $cmd = "awk '/$group_name/' $INST_DIR/tests/$fstype/group.list | awk '{printf \"$fstype/\"}{printf \$1}{printf \",\"}' >> tmp.group";
    script_run($cmd) if ($test_folder eq "generic" and $test_ranges =~ /$fstype/);
    return split(/,/, substr(script_output("cat tmp.group", 120, type_command => 1, proceed_on_failure => 1), 0, -1));
}

=head2 exclude_grouplist

Return a hash of the tests to exclude: the groups in XFSTESTS_GROUPLIST that
start with !

=cut

sub exclude_grouplist {
    my ($test_ranges, $grouplist, $fstype) = @_;
    return unless $grouplist;
    return map { $_ => 1 } map { grouplist_tests($test_ranges, substr($_, 1), $fstype) } grep { /^!/ } split(/,/, $grouplist);
}

=head2 include_grouplist

Return a list of the tests to include: the groups in XFSTESTS_GROUPLIST that
do not start with !

=cut

sub include_grouplist {
    my ($test_ranges, $grouplist, $fstype) = @_;
    return unless $grouplist;
    return map { grouplist_tests($test_ranges, $_, $fstype) } grep { !/^!/ } split(/,/, $grouplist);
}

=head2 tests_from_ranges

Return a list of tests to run from given test ranges
ranges - test ranges (e.g. xfs/001-100,btrfs/100-159)
dir    - xfstests installation dir (e.g. /opt/xfstests)

=cut

sub tests_from_ranges {
    my ($ranges, $dir) = @_;
    if ($ranges !~ /\w+(\/\d+-\d+)?(,\w+(\/\d+-\d+)?)*/) {
        die "Invalid test ranges: $ranges";
    }
    my %cache;
    my @tests;
    foreach my $range (split(/,/, $ranges)) {
        my ($min, $max) = (0, 99999);
        my ($category, $min_max) = split(/\//, $range);
        unless (defined($min_max)) {
            next;
        }
        if ($min_max =~ /\d+-\d+/) {
            ($min, $max) = split(/-/, $min_max);
        }
        else {
            $min = $max = $min_max;
        }
        unless (exists($cache{$category})) {
            $cache{$category} = [tests_from_category($category, $dir)];
            assert_script_run("mkdir -p $LOG_DIR/$category");
        }
        foreach my $num (@{$cache{$category}}) {
            if ($num >= $min and $num <= $max) {
                push(@tests, "$category/$num");
            }
        }
    }
    return @tests;
}

=head2 save_kdump

Save kdump data for further uploading
test   - corresponding test(e.g. xfs/009)
dir    - Save kdump data to this dir
vmcore - include vmcore file
kernel - include kernel

=cut

sub save_kdump {
    my ($test, $dir, %args) = @_;
    $args{vmcore} ||= 0;
    $args{kernel} ||= 0;
    $args{debug} ||= 0;
    my $name = test_name($test);
    my $ret = script_run("mv /var/crash/* $dir/$name");
    if ($args{debug}) {
        $ret += script_run("if [ -e /usr/lib/debug/boot ]; then tar zcvf $dir/$name/vmcore-debug.tar.gz --absolute-names /usr/lib/debug/boot; fi");
    }
    return 0 if $ret != 0;

    my $removed = "";
    unless ($args{vmcore}) {
        $removed .= " $dir/$name/vmcore";
    }
    unless ($args{kernel}) {
        $removed .= " $dir/$name/*.{gz,bz2,xz}";
    }
    if ($removed) {
        assert_script_run("rm -f $removed");
    }
    return 1;
}

=head2 copy_log

Log & Must included: Copy log to ready to save

=cut

sub copy_log {
    my ($category, $num, $log_type) = @_;
    my $cmd = "if [ -e /opt/xfstests/results/$category/$num.$log_type ]; then cat /opt/xfstests/results/$category/$num.$log_type | tee $LOG_DIR/$category/$num.$log_type; fi";
    script_run($cmd);
}

=head2 copy_fsxops

Log: Copy junk.fsxops for fails fsx tests included in subtests

=cut

sub copy_fsxops {
    my ($category, $num) = @_;
    script_run(". $INST_DIR/local.config && mount \$TEST_DEV $TEST_FOLDER 2>/dev/null");
    if (script_run("test -f $TEST_FOLDER/junk.fsxops") == 0) {
        my $fsxops = script_output("cat $TEST_FOLDER/junk.fsxops 2>/dev/null", 30, proceed_on_failure => 1);
        record_info('fsxops', $fsxops) if $fsxops;
    }
    script_run("umount $TEST_FOLDER 2>/dev/null");
}

=head2 raw_dump

Log: Raw dump from SCRATCH_DEV via dd

=cut

sub raw_dump {
    my ($category, $num, $scratch_dev, $scratch_dev_pool) = @_;
    my $dev = $scratch_dev ? $scratch_dev : (split(/ /, $scratch_dev_pool))[0];
    assert_script_run("umount $dev;dd if=$dev of=$LOG_DIR/$category/$num.raw bs=512 count=1000");
}

=head2 collect_fs_status

Log: Collect fs runtime status for XFS, Btrfs and Ext4

=cut

sub collect_fs_status {
    my ($category, $num, $fstype, $is_crash) = @_;
    return if $is_crash;
    my $cmd;
    unless ($fstype eq 'nfs') {
        script_run('mount $TEST_DEV $TEST_DIR &> /dev/null');
        script_run("[ -n \"\$SCRATCH_DEV\" ] && mount \$SCRATCH_DEV $SCRATCH_FOLDER &> /dev/null");
    }
    if ($fstype eq 'xfs') {
        $cmd = <<END_CMD;
find /sys/fs/$fstype/ -type f -exec tail -n +1 {} + >> $LOG_DIR/$category/$num.fs_stat
xfs_info $TEST_FOLDER >> $LOG_DIR/$category/$num.xfsinfo
xfs_info $SCRATCH_FOLDER >> $LOG_DIR/$category/$num.xfsinfo
END_CMD
    }
    elsif ($fstype eq 'btrfs') {
        $cmd = "find /sys/fs/$fstype/*/allocation/ -type f -exec tail -n +1 {} + >> $LOG_DIR/$category/$num.fs_stat\n";
    }
    elsif ($fstype eq 'ext4') {
        $cmd = <<END_CMD;
find /sys/fs/$fstype/ -type f -exec tail -n +1 {} + >> $LOG_DIR/$category/$num.fs_stat
. $INST_DIR/local.config
echo "==> dumpe2fs SCRATCH_DEV (\$SCRATCH_DEV) <==" >> $LOG_DIR/$category/$num.fs_stat
dumpe2fs -h \$SCRATCH_DEV >> $LOG_DIR/$category/$num.fs_stat 2>&1
echo "==> dumpe2fs TEST_DEV (\$TEST_DEV) <==" >> $LOG_DIR/$category/$num.fs_stat
dumpe2fs -h \$TEST_DEV >> $LOG_DIR/$category/$num.fs_stat 2>&1
END_CMD
    }
    elsif ($fstype eq 'nfs') {
        enter_cmd("$cmd");
        return;
    }
    $cmd .= <<END_CMD;
umount \$TEST_DEV &> /dev/null
[ -n "\$SCRATCH_DEV" ] && umount \$SCRATCH_DEV &> /dev/null
END_CMD
    enter_cmd("$cmd");
    record_info('fs_stat log', script_output("find $LOG_DIR/$category/ -name $num.fs_stat -type f -exec cat {} +", 120, type_command => 1, proceed_on_failure => 1));
}

=head2 record_env_pressure

Record the host-contention fingerprint on a subtest failure: load average plus
CPU steal (mpstat) and IO await / avg-cpu (iostat), to help diagnose failures
caused by an oversubscribed/contended host. Reported via a single dedicated
record_info.

=cut

sub record_env_pressure {
    my ($category, $num) = @_;
    my $load = script_output('cat /proc/loadavg', proceed_on_failure => 1, timeout => 30);
    my $cpu = script_output('mpstat 1 1', proceed_on_failure => 1, timeout => 30);
    my $io = script_output('iostat -x 1 1', proceed_on_failure => 1, timeout => 30);
    my $info = "loadavg (1/5/15 min):\n$load\n\n"
      . "CPU (watch %steal for host CPU oversubscription):\n$cpu\n\n"
      . "IO (watch await/%util and avg-cpu for shared-storage/host contention):\n$io";
    record_info("random-fail env: $category/$num", $info);
}

=head2 copy_all_log

Add all above logs

=cut

sub copy_all_log {
    my ($category, $num, $fstype, $raw_dump, $scratch_dev, $scratch_dev_pool, $is_crash) = @_;
    # Host-contention fingerprint for sporadic/random failure debugging. Taken
    # first, before the log copying below adds IO/CPU of its own, and skipped on
    # crash paths where the reading would be post-reboot or the SUT is stuck.
    record_env_pressure($category, $num) unless $is_crash;
    copy_log($category, $num, 'out.bad');
    copy_log($category, $num, 'full');
    copy_log($category, $num, 'dmesg');
    copy_log($category, $num, 'mountfail');
    copy_fsxops($category, $num);
    if (script_run("ls /opt/xfstests/results/$category/$num.*.md* 1> /dev/null 2>&1") == 0) {
        script_run("tar -cf $LOG_DIR/$num.dump.tar /opt/xfstests/results/$category/$num.*.md*");
        upload_logs("$LOG_DIR/$num.dump.tar");
    }
    collect_fs_status($category, $num, $fstype, $is_crash);
    script_run("cp $INST_DIR/results/$category/$num.e2image $LOG_DIR/$category/$num.e2image 2>/dev/null");
    if ($raw_dump) { raw_dump($category, $num, $scratch_dev, $scratch_dev_pool); }
}

=head2 reload_loop_device

Reload loop device for xfstests

=cut

sub reload_loop_device {
    my ($self, $fstype) = @_;
    attach_loop_device("$INST_DIR/test_dev");
    my $scratch_amount = script_output("ls $INST_DIR/scratch_dev* | wc -l", 60, type_command => 1, proceed_on_failure => 1);
    attach_loop_device("$INST_DIR/scratch_dev$_") foreach (1 .. $scratch_amount);
    script_run('losetup -a');
    # Overlay runs on a base file system, see partition.pm
    my $filesystem = $fstype eq 'overlay' ? get_var('XFSTESTS_OVERLAY_BASE_FS', 'xfs') : $fstype;
    format_xfstests_dev("$INST_DIR/test_dev", $filesystem);
}

=head2 mkfs_options

Return the mkfs options for TEST_DEV and SCRATCH_DEV of this test suite, as
(xfstests variable, value for xfstests, options for mkfs). Return an empty
list for the default options.

=cut

sub mkfs_options {
    my ($filesystem) = @_;
    my $test = get_required_var('TEST');
    if ($filesystem eq 'xfs') {
        # The first match wins, e.g. reflink_1024 before reflink
        my @xfs = (
            [reflink_1024 => '-m reflink=1,rmapbt=1, -i sparse=1, -b size=1024'],
            [reflink_normapbt => '-m reflink=1,rmapbt=0, -i sparse=1'],
            [reflink => '-m reflink=1,rmapbt=1, -i sparse=1'],
            [nocrc_512 => '-m crc=0,reflink=0,rmapbt=0, -i sparse=0, -b size=512'],
            [nocrc => '-m crc=0,reflink=0,rmapbt=0, -i sparse=0'],
            [logdev => '-m crc=1,reflink=0,rmapbt=0, -i sparse=0 -lsize=100m'],
            [bigtime => '-m bigtime=1'],
        );
        foreach my $option (@xfs) {
            return ('XFS_MKFS_OPTIONS', $option->[1], "-f $option->[1]") if index($test, $option->[0]) != -1;
        }
    }
    # XFSTEST_MKFS_OPTION: options for mkfs.btrfs, e.g. 4k block size: -f -s 4k -n 16k
    elsif ($filesystem eq 'btrfs' && (my $option = get_var('XFSTEST_MKFS_OPTION'))) {
        return ('BTRFS_MKFS_OPTIONS', $option, $option);
    }
    elsif ($filesystem eq 'ocfs2') {
        my $option = '--fs-features=local --fs-feature-level=max-features';
        return ('MKFS_OPTIONS', $option, $option);
    }
    return ();
}

=head2 format_xfstests_dev

Format a test or scratch device with the mkfs options of this test suite. With
config => 1, also write the options to local.config for xfstests.

=cut

sub format_xfstests_dev {
    my ($part, $filesystem, %args) = @_;
    my ($var, $value, $options) = mkfs_options($filesystem);
    format_partition($part, $filesystem, $options ? (options => $options) : ());
    script_run("echo 'export $var=\"$value\"' >> $INST_DIR/local.config") if $var && $args{config};
}

=head2 has_snapshots

Return true if openQA can load a snapshot of the SUT after a failed subtest.
The SUT of public cloud tests is a cloud instance, which a snapshot does not
restore.

=cut

sub has_snapshots {
    return 0 if is_public_cloud;
    return query_isotovideo('backend_can_handle', {function => 'snapshots'}) ? 1 : 0;
}

=head2 recover_after_crash

Recover the SUT after a subtest crashed or hung. Reboots the system (soft reboot
on public cloud), saves kdump data when enabled and reloads loop devices so that
the next subtest starts from a clean environment. Used by test_run.
$cloud_instance is only used on public cloud.

With responsive => 1, the SUT still runs commands but its I/O can hang, so a
normal reboot can hang while it unmounts the file systems. Reboot with sysrq
then, which does not wait for the I/O.

=cut

sub recover_after_crash {
    my ($self, $test, $fstype, $enable_kdump, $cloud_instance, %args) = @_;
    my ($category, $num) = split(/\//, $test);
    if (is_public_cloud) {
        $cloud_instance->softreboot();
    }
    else {
        prepare_system_shutdown;
        if ($args{responsive}) {
            # The sync is asynchronous and does not block the shell
            type_string("echo s > /proc/sysrq-trigger; sleep 5; echo b > /proc/sysrq-trigger\n");
            power_action('reboot', observe => 1, keepconsole => 1);
            reconnect_mgmt_console if is_pvm;
            # Handles the boot loader menu, s390x and pvm
            $self->wait_boot(textmode => check_var('DESKTOP', 'textmode'));
        }
        else {
            reset_consoles if check_var('DESKTOP', 'textmode');
            if (check_var('VIRTIO_CONSOLE', '1')) {
                power_action('reboot');
            }
            else {
                # Sync all file systems before the hard reboot. This keeps the logs
                # that copy_all_log wrote before the crash. The sync is asynchronous,
                # thus wait some seconds before the reboot.
                send_key 'alt-sysrq-s';
                sleep 5;
                send_key 'alt-sysrq-b';
            }
            reconnect_mgmt_console if is_pvm;
            check_var('DESKTOP', 'textmode') ? $self->wait_boot_textmode : $self->wait_boot;
        }
        select_serial_terminal();
    }
    # Save kdump data to KDUMP_DIR if not set "NO_KDUMP=1". A responsive SUT
    # did not crash, so it has no kdump data.
    if ($enable_kdump && !$args{responsive}) {
        unless (save_kdump($test, $KDUMP_DIR, vmcore => 1, kernel => 1, debug => 1)) {
            # If no kdump data found, write warning to log
            script_run("echo 'Warning: $test crashed SUT but has no kdump data' >> $LOG_DIR/$category/$num");
        }
    }
    # Reload loop device after a reboot
    reload_loop_device($self, $fstype) if get_var('XFSTESTS_LOOP_DEVICE');
}

=head2 umount_xfstests_dev

Umount TEST_DEV and SCRATCH_DEV

=cut

sub umount_xfstests_dev {
    my ($test_dev, $scratch_dev, $scratch_dev_pool) = @_;
    script_run("umount $test_dev &> /dev/null") if $test_dev;
    script_run("umount $scratch_dev &> /dev/null") if $scratch_dev;
    if ($scratch_dev_pool) {
        script_run("umount $_ &> /dev/null") foreach (split ' ', $scratch_dev_pool);
    }
}

=head2 config_debug_option

Enable softlockup panic collection and could manually enable other setting by XFSTESTS_DEBUG

=cut

sub config_debug_option {
    my $debug_info = shift;
    script_run('echo 1 > /proc/sys/kernel/sysrq');    # The default 184 will skip some sysrq key
    script_run('echo 1 > /proc/sys/kernel/softlockup_all_cpu_backtrace');    # on detection capture more debug information
    script_run('echo 1 > /proc/sys/kernel/softlockup_panic');    # panic when softlockup
    if ($debug_info) {
        # e.g. XFSTESTS_DEBUG could be one or more parameter in following
        # [hardlockup_panic hung_task_panic panic_on_io_nmi panic_on_oops panic_on_rcu_stall...]
        script_run("echo 1 > /proc/sys/kernel/$_ ") foreach (split ' ', $debug_info);
    }
}

sub get_xfstests_command {
    my ($test, $fstype, $inject_info) = @_;
    my $run_options = $fstype;
    if ($fstype =~ /nfs/) {
        $run_options = '-nfs';
    }
    elsif ($fstype =~ /overlay/) {
        $run_options = '-overlay';
    }
    my $cmd = "$TEST_WRAPPER '$test' $run_options $inject_info";
    return $cmd;
}

=head2 sut_unresponsive

Fail the subtest when the SUT does not respond: keep its result in the
worker-side status log, tell post_fail_hook to skip the commands on the SUT,
which would only time out, and die.

=cut

sub sut_unresponsive {
    my ($self, $test, $status, $duration, $message) = @_;
    push @_worker_status_log, test_name($test) . " ... ... $status (${duration}s)";
    $self->{sut_unresponsive} = 1;
    $message .= ' openQA loads the last snapshot for the next subtest.' if has_snapshots;
    record_info('SUT hangs', $message, result => 'fail');
    die "$test: the SUT does not respond\n";
}

=head2 test_run

Run a single subtest with a timeout, write its log to file and add its status to
the status log. Return a hash with name, status, time and timeout.

=cut

sub test_run {
    my ($self, $test, $timeout, $fstype, $raw_dump, $scratch_dev, $scratch_dev_pool, $inject_info, $enable_kdump, $cloud_instance) = @_;
    my ($category, $num) = split(/\//, $test);
    my ($test_status, $test_start, $test_duration);
    my $status_num = 1;
    my $test_timeout = 0;
    my $reboot = 0;
    my $cmd = get_xfstests_command($test, $fstype, $inject_info);

    eval {
        $test_start = time();
        # Send kill signal 3 seconds after sending the default SIGTERM to avoid some tests refuse to stop after timeout
        assert_script_run("timeout -k 3 " . ($timeout - 5) . " $cmd | tee $LOG_DIR/$category/$num; echo \${PIPESTATUS[0]} > $LOG_DIR/subtest_result_num", $timeout);
        $test_duration = time() - $test_start;
    };
    if ($@) {
        # The SUT does not respond: it crashed or hangs
        $test_status = 'FAILED';
        $test_duration = time() - $test_start;
        # openQA loads the last snapshot after the failed module
        sut_unresponsive($self, $test, $test_status, $test_duration, "The SUT does not respond after $test.") if has_snapshots;
        copy_all_log($category, $num, $fstype, $raw_dump, $scratch_dev, $scratch_dev_pool, 1);
        recover_after_crash($self, $test, $fstype, $enable_kdump, $cloud_instance);
    }
    else {
        $status_num = script_output("tail -n 1 $LOG_DIR/subtest_result_num", 120, type_command => 1, proceed_on_failure => 1);
        $status_num =~ s/^\s+|\s+$//g;
        if ($status_num == 0) {
            $test_status = 'PASSED';
        }
        elsif ($status_num == 22) {
            $test_status = 'SKIPPED';
        }
        else {
            # 1: the test failed. 124 and 137: the timeout command stopped the
            # test. Other values: wrapper error, e.g. 11 for an unknown output.
            $test_status = 'FAILED';
            $test_timeout = 1 if $status_num == 124 || $status_num == 137;
            # A process of the stopped test can hang and keep the test devices
            # busy. Without a snapshot to clean up the SUT, reboot it. Not on
            # qemu: there the virtio console does not come back after the
            # sysrq reboot.
            $reboot = $test_timeout && (is_svirt || is_pvm) && !has_snapshots;
            # Hung I/O can make the log commands fail, still reboot then
            eval { copy_all_log($category, $num, $fstype, $raw_dump, $scratch_dev, $scratch_dev_pool, 0) };
            if ($@ && $reboot) {
                record_info('Log copy', "Collecting the logs of $test failed: $@", result => 'fail');
            }
            elsif ($@) {
                sut_unresponsive($self, $test, $test_status, $test_duration, "Collecting the logs of $test failed: $@");
            }
            if ($reboot) {
                record_info('Timeout', "$test was stopped after XFSTESTS_TIMEOUT. Reboot the SUT so that a hung process does not break the next subtest.", result => 'fail');
                recover_after_crash($self, $test, $fstype, $enable_kdump, $cloud_instance, responsive => 1);
            }
        }
    }
    # Add test status to STATUS_LOG file
    log_add($STATUS_LOG, $test, $test_status, $test_duration);
    return {
        name => $test,
        status => $test_status,
        time => $test_duration,
        timeout => $test_timeout,
        rebooted => $reboot ? 1 : 0,
    };
}

=head2 check_bugzilla_status

A function use in white list, to check bugzilla status and write messages in output

=cut

sub check_bugzilla_status {
    my ($entry, $targs) = @_;
    if (exists $entry->{bugzilla}) {
        my $info = bugzilla_buginfo($entry->{bugzilla});

        if (!defined($info) || !exists $info->{bug_status}) {
            $targs->{bugzilla} = "Bugzilla error:\n" .
              "Failed to query bug #$entry->{bugzilla} status";
            return;
        }

        if ($info->{bug_status} =~ /resolved/i || $info->{bug_status} =~ /verified/i) {
            $targs->{bugzilla} = "Bug closed:\n" .
              "Bug #$entry->{bugzilla} is closed, ignoring whitelist entry";
            return;
        }
    }
    $targs->{status} = 'SOFTFAILED' unless $entry->{keep_fail};
    $targs->{failinfo} = $entry->{message};
}

1;
