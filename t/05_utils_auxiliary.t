use strict;
use warnings;
use Test::More;
use Test::Warnings;
use Test::MockModule;
use Test::Mock::Time;
use Test::Exception;
use testapi;
use utils;

## Test auxiliary routines.
# Add additional unit tests for auxiliary subroutines (e.g. util.pm) here.


subtest '[script_retry] simulate with local bash: pass' => sub {
    my $mock_utils = Test::MockModule->new('utils');
    # script_run runs the commands on the local machine as bash
    $mock_utils->redefine("script_run", sub { return system("bash -c '$_[0]'"); });
    for my $cmd ('true', 'echo Hello') {
        my $ret = script_retry($cmd, retry => 2, delay => 0, timeout => 1);
        is $ret, 0, "script_retry(true) ret:$ret";
    }
};

subtest '[script_retry] simulate with local bash: fail' => sub {
    my $mock_utils = Test::MockModule->new('utils');
    $mock_utils->redefine("script_run", sub { return system("bash -c '$_[0]'"); });

    dies_ok { script_retry('false', retry => 2, delay => 0, timeout => 1) } 'script_retry(false) is expected to die';

    # die => 0 disable the die
    my $ret = script_retry('false', retry => 2, delay => 0, timeout => 1, die => 0);
    isnt $ret, 0, "script_retry(false, die => 0)";
};

subtest '[script_retry] retry' => sub {
    my $mock_utils = Test::MockModule->new('utils');
    my @calls;
    $mock_utils->redefine("script_run", sub {
            my $cmd_in = $_[0];
            my $ret_val = scalar(@calls) == 0 ? 1 : 0;
            push @calls, {cmd => $cmd_in, ret => $ret_val};
            return $ret_val;
    });

    # called with retry max cap to 5 even if it will only need two retry (due to the way the mock is coded)
    my $ret = script_retry('whatever, none care or run this command', retry => 5, delay => 0, timeout => 1, die => 0);
    for my $call (@calls) {
        note("  C--> Command: '$call->{cmd}' | Returned: '$call->{ret}'");
    }
    is $ret, 0, "script_retry - OK on second try";
    is scalar @calls, 2, "script_retry made exactly 2 attempts";
};

subtest '[script_retry] timeout' => sub {
    # script_run returns undef on timeout (real script_run behavior),
    # script_retry must retry and eventually die.
    # timeout => 1 is arbitrary thanks to Test::Mock::Time
    my $mock_utils = Test::MockModule->new('utils');
    my $called = 0;
    $mock_utils->redefine('script_run', sub { ++$called; return undef });

    dies_ok { script_retry('sleep 10', retry => 3, delay => 0, timeout => 1) }
    'script_retry dies when script_run returns undef (timeout)';
    is $called, 3, 'command called retry times on timeout';
};

subtest '[script_retry] failing command' => sub {
    # script_run returns non-zero (command failure), script_retry must retry
    # and die with the configured fail_message.
    my $mock_utils = Test::MockModule->new('utils');
    my $called = 0;
    $mock_utils->redefine('script_run', sub { ++$called; return 1 });

    throws_ok { script_retry('false', retry => 3, delay => 0, timeout => 1, fail_message => 'will fail') }
    qr/will fail/, 'dies with custom fail_message on failing command';
    is $called, 3, 'command called retry times (retry=3) on failing command';

    # default fail_message when none is given
    $called = 0;
    throws_ok { script_retry('false', retry => 4, delay => 0, timeout => 1) }
    qr/Waiting for Godot/, 'dies with default fail_message when retries are exhausted';
    is $called, 4, 'command called retry times (retry=4) on failing command';
};

