# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: xfsprogs
# Summary: Run xfstests
# - Shuffle the list of xfs tests to run
# - Start test from list, write log to file
# - Collect test log and system logs
# - Check if SUT crashed, reset if necessary
# - Save kdump data, unless NO_KDUMP is set to 1
# - Collect all logs
# Maintainer: Kernel QE <kernel-qa@suse.de>

## no os-autoinst style

package run;

use 5.018;
use base 'opensusebasetest';
use testapi;
use utils;
use serial_terminal 'select_serial_terminal';
use filesystem_utils qw(fetch_xfstests_blacklist_from_url generate_xfstests_list);
use lockapi;
use version_utils 'is_public_cloud';
use LTP::TestInfo 'testinfo';
use LTP::utils;
use LTP::WhiteList;
use xfstests_utils;
use package_utils 'install_available_packages';
use Kernel::utils 'install_fio_debug_wrapper';
use List::Util 'shuffle';

# xfstests general variables
# - XFSTESTS_RANGES: Set sub tests ranges. e.g. XFSTESTS_RANGES=xfs/100-199 or XFSTESTS_RANGES=generic/010,generic/019,generic/038
# - XFSTESTS_BLACKLIST: Set sub tests not run in XFSTESTS_RANGES. e.g. XFSTESTS_BLACKLIST=generic/010,generic/019,generic/038
# - XFSTESTS_GROUPLIST: Include/Exclude tests in group(a classification by upstream). e.g. XFSTESTS_GROUPLIST='auto,!dangerous_online_repair'
# - XFSTESTS: TEST_DEV type, and test in this folder and generic/ folder will be triggered. XFSTESTS=(xfs|btrfs|ext4)
my $TEST_RANGES = get_required_var('XFSTESTS_RANGES');
my $BLACKLIST = get_var('XFSTESTS_BLACKLIST');
my $GROUPLIST = get_var('XFSTESTS_GROUPLIST');
my $FSTYPE = get_required_var('XFSTESTS');
my $TEST_SUITE = get_var('TEST');

# Debug variables
# - XFSTESTS_DEBUG: enable collect more info by set 1 to files under /proc/sys/kernel/, more than 1 info split by space
#     e.g. "hardlockup_panic hung_task_panic panic_on_io_nmi panic_on_oops panic_on_rcu_stall..."
my $DEBUG_INFO = get_var('XFSTESTS_DEBUG', '');

# Sporadic debug: tests listed in DEBUG_SPORADIC_FAIL are looped in place (at
# their scheduled position among the other tests) by run_subtest.pm instead of
# running once. run.pm only builds the set and tags the affected subtests; the
# loop, statistics and reporting all live in run_subtest.pm. Related variables
# (DEBUG_SPORADIC_LOOP/MODE/MAX) are documented in variables.md.
my $SPORADIC_TESTS = get_var('DEBUG_SPORADIC_FAIL', '');

sub parse_sporadic_tests {
    my ($sporadic_str, $fstype, $inst_dir) = @_;
    return {} unless $sporadic_str;

    my %sporadic_hash = map { $_ => 1 } generate_xfstests_list($sporadic_str, $fstype, $inst_dir);
    return \%sporadic_hash;
}

