use strict;
use warnings;
use Test::More;
use Test::Warnings;

use Utils::Systemd;

use Test::MockModule;
my $systemd = Test::MockModule->new('Utils::Systemd', no_auto => 1);
my @calls;
$systemd->redefine(script_run => sub { push @calls, @_; });
disable_and_stop_service('foo', ignore_failure => 1);
like $calls[0], qr/systemctl.*disable foo/, 'script_run called with arguments';

my @queued_output;
my @list_calls;
my @asserted;
my @infos;
$systemd->redefine(script_output => sub { push @list_calls, $_[0]; return shift @queued_output; });
$systemd->redefine(assert_script_run => sub { push @asserted, $_[0]; });
$systemd->redefine(record_info => sub { push @infos, [@_]; });

# Timers found: mask every unit ending in .timer, service names are ignored
@queued_output = ("Mon 2026-12-21 10:26:08 UTC 7min - - snapper-cleanup.timer snapper-cleanup.service\n"
      . "Tue 2026-12-22 00:51:26 UTC 14h Mon 2026-12-21 09:18:02 UTC - logrotate.timer logrotate.service\n");
@list_calls = ();
@asserted = ();
@infos = ();
disable_all_timers();
is $list_calls[0], 'systemctl list-timers --all --no-legend --no-pager', 'list-timers queried with --all and --no-legend';
is $asserted[0], 'systemctl --no-pager mask --now snapper-cleanup.timer logrotate.timer', 'mask command carries all timer units';
is_deeply $infos[0], ['Masking timers', 'snapper-cleanup.timer, logrotate.timer'], 'masked timers recorded';

# No timers found: nothing is masked
@queued_output = ('');
@list_calls = ();
@asserted = ();
@infos = ();
disable_all_timers();
is scalar @asserted, 0, 'no mask command when no timers found';
is_deeply $infos[0], ['Masking timers', 'No timers found, nothing to mask'], 'empty timer list recorded';

done_testing;
