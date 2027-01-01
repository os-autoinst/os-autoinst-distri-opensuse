# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: xfsprogs
# Summary: Run single xfstests subtest
# Maintainer: Kernel QE <kernel-qa@suse.de>

use 5.018;
use Mojo::Base 'Kernel::basetest';
use testapi;
use utils;
use serial_terminal 'select_serial_terminal';
use Utils::Backends qw(is_pvm is_svirt);
use version_utils 'is_public_cloud';
use filesystem_utils 'generate_xfstests_list';
use xfstests_utils;
use xfstests_ai_analysis;
use Kernel::nfs qw(start_pnfs_debug stop_pnfs_debug collect_pnfs_debug);
use Kernel::utils qw(find_kernel_traces);
use List::Util qw(uniq);

# xfstests general variables
# - XFSTESTS_RANGES: Set sub tests ranges. e.g. XFSTESTS_RANGES=xfs/100-199 or XFSTESTS_RANGES=generic/010,generic/019,generic/038
# - XFSTESTS_BLACKLIST: Set sub tests not run in XFSTESTS_RANGES. e.g. XFSTESTS_BLACKLIST=generic/010,generic/019,generic/038
# - XFSTESTS_GROUPLIST: Include/Exclude tests in group(a classification by upstream). e.g. XFSTESTS_GROUPLIST='auto,!dangerous_online_repair'
# - XFSTESTS: TEST_DEV type, and test in this folder and generic/ folder will be triggered. XFSTESTS=(xfs|btrfs|ext4)
my $FSTYPE = get_required_var('XFSTESTS');

# variables set by previous steps
my $TEST_DEV = get_var('XFSTESTS_TEST_DEV');
my $SCRATCH_DEV = get_var('XFSTESTS_SCRATCH_DEV');
my $SCRATCH_DEV_POOL = get_var('XFSTESTS_SCRATCH_DEV_POOL');

# Debug variables
# - INJECT_INFO: inject a line or more line into xfstests subtests for debugging.
# - RAW_DUMP: set it a non-zero value to enable raw dump by dd the super block.
my $INJECT_INFO = get_var('INJECT_INFO', '');
my $RAW_DUMP = get_var('RAW_DUMP', 0);

# - XFSTESTS_PNFS_DEBUG: collect pNFS debug data for each failed subtest, see
#     Kernel::nfs::start_pnfs_debug(). run.pm installs the fio wrapper that
#     writes to $PNFS_DEBUG_DIR/fio.
my $PNFS_DEBUG = get_var('XFSTESTS_PNFS_DEBUG');
my $PNFS_DEBUG_DIR = '/opt/pnfs_debug';

# - XFSTESTS_TIMEOUT: Set the sub-test timeout threshold
my $TIMEOUT = get_var('XFSTESTS_TIMEOUT', 2000);

# Sporadic debug variables (only used when a subtest is tagged sporadic by run.pm)
# - DEBUG_SPORADIC_LOOP: iterations (fixed) or consecutive passes required (until_pass). Default 10
# - DEBUG_SPORADIC_MODE: fixed (default), until_fail, until_pass
# - DEBUG_SPORADIC_MAX: hard iteration cap for until_pass mode (default 20)
my $SPORADIC_LOOP = get_var('DEBUG_SPORADIC_LOOP', 10);
my $SPORADIC_MODE = get_var('DEBUG_SPORADIC_MODE', 'fixed');
my $SPORADIC_MAX = get_var('DEBUG_SPORADIC_MAX', 20);
my $SPORADIC_DIR = "$LOG_DIR/sporadic_debug";

my %softfail_list = generate_xfstests_list(get_var('XFSTESTS_SOFTFAIL'));

sub test_name {
    my ($self) = @_;
    my $suite = $self->{test_info}->runfile;
    my $testname = $self->{test_info}->test->{name};

    return "xfstests:$suite:$testname";
}

sub get_whitelist_url {
    my ($self) = @_;

    return get_var('XFSTESTS_KNOWN_ISSUES');
}

# The base class makes kernel warnings a hard failure, but some tests cause
# them on purpose. report_kernel_traces shows the unexpected ones.
sub pre_run_hook {
    my ($self) = @_;

    $self->opensusebasetest::pre_run_hook;
}

