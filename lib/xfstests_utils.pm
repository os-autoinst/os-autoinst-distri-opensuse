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
use File::Basename;
use filesystem_utils 'format_partition';
use Kernel::block_dev qw(attach_loop_device create_zoned_nullblk);
use Kernel::nfs qw(restart_nfs_server wait_nfs_grace_period);
use rdma qw(modprobe_rdma link_add_rxe);

# Paths on the SUT, shared by the xfstests test modules
our $TEST_WRAPPER = '/opt/wrapper.sh';
our $INST_DIR = '/opt/xfstests';
our $LOG_DIR = '/opt/log';
our $KDUMP_DIR = '/opt/kdump';
our $TEST_FOLDER = '/opt/test';
our $SCRATCH_FOLDER = '/opt/scratch';

our @EXPORT = qw(
  $TEST_WRAPPER
  $INST_DIR
  $LOG_DIR
  $KDUMP_DIR
  $TEST_FOLDER
  $SCRATCH_FOLDER
  tests_from_category
  exclude_grouplist
  include_grouplist
  tests_from_ranges
  get_xfstests_command
  mkfs_options
  format_xfstests_dev
  mount_pnfs_exports
  restore_xfstests_devices
  umount_xfstests_dev
  config_debug_option
  read_result_file
  record_env_pressure
  record_fsxops
  collect_fs_status
  raw_dump
  upload_results
  upload_kdump);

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

=head2 get_xfstests_command

 get_xfstests_command($test, $fstype, $inject_info);

Return the command that runs a single test, e.g. C<xfs/005>, with the wrapper.
Its exit code is 0 for a passed, 1 for a failed and 22 for a skipped test.
Other codes show an internal error.

=cut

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

=head2 mount_pnfs_exports

Mount the loop devices of TEST_DEV and SCRATCH_DEV below the exports of the
local pNFS server.

=cut

sub mount_pnfs_exports {
    assert_script_run('mkdir -p /opt/export/test /opt/export/scratch');
    assert_script_run('mount /dev/loop0 /opt/export/test && mount /dev/loop1 /opt/export/scratch');
}

=head2 restore_nfs_server

Set up the parts of the local NFS server again that a reboot removes, see
F<tests/xfstests/partition.pm>. The exports and the configuration files stay.

=cut

sub restore_nfs_server {
    my $version = get_var('XFSTESTS_NFS_VERSION', '4.1');

    # In a multi-machine test, the server is a different SUT
    return if get_var('PARALLEL_WITH');

    if ($version =~ /pnfs/) {
        attach_loop_device("$INST_DIR/test_dev", loop_dev => '/dev/loop0');
        attach_loop_device("$INST_DIR/scratch_dev1", loop_dev => '/dev/loop1');
        mount_pnfs_exports;
    }
    elsif ($version =~ /krb5/) {
        # The principals use this host name
        assert_script_run('hostname localhost');
        script_run('modprobe auth_rpcgss');
        script_run("systemctl restart $_") foreach (qw(gssproxy rpc-svcgssd rpc-gssd));
        script_run('kinit -k nfs/localhost@SUSETEST.COM');
    }
    elsif ($version =~ /TLS/) {
        script_run('modprobe tls');
    }
    if ($version =~ /rdma/) {
        modprobe_rdma;
        link_add_rxe;
    }
    restart_nfs_server;
    wait_nfs_grace_period;
}

=head2 restore_xfstests_devices

 restore_xfstests_devices();

Set up the loop devices or the zoned null_blk devices again after a reboot,
with the same names as in F<local.config>, and format TEST_DEV. For NFS, set
up the local NFS server again. Does nothing if the tests use partitions.

=cut