subtest '[script_retry] command timeout wrapping' => sub {
    # Collect the command string and the timeout passed to script_run to verify
    # how kill_timeout and retry_grace are wired into the timeout invocation.
    my $mock_utils = Test::MockModule->new('utils');
    my ($cmd, $actual_timeout);
    my $called = 0;
    $mock_utils->redefine('script_run', sub { $cmd = shift; $actual_timeout = shift; ++$called; 0 });

    # default kill_timeout is 5
    is script_retry('true', delay => 0, retry => 2, timeout => 1), 0, 'script_retry(true) is ok mocked to collect call';
    is $cmd, 'timeout -k 5 1 true', 'expected concatenated command (no double spaces), default kill_timeout';
    is $called, 1, 'command called once for successful execution';

    # custom kill_timeout is reflected in the timeout -k argument
    is script_retry('true', delay => 0, retry => 1, timeout => 1, kill_timeout => 9), 0, 'script_retry with kill_timeout=9 succeeds';
    is $cmd, 'timeout -k 9 1 true', 'kill_timeout is reflected in the timeout -k argument';

    # retry_grace is added to the timeout passed to script_run (timeout + retry_grace)
    is script_retry('true', delay => 0, retry => 1, timeout => 2, retry_grace => 20), 0, 'script_retry with retry_grace=20 succeeds';
    is $actual_timeout, 22, 'retry_grace is added to timeout for the script_run call (timeout + retry_grace)';
};

subtest '[script_retry] script_run exception propagates' => sub {
    # An exception thrown by script_run (e.g. an internal timeout) must abort the
    # retry loop immediately and not be masked by further retries.
    my $mock_utils = Test::MockModule->new('utils');
    my $throws_count = 0;
    $mock_utils->redefine('script_run', sub { ++$throws_count; die "script_run timeout\n" });

    throws_ok { script_retry('true', retry => 3, delay => 0, timeout => 1) }
    qr/script_run timeout/, 'script_run exception propagates out of script_retry';
    is $throws_count, 1, 'script_run is called once before the exception aborts the loop';
};

subtest '[script_retry] simulate with local bash: esclamation mark handling' => sub {
    # The tested function has an internal feature
    # moving the esclamation mark at the beginning
    # avoiding problems like:
    #    timeout -k 5 1 ! true ; echo "rc:$?"
    #
    #    timeout: failed to run command ‘!’: No such file or directory
    #    rc:127
    my $mock_utils = Test::MockModule->new('utils');
    my @calls;
    $mock_utils->redefine("script_run", sub {
            push @calls, $_[0];
            return system("bash -c '$_[0]'");
    });

    # Define test cases: [ command, expect_zero_success ]
    my @test_cases = (
        ['! true', 0],
        ['!true', 0],
        ['!false', 1],
        ['! false', 1],
        ['!  false', 1],
    );

    for my $case (@test_cases) {
        my ($cmd, $expect_zero) = @$case;
        my $ret = script_retry($cmd, retry => 2, delay => 0, timeout => 1, die => 0);
        if ($expect_zero) {
            is $ret, 0, "script_retry('$cmd') expected success (0)";
        } else {
            isnt $ret, 0, "script_retry('$cmd') expected failure (not 0)";
        }
        note("\n  C-->  " . join("\n  C-->  ", @calls));
        @calls = ();
    }
};