# Return true if "timeout" stopped the test. The console works, but the test
# can leave processes and mounts behind.
sub was_killed {
    my ($self) = @_;

    return $self->{test_env}->{retval} =~ /^(124|137)$/;
}

sub can_rollback {
    my ($self) = @_;

    # The snapshot is of the local VM, not of the cloud instance
    return 0 if is_public_cloud;
    return $self->SUPER::can_rollback;
}

# A rollback is fast, so do it after each failure. Without snapshots, reboot
# after a test was stopped: a process that hangs can keep the test devices busy.
sub rollback_on_failure {
    my ($self) = @_;

    return $self->can_rollback || ($self->was_killed && (is_svirt || is_pvm));
}

sub needs_forced_reboot {
    my ($self) = @_;

    return $self->was_killed || $self->SUPER::needs_forced_reboot;
}

sub do_reboot {
    my ($self) = @_;

    return $self->SUPER::do_reboot unless is_public_cloud;
    $self->{test_info}->test->{my_instance}->softreboot();
    select_serial_terminal;
    $self->setup_environment;
    $self->{post_fail_rebooted} = 1;
}

sub setup_environment {
    config_debug_option(get_var('XFSTESTS_DEBUG', ''));
    restore_xfstests_devices;
}

sub setup_test {
    my ($self) = @_;
    my $test = $self->{test_info}->test->{name};

    select_serial_terminal;
    $self->{test_timeout} = $TIMEOUT;
    umount_xfstests_dev($TEST_DEV, $SCRATCH_DEV, $SCRATCH_DEV_POOL) unless get_var('XFSTESTS_HIGHSPEED');
    script_run("echo $test > /dev/$serialdev");
    start_pnfs_debug($PNFS_DEBUG_DIR) if $PNFS_DEBUG;
}

sub execute_test {
    my ($self) = @_;

    return $self->{test_info}->test->{sporadic} ? $self->run_sporadic_loop : $self->run_once;
}

sub run_once {
    my ($self) = @_;
    my $test = $self->{test_info}->test->{name};
    my $cmd = get_xfstests_command($test, $FSTYPE, $INJECT_INFO);

    # Stop the test some seconds before the timeout of cmd_run, so that the
    # console still works. Send kill signal 3 seconds after sending the default
    # SIGTERM to avoid some tests refuse to stop after timeout
    return cmd_run("timeout -k 3 " . ($self->{test_timeout} - 5) . " $cmd", timeout => $self->{test_timeout});
}

