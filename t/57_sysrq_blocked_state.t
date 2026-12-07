use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use testapi;
use utils;

my @script_calls;
my @enter_calls;
my @serial_calls;
my @key_calls;

sub setup_mocks {
    my (%args) = @_;
    @script_calls = ();
    @enter_calls = ();
    @serial_calls = ();
    @key_calls = ();
    my $m = Test::MockModule->new('utils');
    $m->redefine(has_ttys => sub { 1 });
    $m->redefine(script_run => sub {
            my ($cmd) = @_;
            push @script_calls, $cmd;
            return $args{logger} ? 0 : 1 if $cmd eq 'test -x /usr/bin/logger';
            return 0 if $cmd eq 'test -w /proc/sysrq-trigger';
            return 0;
    });
    $m->redefine(enter_cmd => sub { push @enter_calls, $_[0]; });
    $m->redefine(wait_serial => sub { push @serial_calls, $_[0]; return 1; });
    $m->redefine(send_key => sub { push @key_calls, $_[0]; });
    $m->redefine(check_screen => sub { return 0; });
    return $m;
}

subtest 'sysrq w goes through enter_cmd, t through script_run, sync runs with logger' => sub {
    my $m = setup_mocks(logger => 1);
    show_tasks_in_blocked_state();

    ok((grep { $_ eq 'echo t > /proc/sysrq-trigger' } @script_calls), "'t' trigger goes through script_run");
    is_deeply(\@enter_calls, ['echo w > /proc/sysrq-trigger'], "'w' trigger goes through enter_cmd");
    ok(!(grep { $_ eq 'echo w > /proc/sysrq-trigger' } @script_calls), "'w' trigger is not sent through script_run");
    is(scalar @serial_calls, 1, 'wait_serial called once');
    ok('SysRq : Show Blocked State' =~ $serial_calls[0], 'wait_serial matches the blocked-state headline');
    ok((grep { $_ eq 'true' } @script_calls), 'shell-idle sync script_run(true) runs after wait_serial');
    ok((grep { /logger .*End of show_tasks_in_blocked_state/ } @script_calls), 'end logger line still written when logger is available');
    undef $m;
};

subtest 'shell-idle sync runs even without logger' => sub {
    my $m = setup_mocks(logger => 0);
    show_tasks_in_blocked_state();

    ok((grep { $_ eq 'true' } @script_calls), 'script_run(true) runs without logger');
    ok(!(grep { /logger/ && $_ ne 'test -x /usr/bin/logger' } @script_calls), 'no logger lines written without logger');
    is_deeply(\@enter_calls, ['echo w > /proc/sysrq-trigger'], "'w' trigger still goes through enter_cmd");
    undef $m;
};

done_testing;