subtest '[zypper_call] retry_on_timeout' => sub {
    my $mock_utils = Test::MockModule->new('utils');
    my (@cmds, @zypper_rets, %other, @infos, @uploads);
    $mock_utils->redefine(is_serial_terminal => sub { 0 });
    $mock_utils->redefine(record_info => sub { push @infos, "$_[0]: $_[1]" });
    $mock_utils->redefine(upload_logs => sub { push @uploads, $_[0] });
    $mock_utils->redefine(script_output => sub { '' });
    $mock_utils->redefine(script_run => sub {
            my ($cmd, $to) = @_;
            push @cmds, [$cmd, $to];
            return shift @zypper_rets if $cmd =~ /zypper -n ref/;
            return $other{probe} // 0 if $cmd =~ /command -v timeout/;
            return $other{wait120} // 0 if $cmd =~ /timeout 120 sh/;
            return $other{rpm} // 1 if $cmd =~ /pgrep -x zypp-rpm/;
            return $other{wait300} // 0 if $cmd =~ /timeout 300 sh/;
            return 0;
    });
    my $reset = sub { (@cmds, @zypper_rets, %other, @infos, @uploads) = () };

    $reset->();
    @zypper_rets = (0);
    is zypper_call('ref', timeout => 5), 0, 'default: success';
    is scalar(@cmds), 1, 'default: no probe and no cleanup';
    unlike $cmds[0][0], qr/timeout -k/, 'default: zypper is not wrapped';
    is $cmds[0][1], 5, 'default: script_run timeout unchanged';

    $reset->();
    @zypper_rets = (124, 0);
    is zypper_call('ref', timeout => 5, retry_on_timeout => 1), 0, 'AC1: retries after timeout and succeeds';
    my @z = grep { $_->[0] =~ /zypper -n ref/ } @cmds;
    is scalar(@z), 2, 'AC1: zypper ran twice';
    like $z[0][0], qr/^timeout -k 60 5 zypper -n ref/, 'first attempt is wrapped in timeout';
    is $z[0][1], 95, 'script_run timeout covers timeout + kill grace + margin';
    like $z[1][0], qr/^ZYPP_LOCK_TIMEOUT=\$\{ZYPP_LOCK_TIMEOUT:-120\} timeout -k 60 5 zypper/, 'AC2: retry sets ZYPP_LOCK_TIMEOUT';
    ok((grep { $_->[0] =~ /pgrep -x "zypper\|zypp-rpm"/ } @cmds), 'AC2: waited for zypper and zypp-rpm to exit');
    ok((grep { /Retry 1\/1/ } @infos), 'retry reported');

    $reset->();
    @zypper_rets = (137, 0);
    is zypper_call('ref', timeout => 5, retry_on_timeout => 1), 0, '137 (killed by timeout -k) is retried too';

    $reset->();
    @zypper_rets = (124, 124, 124);
    throws_ok { zypper_call('ref', timeout => 5, retry_on_timeout => 2) } qr/did not finish in 5 seconds after 3 attempt/, 'AC3: dies when all attempts time out';
    is_deeply \@uploads, ['/var/log/zypper.log'], 'AC3: zypper.log uploaded';
    is scalar(grep { $_->[0] =~ /zypper -n ref/ } @cmds), 3, 'AC3: zypper ran retry_on_timeout + 1 times';

    $reset->();
    @zypper_rets = (124, 0);
    %other = (wait120 => 124, rpm => 0, wait300 => 0);
    is zypper_call('ref', timeout => 5, retry_on_timeout => 1), 0, 'AC2: zypp-rpm still running is waited for longer, then retried';
    ok((grep { /zypp-rpm running/ } @infos), 'long wait reported');

    $reset->();
    @zypper_rets = (124, 0);
    %other = (wait120 => 124, rpm => 0, wait300 => 124);
    throws_ok { zypper_call('ref', timeout => 5, retry_on_timeout => 1) } qr/still running/, 'AC2: dies instead of retrying while zypp-rpm runs';
    is scalar(grep { $_->[0] =~ /zypper -n ref/ } @cmds), 1, 'no second attempt';

    $reset->();
    @zypper_rets = (124, 0);
    %other = (wait120 => 124, rpm => 1);
    throws_ok { zypper_call('ref', timeout => 5, retry_on_timeout => 1) } qr/still running/, 'dies if zypper does not exit even without zypp-rpm';

    $reset->();
    @zypper_rets = (0);
    %other = (probe => 1);
    is zypper_call('ref', timeout => 5, retry_on_timeout => 1), 0, 'no timeout command: still works';
    unlike $cmds[-1][0], qr/timeout -k/, 'no timeout command: zypper is not wrapped';
    ok((grep { /retry_on_timeout ignored/ } @infos), 'no timeout command: reported');

    $reset->();
    @zypper_rets = (1);
    throws_ok { zypper_call('ref', timeout => 5, retry_on_timeout => 1) } qr/failed with code 1/, 'other failures are not retried';
    is scalar(grep { $_->[0] =~ /zypper -n ref/ } @cmds), 1, 'zypper ran once on non-timeout failure';
};

