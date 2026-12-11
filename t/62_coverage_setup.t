use strict;
use warnings;
use FindBin '$Bin';
use Test::More;

do "$Bin/../tests/coverage/coverage_setup.pm"
  or die $@ || $! || 'Failed to load tests/coverage/coverage_setup.pm';

# rpm_versions parses the --qf output and ignores rpm's "not installed" line.
my $out = "procps 4.0.7-2.2\nprocps-debuginfo 4.0.7-2.1\n"
  . "package gpg2-debuginfo is not installed\n"
  . "tar 1.35-10.1\n";
my $evr = main::rpm_versions($out);
is $evr->{procps}, '4.0.7-2.2', 'target version parsed';
is $evr->{tar}, '1.35-10.1', 'second target version parsed';
ok !exists $evr->{package}, '"not installed" line ignored';
is scalar(keys %$evr), 2, 'only real name/version pairs kept';

# Duplicate lines (e.g. multilib) do not crash and keep the version.
is main::rpm_versions("glibc 2.4-1\nglibc 2.4-1\n")->{glibc}, '2.4-1', 'duplicate lines keep the version';

# debuginfo_specs pins the exact installed version-release for each target.
my $targets = {procps => ['/usr/bin/ps'], tar => '/usr/bin/tar'};
is_deeply [main::debuginfo_specs($targets, {procps => '4.0.7-2.2', tar => '1.35-10.1'})],
  ['procps-debuginfo=4.0.7-2.2', 'tar-debuginfo=1.35-10.1'],
  'debuginfo is pinned to the installed version-release';

done_testing;
