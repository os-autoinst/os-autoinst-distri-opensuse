use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use xfstests_utils qw(mkfs_options format_xfstests_dev test_run get_status_log_content);

my %vars;
my $utils = Test::MockModule->new('xfstests_utils');
$utils->redefine(get_var => sub { $vars{$_[0]} // $_[1] });
$utils->redefine(get_required_var => sub { $vars{$_[0]} // die "missing $_[0]" });

subtest 'mkfs_options' => sub {
    my %expected = (
        'xfstests_xfs-xfs-reflink_1024' => '-m reflink=1,rmapbt=1, -i sparse=1, -b size=1024',
        'xfstests_xfs-xfs-reflink_normapbt' => '-m reflink=1,rmapbt=0, -i sparse=1',
        'xfstests_xfs-xfs-reflink' => '-m reflink=1,rmapbt=1, -i sparse=1',
        'xfstests_xfs-generic-nocrc_512' => '-m crc=0,reflink=0,rmapbt=0, -i sparse=0, -b size=512',
        'xfstests_xfs-generic-nocrc' => '-m crc=0,reflink=0,rmapbt=0, -i sparse=0',
        'xfstests_xfs-xfs-logdev' => '-m crc=1,reflink=0,rmapbt=0, -i sparse=0 -lsize=100m',
        'xfstests_xfs-generic-bigtime' => '-m bigtime=1',
    );
    foreach my $test (sort keys %expected) {
        %vars = (TEST => $test);
        is_deeply [mkfs_options('xfs')], ['XFS_MKFS_OPTIONS', $expected{$test}, "-f $expected{$test}"], $test;
    }
    %vars = (TEST => 'xfstests_xfs-generic-601-999');
    is_deeply [mkfs_options('xfs')], [], 'default xfs options';
    %vars = (TEST => 'xfstests_btrfs-64Kpage-4Ksector', XFSTEST_MKFS_OPTION => '-f -s 4k');
    is_deeply [mkfs_options('btrfs')], ['BTRFS_MKFS_OPTIONS', '-f -s 4k', '-f -s 4k'], 'btrfs options';
    %vars = (TEST => 'xfstests_ext4-ext4');
    is_deeply [mkfs_options('ext4')], [], 'default ext4 options';
};

subtest 'format_xfstests_dev' => sub {
    my (@formats, @cmds);
    $utils->redefine(format_partition => sub { push @formats, [@_] });
    $utils->redefine(script_run => sub { push @cmds, $_[0]; 0 });

    %vars = (TEST => 'xfstests_xfs-xfs-reflink');
    format_xfstests_dev('/opt/xfstests/test_dev', 'xfs', config => 1);
    is_deeply $formats[0], ['/opt/xfstests/test_dev', 'xfs', options => '-f -m reflink=1,rmapbt=1, -i sparse=1'], 'format with the options';
    like $cmds[0], qr/export XFS_MKFS_OPTIONS="-m reflink=1,rmapbt=1, -i sparse=1".*local\.config/, 'options written to local.config';

    (@formats, @cmds) = ();
    format_xfstests_dev('/opt/xfstests/test_dev', 'xfs');
    is scalar @cmds, 0, 'no local.config change without config';

    (@formats, @cmds) = ();
    %vars = (TEST => 'xfstests_ext4-ext4');
    format_xfstests_dev('/opt/xfstests/test_dev', 'ext4', config => 1);
    is_deeply $formats[0], ['/opt/xfstests/test_dev', 'ext4'], 'default options';
    is scalar @cmds, 0, 'nothing to write for the default options';
};

subtest 'test_run when the SUT hangs' => sub {
    my ($snapshots, $svirt, $exit_code, $crash, @recover, @infos) = (1, 0, 124, 0);
    $utils->redefine(assert_script_run => sub { die "command timed out\n" if $crash });
    $utils->redefine(script_output => sub { $exit_code });
    $utils->redefine(copy_all_log => sub { die "command 'mount' timed out\n" });
    $utils->redefine(has_snapshots => sub { $snapshots });
    $utils->redefine(is_svirt => sub { $svirt });
    $utils->redefine(is_pvm => sub { 0 });
    $utils->redefine(record_info => sub { push @infos, $_[0] });
    $utils->redefine(recover_after_crash => sub { push @recover, {@_[5 .. $#_]} });
    my @args = (120, 'xfs', 0, '/dev/loop1', '', '', 1, undef);

    my $self = {};
    eval { test_run($self, 'xfs/127', @args) };
    like $@, qr{xfs/127: the SUT does not respond}, 'timeout, log copy fails, snapshot: die';
    ok $self->{sut_unresponsive}, 'post_fail_hook skips the SUT commands';
    like get_status_log_content(), qr{xfs-127 \.\.\. \.\.\. FAILED}, 'result kept in the worker-side status log';

    ($snapshots, $svirt, $self, @infos) = (0, 1, {});
    my $result = test_run($self, 'xfs/128', @args);
    ok !$self->{sut_unresponsive}, 'timeout, log copy fails, s390x: no die';
    is_deeply \@infos, ['Log copy', 'Timeout'], 'log copy failure and timeout recorded';
    is_deeply \@recover, [{responsive => 1}], 'reboot with sysrq';
    is $result->{rebooted}, 1, 'kernel trace check knows about the reboot';

    ($snapshots, $svirt, $crash, $self) = (1, 0, 1, {});
    eval { test_run($self, 'xfs/129', @args) };
    like $@, qr{xfs/129: the SUT does not respond}, 'crash with snapshot: die';
    ok $self->{sut_unresponsive}, 'crash: post_fail_hook skips the SUT commands';
    like get_status_log_content(), qr{xfs-129 \.\.\. \.\.\. FAILED}, 'crash: result kept in the worker-side status log';
};

done_testing;