subtest '[zypper_call] network retry on maintenance flavors' => sub {
    my $mock_utils = Test::MockModule->new('utils');
    my (@zypper_rets, @soft, $runs);
    $mock_utils->redefine(is_serial_terminal => sub { 0 });
    $mock_utils->redefine(upload_logs => sub { });
    $mock_utils->redefine(script_output => sub { '' });
    $mock_utils->redefine(record_soft_failure => sub { push @soft, $_[0] });
    $mock_utils->redefine(script_run => sub {
            my ($cmd) = @_;
            if ($cmd =~ /zypper -n ref/) { $runs++; return shift @zypper_rets }
            return 1 if $cmd =~ /^grep /;
            return 0;
    });
    my $reset = sub { (@zypper_rets, @soft) = (); $runs = 0 };

    for my $flavor (qw(Online-Increments Online-Kernel-RT-Increments Server-DVD-Updates SLES-Incidents)) {
        set_var('FLAVOR', $flavor);
        for my $code (8, 106) {
            $reset->();
            @zypper_rets = ($code, 0);
            is zypper_call('ref'), 0, "$flavor: exit $code is retried";
            is $runs, 2, "$flavor: zypper ran twice after exit $code";
            like $soft[0], qr/poo#52319/, "$flavor: retry recorded as soft failure";
        }
    }

    set_var('FLAVOR', 'Online-Increments');
    $reset->();
    @zypper_rets = (106) x 5;
    is zypper_call('ref', exitcode => [0, 106]), 106, 'allowed exit code is returned after the last attempt';
    is $runs, 5, 'zypper ran 5 times';
    is scalar(@soft), 5, 'one soft failure per retry';

    $reset->();
    @zypper_rets = (107);
    throws_ok { zypper_call('ref') } qr/failed with code 107/, 'other exit codes are not retried';
    is $runs, 1, 'zypper ran once on exit 107';

    set_var('FLAVOR', 'Online');
    $reset->();
    @zypper_rets = (106);
    throws_ok { zypper_call('ref') } qr/failed with code 106/, 'non-maintenance flavor: exit 106 is not retried';
    is $runs, 1, 'non-maintenance flavor: zypper ran once';
    is scalar(@soft), 0, 'non-maintenance flavor: no soft failure';

    set_var('FLAVOR', undef);
};

subtest 'validate_script_output_retry' => sub {
    my $module = Test::MockModule->new('testapi');

    my $basetest = Test::MockModule->new('basetest');
    $basetest->noop('record_resultfile');
    $autotest::current_test = new basetest;

    $module->mock('script_output', sub { 'foo' });
    lives_ok { validate_script_output_retry('echo foo', qr/foo/, retry => 2) } 'Do not throw exception';
    throws_ok { validate_script_output_retry('echo foo', qr/bar/, retry => 2, delay => 0) } qr/validate output/, 'Exception thrown';

    my @results;
    $module->mock('script_output', sub { shift @results });

    @results = qw(1 2 3 foo);
    lives_ok { validate_script_output_retry('echo foo', qr/foo/, retry => 4, delay => 0) } 'Success on 4th retry';
    @results = qw(1 2 3 foo);
    throws_ok { validate_script_output_retry('echo foo', qr/foo/, retry => 3, delay => 0) } qr/validate output/, 'Not enough retries';
};

subtest '[random_string] length and charset' => sub {
    is length(random_string()), 4, 'default length is 4';
    # Regression test: before the fix, random_string ignored the length argument and returned 4 characters.
    is length(random_string(8)), 8, 'custom length 8';
    is length(random_string(32)), 32, 'custom length 32';
    like random_string(16), qr/^[A-Za-z0-9]{16}$/, 'contains only alphanumeric characters';
};

done_testing;
