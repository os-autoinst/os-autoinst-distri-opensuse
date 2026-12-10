use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use testapi;
use utils;

# One ordered log for every mocked call, so tests can assert sequence, not just presence.
my @calls;
my @serial_calls;

sub setup_mocks {
    my (%args) = @_;
    @calls = ();
    @serial_calls = ();
    my $m = Test::MockModule->new('utils');
    $m->redefine(has_ttys => sub { 1 });
    $m->redefine(script_run => sub {
            my ($cmd) = @_;
            push @calls, "script:$cmd";
            return $args{logger} ? 0 : 1 if $cmd eq 'test -x /usr/bin/logger';
            return 0 if $cmd eq 'test -w /proc/sysrq-trigger';
            return 0;
    });
    $m->redefine(enter_cmd => sub { push @calls, "enter:$_[0]"; });
    $m->redefine(wait_serial => sub { push @serial_calls, $_[0]; push @calls, 'serial'; return 1; });
    $m->redefine(send_key => sub { push @calls, "key:$_[0]"; });
    $m->redefine(check_screen => sub { return 0; });
    return $m;
}

# Index of the first entry in @calls that satisfies $pred, or -1.
sub first_index {
    my ($pred) = @_;
    for my $i (0 .. $#calls) {
        local $_ = $calls[$i];
        return $i if $pred->($_);
    }
    return -1;
}

subtest 'sysrq w goes through enter_cmd, t through script_run, sync runs with logger' => sub {
    my $m = setup_mocks(logger => 1);
    show_tasks_in_blocked_state();

    ok((grep { $_ eq 'script:echo t > /proc/sysrq-trigger' } @calls), "'t' trigger goes through script_run");
    ok((grep { $_ eq 'enter:echo w > /proc/sysrq-trigger' } @calls), "'w' trigger goes through enter_cmd");
    ok(!(grep { $_ eq 'script:echo w > /proc/sysrq-trigger' } @calls), "'w' trigger is not sent through script_run");
    is(scalar @serial_calls, 1, 'wait_serial called once');
    ok('SysRq : Show Blocked State' =~ $serial_calls[0], 'wait_serial matches the blocked-state headline');
    ok((grep { /logger .*End of show_tasks_in_blocked_state/ } @calls), 'end logger line still written when logger is available');
    undef $m;
};

subtest 'shell-idle sync runs after wait_serial, with logger' => sub {
    my $m = setup_mocks(logger => 1);
    show_tasks_in_blocked_state();

    my $serial_at = first_index(sub { $_ eq 'serial' });
    my $sync_at = first_index(sub { $_ eq 'script:true' });
    ok($serial_at >= 0, 'wait_serial recorded in call order');
    ok($sync_at >= 0, 'script_run(true) recorded in call order');
    cmp_ok($sync_at, '>', $serial_at, 'shell-idle sync runs after wait_serial, not before it');
    undef $m;
};

subtest 'shell-idle sync runs after wait_serial, without logger' => sub {
    my $m = setup_mocks(logger => 0);
    show_tasks_in_blocked_state();

    my $serial_at = first_index(sub { $_ eq 'serial' });
    my $sync_at = first_index(sub { $_ eq 'script:true' });
    ok($sync_at >= 0, 'script_run(true) runs without logger');
    cmp_ok($sync_at, '>', $serial_at, 'sync after wait_serial even without logger');
    ok(!(grep { /logger/ && $_ ne 'script:test -x /usr/bin/logger' } @calls), 'no logger lines written without logger');
    ok((grep { $_ eq 'enter:echo w > /proc/sysrq-trigger' } @calls), "'w' trigger still goes through enter_cmd");
    undef $m;
};

done_testing;