sub restore_xfstests_devices {
    my $filesystem = get_required_var('XFSTESTS');

    return restore_nfs_server() if $filesystem eq 'nfs';
    if (get_var('XFSTESTS_LOOP_DEVICE')) {
        my $scratch_num = script_output("ls $INST_DIR/scratch_dev* | wc -l", 60, type_command => 1, proceed_on_failure => 1);
        attach_loop_device("$INST_DIR/test_dev", loop_dev => '/dev/loop0');
        attach_loop_device("$INST_DIR/scratch_dev$_", loop_dev => "/dev/loop$_") foreach (1 .. $scratch_num);
        attach_loop_device("$INST_DIR/logdev", loop_dev => '/dev/loop100') if get_var('XFSTESTS_LOGDEV');
        script_run('losetup -a');
    }
    elsif (get_var('XFSTESTS_ZONE_DEVICE')) {
        create_zoned_nullblk() foreach (1 .. 6);
    }
    else {
        return;
    }

    # Overlay runs on a base file system, see partition.pm
    $filesystem = get_var('XFSTESTS_OVERLAY_BASE_FS', 'xfs') if $filesystem eq 'overlay';
    format_xfstests_dev(get_required_var('XFSTESTS_TEST_DEV'), $filesystem);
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

=head2 read_result_file

 my $text = read_result_file($test, $ext);

Return the last 200 lines of a result file of a test, e.g. C<xfs/005> and
C<out.bad>, without characters that are not printable. Returns an empty string
if the file does not exist.

=cut

sub read_result_file {
    my ($test, $ext) = @_;
    return script_output("tail -n 200 $INST_DIR/results/$test.$ext 2>/dev/null | tr -cd '\\11\\12\\15\\40-\\176'", 600, type_command => 1, proceed_on_failure => 1);
}

=head2 record_env_pressure

 record_env_pressure($test);

Record the host-contention fingerprint on a subtest failure: load average plus
CPU steal (mpstat) and IO await / avg-cpu (iostat), to help diagnose failures
caused by an oversubscribed/contended host. Call it before other log
collection, which adds IO and CPU load of its own.

=cut

sub record_env_pressure {
    my ($test) = @_;
    my $load = script_output('cat /proc/loadavg', proceed_on_failure => 1, timeout => 30);
    my $cpu = script_output('mpstat 1 1', proceed_on_failure => 1, timeout => 30);
    my $io = script_output('iostat -x 1 1', proceed_on_failure => 1, timeout => 30);
    my $info = "loadavg (1/5/15 min):\n$load\n\n"
      . "CPU (watch %steal for host CPU oversubscription):\n$cpu\n\n"
      . "IO (watch await/%util and avg-cpu for shared-storage/host contention):\n$io";
    record_info("random-fail env: $test", $info);
}

=head2 record_fsxops

 record_fsxops();

Record F<junk.fsxops>, which a failed fsx test leaves on TEST_DEV.

=cut

sub record_fsxops {
    my $fsxops = script_output("(. $INST_DIR/local.config; mount \$TEST_DEV \$TEST_DIR; cat \$TEST_DIR/junk.fsxops; umount \$TEST_DIR) 2>/dev/null", 120, type_command => 1, proceed_on_failure => 1);
    record_info('fsxops', $fsxops) if $fsxops;
}

=head2 collect_fs_status

 collect_fs_status($test, $fstype);

Write the runtime status of an XFS, Btrfs or Ext4 file system to
F<results/$test.fs_stat> and record it.

=cut

sub collect_fs_status {
    my ($test, $fstype) = @_;
    my %commands = (
        xfs => 'find /sys/fs/xfs/ -type f -exec tail -n +1 {} +; xfs_info $TEST_DIR; xfs_info $SCRATCH_MNT',
        btrfs => 'find /sys/fs/btrfs/*/allocation/ -type f -exec tail -n +1 {} +',
        ext4 => 'find /sys/fs/ext4/ -type f -exec tail -n +1 {} +; for d in $SCRATCH_DEV $TEST_DEV; do echo "==> dumpe2fs $d <=="; dumpe2fs -h $d; done');
    my $command = $commands{$fstype} or return;
    my $file = "$INST_DIR/results/$test.fs_stat";

    script_run("(. $INST_DIR/local.config; mount \$TEST_DEV \$TEST_DIR; [ -n \"\$SCRATCH_DEV\" ] && mount \$SCRATCH_DEV \$SCRATCH_MNT; "
          . "{ $command; } > $file 2>&1; umount \$TEST_DIR; [ -n \"\$SCRATCH_DEV\" ] && umount \$SCRATCH_MNT) &> /dev/null", 120);
    record_info('fs_stat log', script_output("cat $file", 120, type_command => 1, proceed_on_failure => 1));
}

=head2 raw_dump

 raw_dump($test, $scratch_dev, $scratch_dev_pool);

Dump the first 500 KiB of SCRATCH_DEV, or of the first device of
SCRATCH_DEV_POOL, to F<results/$test.raw>.

=cut

sub raw_dump {
    my ($test, $scratch_dev, $scratch_dev_pool) = @_;
    my $dev = $scratch_dev ? $scratch_dev : (split(/ /, $scratch_dev_pool))[0];
    script_run("umount $dev; dd if=$dev of=$INST_DIR/results/$test.raw bs=512 count=1000");
}

=head2 upload_results

 upload_results($test);

Upload all result files of a test as one archive, e.g. F<xfs-005.tar.gz> with
the C<full>, C<out.bad> and C<dmesg> files and the file system images.

=cut

sub upload_results {
    my ($test) = @_;
    my $tarball = '/var/tmp/' . $test =~ s#/#-#r . '.tar.gz';

    script_run("tar -C $INST_DIR/results -czf $tarball \$(cd $INST_DIR/results && ls -d $test.*)", 600);
    upload_logs($tarball, timeout => 600, failok => 1);
    script_run("rm -f $tarball");
}

=head2 upload_kdump

 upload_kdump($name);

Move the kernel crash dumps from F</var/crash> to F</opt/kdump/$name> and
upload them, together with the kernel debuginfo, as F<$name-kdump.tar.gz>.
Only the kernel log of the crash stays on the SUT. Returns false if there is no
crash dump.

=cut

sub upload_kdump {
    my ($name) = @_;
    my $tarball = "/var/tmp/$name-kdump.tar.gz";

    return 0 if script_run('ls -d /var/crash/*/ > /dev/null 2>&1') != 0;
    script_run("mkdir -p $KDUMP_DIR/$name; mv /var/crash/* $KDUMP_DIR/$name/", 600);
    script_run("tar -czf $tarball --absolute-names $KDUMP_DIR/$name \$(ls -d /usr/lib/debug/boot 2>/dev/null)", 1200);
    upload_logs($tarball, timeout => 1200, failok => 1);
    script_run("rm -f $tarball; find $KDUMP_DIR/$name -type f ! -name '*dmesg*' -delete");
    return 1;
}

1;