sub run {
    my ($self, $args) = @_;
    select_serial_terminal;
    return if get_var('XFSTESTS_NFS_SERVER');
    my $suite = get_var('TEST');

    config_debug_option($DEBUG_INFO);

    # Load whitelist environment
    my $whitelist_env = prepare_whitelist_environment();
    my $test_result_export = {
        format => 'result_array:v2',
        environment => $whitelist_env,
        results => []
    };
    $whitelist_env->{kernel} = script_output('uname -r');
    $whitelist_env->{libc} = script_output('rpm -q glibc');
    $whitelist_env->{ltp_version} = script_output('rpm -q xfstests');

    # Get wrapper
    assert_script_run("curl -o $TEST_WRAPPER " . data_url('xfstests/wrapper.sh'));
    assert_script_run("chmod a+x $TEST_WRAPPER");

    # Tools for the pNFS debug data of run_subtest.pm
    if (get_var('XFSTESTS_PNFS_DEBUG')) {
        install_available_packages('wireshark tcpdump strace');
        install_fio_debug_wrapper('/opt/pnfs_debug/fio');
    }

    # Get test list
    my @tests = tests_from_ranges($TEST_RANGES, $INST_DIR);
    my %uniq;
    @tests = (@tests, include_grouplist($TEST_RANGES, $GROUPLIST, $FSTYPE));
    @tests = grep { ++$uniq{$_} < 2; } @tests;

    # Shuffle tests list
    unless (get_var('NO_SHUFFLE')) {
        @tests = shuffle(@tests);
    }

    assert_script_run("mkdir -p $KDUMP_DIR $LOG_DIR");

    # Tests to loop for sporadic failure debugging; run_subtest.pm does the loop
    my $sporadic_hash = parse_sporadic_tests($SPORADIC_TESTS, $FSTYPE, $INST_DIR);
    record_info('Sporadic Debug', "Loop run enabled for: " . join(', ', sort keys %$sporadic_hash)) if %$sporadic_hash;

    # wait until nfs service is ready
    if (get_var('PARALLEL_WITH')) {
        mutex_wait('xfstests_nfs_server_ready');
        script_retry('ping -c3 10.0.2.101', delay => 15, retry => 12);
    }

    # Generate xfstests blacklist
    my $whitelist;
    if (my $issues = get_var('XFSTESTS_KNOWN_ISSUES')) {
        $whitelist = LTP::WhiteList->new($issues);
    }
    my ($yaml, $blist);
    if ($BLACKLIST =~ m{^https?://}i) {
        $yaml = fetch_xfstests_blacklist_from_url($BLACKLIST);
        $blist = join(',', map { $_->{items} } @{$yaml->{$TEST_SUITE}{xfstests_blacklist}}) if grep { defined $_->{items} } @{$yaml->{$TEST_SUITE}{xfstests_blacklist}};
        $BLACKLIST = $blist;
    }
    my %black_list = (generate_xfstests_list($BLACKLIST), exclude_grouplist($TEST_RANGES, $GROUPLIST, $FSTYPE));

    foreach my $test (@tests) {
        # trim testname
        $test =~ s/^\s+|\s+$//g;
        # Skip tests inside blacklist
        if (exists($black_list{$test}) || ($whitelist && $whitelist->is_test_disabled($whitelist_env, $TEST_SUITE, $test))) {
            next;
        }

        my $tinfo = {name => $test};
        # run_subtest.pm loops this test in place instead of running it once
        $tinfo->{sporadic} = 1 if exists $sporadic_hash->{$test};
        $tinfo->{my_instance} = $args->{my_instance} if is_public_cloud;
        my $targs = testinfo($test_result_export, test => $tinfo, runfile => $suite);

        # Change / to -, because openqa will see / as path and it'll fail to find run file in loadtest
        $test =~ s/\//-/;
        autotest::loadtest("tests/xfstests/run_subtest.pm", name => $test, run_args => $targs);
    }
    autotest::loadtest('tests/xfstests/generate_report.pm');
}

sub test_flags {
    return {
        fatal => 1,
        milestone => 1,
        # We need to run this always on PC because of post_fail_hook()
        always_run => (is_public_cloud()) ? 1 : 0
    };
}

sub post_run_hook {
    my ($self) = @_;
    cleanup($self->{run_args});
}

sub post_fail_hook {
    my ($self) = @_;
    cleanup($self->{run_args});
    return;
}

sub cleanup {
    my ($args) = @_;
    autotest::loadtest('tests/publiccloud/destroy.pm', run_args => $args) if is_public_cloud();
}

1;