sub test_status {
    my ($exit_code) = @_;
    my %status = (0 => 'PASSED', 22 => 'SKIPPED');

    return $status{$exit_code // ''} // 'FAILED';
}

sub parse_test_log {
    my ($self, $exit_code, $test_log, $runtime) = @_;
    my $test = $self->{test_info}->test->{name};
    my $result = $self->{sporadic_status} // test_status($exit_code);
    $self->{test_log} = $test_log;
    $self->{test_duration} = int($runtime);

    # The sporadic loop already showed the result of each iteration
    unless ($self->{sporadic_status}) {
        my $info = "name: $test\ntest result: $result\ntime: " . sprintf('%.0f', $runtime) . "\n";
        $info .= "The SUT did not respond for $self->{test_timeout} seconds. Find more info in serial0.txt\n" unless defined($exit_code);
        $info .= "The test was stopped because it took too long.\n" if $self->was_killed;
        record_info('INFO', $info, result => $result eq 'FAILED' ? 'fail' : 'ok');
        $self->result('skip') if $result eq 'SKIPPED';
        # The test could not create its file system: a process of an earlier
        # subtest can still hold the device, e.g. after a timeout
        if ($result eq 'FAILED' && ($test_log // '') =~ /failed to mkfs \$SCRATCH_DEV|Device or resource busy/) {
            record_info('Earlier subtest', "$test could not use its test device. A previous subtest probably failed and left it busy.", result => 'fail');
        }
    }

    return {
        result => $result,
        duration => $runtime,
        log => $test_log
    };
}

sub cleanup_test {
    my ($self) = @_;
    my $test = $self->{test_info}->test->{name};

    # For a failed test the capture goes on, see finish_pnfs_debug
    stop_pnfs_debug if $PNFS_DEBUG && $self->result ne 'fail';
    upload_logs("$LOG_DIR/${test}_xtrace.log", failok => 1) if $INJECT_INFO =~ /xtrace/;
}

sub post_fail_hook {
    my ($self) = @_;

    if ($self->{test_info} && $self->{result} eq 'fail' && $softfail_list{$self->{test_info}->test->{name}}) {
        $self->record_soft_failure_result('XFSTESTS_SOFTFAIL set in configuration', force_status => 1);
    }
    $self->SUPER::post_fail_hook;
}

sub upload_failure_logs {
    my ($self) = @_;
    my $test = $self->{test_info}->test->{name};
    my $dashname = $test =~ s#/#-#r;

    if (!$self->{test_timed_out}) {
        $self->collect_failure_data;
    }
    elsif (check_var('NO_KDUMP', '1') && $self->can_rollback) {
        # If the SUT hangs, fail at once: the other commands only time out
        select_console('root-console');
        assert_script_run('true', timeout => 30);
    }
    else {
        $self->reboot_after_hang($dashname);
    }

    my $full_log = show_result_files($test);
    upload_results($test);

    # Knowledge base suggestion for immediate feedback on failure
    eval {
        my $kb_result = init_kb() && analyze_by_knowledgebase($test, $FSTYPE, $self->{test_log}, $full_log);
        record_info("AI:$test", format_analysis_result($kb_result)) if $kb_result;
    };
    bmwqemu::fctinfo("Knowledge base analysis error for $test: $@") if $@;

    # Skip the generic logs if already softfailed
    return if $self->result eq 'softfail';
    eval { report_kernel_traces($test, $self->{test_duration}) };
    record_info('Kernel trace', "Kernel trace check failed: $@") if $@;
    $self->opensusebasetest::post_fail_hook unless $self->{test_timed_out};
}

# Collect the data of a failed test that is not in its result files. The tag is
# for finish_pnfs_debug.
sub collect_failure_data {
    my ($self, $tag) = @_;
    my $test = $self->{test_info}->test->{name};

    # Do this first, the log collection adds load of its own
    record_env_pressure($test);
    finish_pnfs_debug($test, 'FAILED', $tag) if $PNFS_DEBUG;
    record_fsxops;
    collect_fs_status($test, $FSTYPE);
    raw_dump($test, $SCRATCH_DEV, $SCRATCH_DEV_POOL) if $RAW_DUMP;
}

# Reboot a SUT that crashed or hangs, and upload the crash dump
sub reboot_after_hang {
    my ($self, $name) = @_;

    $self->do_reboot;
    return if check_var('NO_KDUMP', '1');
    record_info('kdump', "$name crashed or blocked the SUT but there is no kdump data") unless upload_kdump($name);
}

# Show the result files of a test and return the content of the full log
sub show_result_files {
    my ($test) = @_;
    my %log;

    for my $ext (qw(out.bad full dmesg mountfail)) {
        $log{$ext} = read_result_file($test, $ext);
        record_info($ext, $log{$ext}) if $log{$ext};
    }
    return $log{full};
}

# Run a single subtest once in the sporadic loop. Returns ($status, $duration).
sub run_sporadic_once {
    my ($self, $iteration) = @_;
    my $test = $self->{test_info}->test->{name};
    my $tag = "iter_$iteration";

    # Each iteration starts from a clean, unmounted state, like a normal run.
    # The base class already did the setup for the first one.
    $self->setup_test if $iteration > 1;
    my $start_time = time();
    my ($exit_code) = $self->run_once;
    my $duration = time() - $start_time;
    my $status = test_status($exit_code);

    if (!defined($exit_code)) {
        # The next iteration needs a SUT that works
        $self->{test_timed_out} = 1;
        $self->reboot_after_hang($test =~ s#/#-#r . "-$tag");
        $self->{test_timed_out} = 0;
    }
    elsif ($status eq 'FAILED') {
        $self->collect_failure_data($tag);
    }
    elsif ($PNFS_DEBUG) {
        finish_pnfs_debug($test, $status);
    }
    show_result_files($test) if $status eq 'FAILED';
    return ($status, $duration);
}

# Snapshot free memory and disk usage into the iteration directory.
sub snapshot_env {
    my ($iter_dir, $phase) = @_;
    script_run("free -h > $iter_dir/mem_$phase.log");
    script_run("df -h > $iter_dir/disk_$phase.log");
}

# Capture numeric resource metrics at the start of a run for correlation with
# the outcome: available memory (MB) and free space on the backing store (MB).
sub capture_metrics {
    my $mem = script_output(q(free -m | awk '/^Mem:/ {print $7}'), proceed_on_failure => 1);
    my $disk = script_output("df -m --output=avail $INST_DIR 2>/dev/null | tail -1", proceed_on_failure => 1);
    $mem =~ s/\D//g;
    $disk =~ s/\D//g;
    return ($mem || 0, $disk || 0);
}

# Deep, best-effort state capture taken only on a failing iteration. Failures
# are rare, so it is worth collecting the kernel/fs state at failure time to
# point at the root cause (memory fragmentation, slab growth, fs allocation).
sub capture_failure_state {
    my ($iter_dir, $fstype) = @_;
    my $out = "$iter_dir/failure_state";
    assert_script_run("mkdir -p $out");
    script_run("dmesg > $out/dmesg_live.log 2>&1");
    script_run("cp /proc/meminfo $out/ 2>/dev/null");
    script_run("cp /proc/slabinfo $out/ 2>/dev/null");
    script_run("cp /proc/buddyinfo $out/ 2>/dev/null");
    script_run("mount > $out/mounts.log 2>&1");
    script_run("losetup -a > $out/loop.log 2>&1");
    if ($fstype eq 'btrfs') {
        script_run("find /sys/fs/btrfs/*/allocation/ -type f -exec tail -n +1 {} + > $out/btrfs_alloc.log 2>&1");
    }
    elsif ($fstype eq 'xfs') {
        script_run("find /sys/fs/xfs/ -type f -exec tail -n +1 {} + > $out/xfs_stat.log 2>&1");
    }
    elsif ($fstype eq 'ext4') {
        script_run("find /sys/fs/ext4/ -type f -exec tail -n +1 {} + > $out/ext4_stat.log 2>&1");
    }
}

# Preserve the raw per-test logs xfstests writes under results/, before the next
# iteration overwrites them.
sub collect_iteration_logs {
    my ($category, $num, $iter_dir) = @_;
    for my $ext (qw(full out.bad dmesg)) {
        script_run("cp $INST_DIR/results/$category/$num.$ext $iter_dir/ 2>/dev/null");
    }
}

# The failures of the pNFS block layout are sporadic, so the debug data is
# collected for each subtest but only kept for a failed one. A tag, e.g. the
# iteration of the sporadic loop, keeps the uploads apart.
sub finish_pnfs_debug {
    my ($test, $status, $tag) = @_;

    if ($status !~ /FAILED/) {
        stop_pnfs_debug;
        return;
    }
    (my $name = $test) =~ s/\//-/;
    my $tarball = "/opt/pnfs_debug-$name" . ($tag ? "-$tag" : '') . '.tar.gz';
    script_run("cp $INST_DIR/results/$test.full $PNFS_DEBUG_DIR/");
    collect_pnfs_debug($PNFS_DEBUG_DIR, $tarball, failed_fio_ios($test));
    upload_logs($tarball, failok => 1);
}

# Find the failed I/O of fio in the logs of a test, e.g.
#   fio: io_u error on file /opt/nfs/scratch/file2: Invalid argument: read offset=413696, buflen=1024
# and map the file below TEST_DIR or SCRATCH_MNT to its NFS export, see
# Kernel::nfs::collect_pnfs_debug(). Return at most 5 of them.
sub failed_fio_ios {
    my ($test) = @_;
    my @errors = uniq split(/\n/, script_output(
            "grep -ho 'io_u error on file .* offset=[0-9]*, buflen=[0-9]*' $INST_DIR/results/$test.full $PNFS_DEBUG_DIR/fio/*.out 2>/dev/null || true",
            proceed_on_failure => 1));
    my ($test_dir, $test_dev, $scratch_mnt, $scratch_dev, $mount_opts) = split(/\n/, script_output(
            ". $INST_DIR/local.config; printf '%s\\n' \"\$TEST_DIR\" \"\$TEST_DEV\" \"\$SCRATCH_MNT\" \"\$SCRATCH_DEV\" \"\$NFS_MOUNT_OPTIONS\"",
            proceed_on_failure => 1));
    my @ios;
    foreach my $error (@errors) {
        my ($path, $op, $offset, $len) = $error =~ /io_u error on file (\S+): .*: (\w+) offset=(\d+), buflen=(\d+)/ or next;
        foreach ([$scratch_mnt, $scratch_dev], [$test_dir, $test_dev]) {
            my ($mnt, $dev) = @$_;
            next unless $mnt && index($path, "$mnt/") == 0;
            (my $export = $dev) =~ s/^[^:]*://;
            push @ios, {path => $path, op => $op, offset => $offset, len => $len, mnt => $mnt, nfs_dev => $dev,
                mount_opts => $mount_opts, export_path => $export . substr($path, length($mnt))};
            last;
        }
        last if @ios == 5;
    }
    return @ios;
}

# Diff the first passing iteration against the first failing one. Uses a temp
# file instead of process substitution to stay POSIX-shell compatible. Returns
# the path of the generated diff file.
sub build_sporadic_diff {
    my ($dirname, $num, $pass_iter, $fail_iter) = @_;
    my $pass_dir = "$SPORADIC_DIR/$dirname/iter_$pass_iter";
    my $fail_dir = "$SPORADIC_DIR/$dirname/iter_$fail_iter";
    my $diff_file = "$SPORADIC_DIR/$dirname/diff_pass${pass_iter}_fail${fail_iter}.txt";
    my $pass_errors = "$SPORADIC_DIR/$dirname/.pass_errors";

    my @sections = (
        ["Test output ($num.full)", "$num.full"],
        ["Kernel messages ($num.dmesg)", "$num.dmesg"],
        ["Memory before test", 'mem_before.log'],
        ["Disk usage before test", 'disk_before.log'],
    );
    assert_script_run("true > $diff_file");
    for my $section (@sections) {
        my ($title, $file) = @$section;
        script_run("echo '=== $title ===' >> $diff_file");
        script_run("diff -u '$pass_dir/$file' '$fail_dir/$file' >> $diff_file 2>&1 || true");
        script_run("echo >> $diff_file");
    }

    # Error lines present only in the failing run.
    my $pattern = '(error|fail|warn|bug|assert)';
    script_run("echo '=== Error lines only in the failing run ===' >> $diff_file");
    script_run("grep -iE '$pattern' '$pass_dir/$num.full' 2>/dev/null > $pass_errors || true");
    script_run("grep -iE '$pattern' '$fail_dir/$num.full' 2>/dev/null | grep -vxF -f $pass_errors >> $diff_file 2>&1 || true");
    script_run("rm -f $pass_errors");
    return $diff_file;
}

# Summarise the loop outcome: pass rate, per-iteration table with resource
# metrics, average resources by outcome and, when the failure is reproduced
# sporadically, a diff between a passing and a failing iteration.
sub analyze_sporadic_results {
    my ($test_name, $iterations) = @_;
    my ($category, $num) = split(/\//, $test_name);
    (my $dirname = $test_name) =~ s/\//-/;
    my $total = scalar @$iterations;
    my $pass = grep { $_->{result} eq 'PASS' } @$iterations;
    my $fail = $total - $pass;
    my $pass_rate = $total ? sprintf("%.1f%%", $pass / $total * 100) : 'n/a';

    my $summary = "Test: $test_name (mode $SPORADIC_MODE)\n";
    $summary .= "Pass: $pass/$total ($pass_rate)   Fail: $fail/$total\n\n";

    # Per-iteration table: time series (spot failures clustering in time) plus
    # the resource metrics measured at each run start (spot resource pressure).
    $summary .= sprintf("%-5s %-9s %-6s %-7s %-13s %-13s\n",
        'iter', 'time', 'result', 'dur', 'mem_avail(MB)', 'inst_free(MB)');
    for my $it (@$iterations) {
        my $clock = substr(scalar(localtime($it->{timestamp})), 11, 8);
        $summary .= sprintf("[%2d]  %-9s %-6s %-7s %-13s %-13s\n",
            $it->{iter}, $clock, $it->{result}, "$it->{duration}s", $it->{mem_mb}, $it->{disk_mb});
    }

    # Correlation: compare average start-of-run resources between outcomes.
    my $avg = sub {
        my ($key, @rows) = @_;
        return 'n/a' unless @rows;
        my $sum = 0;
        $sum += $_->{$key} for @rows;
        return sprintf("%.0f", $sum / @rows);
    };
    my @passed = grep { $_->{result} eq 'PASS' } @$iterations;
    my @failed = grep { $_->{result} eq 'FAIL' } @$iterations;
    $summary .= "\nResource averages by outcome:\n";
    $summary .= sprintf("  PASS: mem_avail=%s MB  inst_free=%s MB\n", $avg->('mem_mb', @passed), $avg->('disk_mb', @passed));
    $summary .= sprintf("  FAIL: mem_avail=%s MB  inst_free=%s MB\n", $avg->('mem_mb', @failed), $avg->('disk_mb', @failed));

    if ($pass > 0 && $fail > 0) {
        my ($first_pass) = grep { $_->{result} eq 'PASS' } @$iterations;
        my ($first_fail) = grep { $_->{result} eq 'FAIL' } @$iterations;
        my $diff_file = build_sporadic_diff($dirname, $num, $first_pass->{iter}, $first_fail->{iter});
        $summary .= "\nSporadic failure reproduced. Diff (pass #$first_pass->{iter} vs fail #$first_fail->{iter}):\n";
        $summary .= script_output("head -n 100 $diff_file", proceed_on_failure => 1) . "\n";
        $summary .= "Full diff: $diff_file\n";
    }
    elsif ($fail == $total) {
        $summary .= "\nConsistently failing across all iterations (not sporadic).\n";
    }
    else {
        $summary .= "\nConsistently passing across all iterations (failure not reproduced).\n";
    }

    record_info("Sporadic result: $test_name", $summary);
}

# Loop a single flaky test in place, collecting per-iteration resource metrics,
# environment snapshots and logs, then analyse the outcome. The stop condition
# depends on DEBUG_SPORADIC_MODE:
#   fixed      - run exactly DEBUG_SPORADIC_LOOP times (statistics)
#   until_fail - stop at the first failure, up to DEBUG_SPORADIC_LOOP attempts
#   until_pass - loop until DEBUG_SPORADIC_LOOP consecutive passes, capped at
#                DEBUG_SPORADIC_MAX (confirm a fix)
sub run_sporadic_loop {
    my ($self) = @_;
    my $test_name = $self->{test_info}->test->{name};
    my ($category, $num) = split(/\//, $test_name);
    (my $dirname = $test_name) =~ s/\//-/;
    my $test_dir = "$SPORADIC_DIR/$dirname";
    my $cap = ($SPORADIC_MODE eq 'until_pass') ? $SPORADIC_MAX : $SPORADIC_LOOP;

    assert_script_run("mkdir -p $test_dir");
    record_info("Sporadic: $test_name", "Mode $SPORADIC_MODE, up to $cap iterations");

    my @iterations;
    my $consecutive_pass = 0;
    for my $iteration (1 .. $cap) {
        my $iter_dir = "$test_dir/iter_$iteration";
        assert_script_run("mkdir -p $iter_dir");

        my ($mem_mb, $disk_mb) = capture_metrics();
        snapshot_env($iter_dir, 'before');
        my $start_time = time();
        my ($iter_status, $duration) = $self->run_sporadic_once($iteration);
        snapshot_env($iter_dir, 'after');
        collect_iteration_logs($category, $num, $iter_dir);

        my $result = ($iter_status =~ /PASSED/) ? 'PASS' : 'FAIL';
        capture_failure_state($iter_dir, $FSTYPE) if $result eq 'FAIL';
        push @iterations, {
            iter => $iteration, result => $result, duration => $duration,
            timestamp => $start_time, mem_mb => $mem_mb, disk_mb => $disk_mb,
        };
        # The report has one entry for the test: failed if an iteration failed
        $self->{sporadic_status} = $iter_status unless ($self->{sporadic_status} // '') eq 'FAILED';
        record_info("Iter $iteration/$cap: $result", "$test_name -> $iter_status (${duration}s)");

        $consecutive_pass = ($result eq 'PASS') ? $consecutive_pass + 1 : 0;
        last if $SPORADIC_MODE eq 'until_fail' && $result eq 'FAIL';
        last if $SPORADIC_MODE eq 'until_pass' && $consecutive_pass >= $SPORADIC_LOOP;
    }

    analyze_sporadic_results($test_name, \@iterations);
    upload_results($test_name) if $self->{sporadic_status} eq 'FAILED';
    script_run("tar -C $SPORADIC_DIR -czf /var/tmp/sporadic-$dirname.tar.gz $dirname", 600);
    upload_logs("/var/tmp/sporadic-$dirname.tar.gz", timeout => 600, failok => 1);
    return (0, '');
}

# Show the kernel traces of a failed subtest, to make it easier to decide if a
# sporadic failure can be retriggered. Traces that xfstests expects are not
# reported as unexpected: xfstests already filters the <num>.dmesg file, and a
# test that expects traces disables the dmesg check (no check_dmesg flag file).
# A reboot during the test, usually a crash, is always reported.
sub report_kernel_traces {
    my ($test, $duration) = @_;
    my ($category, $num) = split(/\//, $test);
    my $dir = "$INST_DIR/results/$category";
    my $marker = "run fstests $test at";
    my $traces;

    if (script_run("test -f $dir/$num.dmesg") == 0) {
        # The test completed and xfstests did its dmesg check
        $traces = find_kernel_traces(file => "$dir/$num.dmesg");
    }
    elsif (script_run("test -f $dir/check_dmesg") == 0) {
        # The test was stopped before xfstests did its dmesg check.
        # Use the same global filter as xfstests _check_dmesg_filter.
        $traces = find_kernel_traces(
            since => $marker,
            ignore => ['BUG: MAX_LOCKDEP_CHAIN_HLOCKS too low', 'BUG: MAX_STACK_TRACE_ENTRIES too low', 'WARNING: Reset corrupted AGFL'],
            ignore_file => "$dir/dmesg_filter");
    }
    else {
        # The test disables the dmesg check, so its traces are expected
        my $expected = find_kernel_traces(since => $marker);
        if (defined $expected) {
            my $msg = @$expected
              ? "$test disables the xfstests dmesg check, its kernel traces are expected:\n" . join("\n", @$expected)
              : "No kernel trace in $test (it disables the xfstests dmesg check)";
            record_info('Kernel trace', $msg);
            return;
        }
    }

    if (!defined $traces) {
        # No kernel log since the test start. If the SUT runs longer than the
        # test, it did not reboot: the test did not start or the log wrapped.
        my ($uptime) = script_output('cut -d. -f1 /proc/uptime', proceed_on_failure => 1) =~ /(\d+)/;
        if (defined $uptime && $uptime > $duration) {
            record_info('Kernel trace', "No kernel log since the start of $test, but the SUT did not reboot (uptime ${uptime}s, test ${duration}s): the test did not start, or the kernel log wrapped.");
            return;
        }
        my $msg = "No kernel log since the start of $test: the SUT rebooted, usually after a crash.";
        my $kdump = script_output("find $KDUMP_DIR/$category-$num -name '*dmesg*' -type f -print -quit 2>/dev/null", proceed_on_failure => 1);
        if ($kdump =~ m{^/}) {
            my $crash = find_kernel_traces(file => $kdump, since => $marker) // find_kernel_traces(file => $kdump);
            $msg .= "\nKernel traces in the kdump log $kdump:\n" . join("\n", @$crash) if @$crash;
        }
        else {
            $msg .= "\nNo kdump data, look at serial0.txt.";
        }
        record_info('Kernel trace', $msg, result => 'fail');
    }
    elsif (@$traces) {
        my $msg = "Unexpected kernel trace in $test:\n" . join("\n", @$traces);
        record_info('Kernel trace', $msg, result => 'fail');
    }
    else {
        record_info('Kernel trace', "No unexpected kernel trace in $test");
    }
}

1;
