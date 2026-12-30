use strict;
use warnings;
use Test::More;
use Test::MockModule;
use testapi qw(set_var);
use main_common;

my @scheduled;
my $autotest_mock = Test::MockModule->new('autotest');
$autotest_mock->mock(loadtest => sub { push @scheduled, $_[0] });

sub schedule_extra_tests {
    my ($distri, $version) = @_;
    @scheduled = ();
    set_var('DISTRI', $distri);
    set_var('VERSION', $version);
    main_common::load_extra_tests_opensuse();
    return grep { m{^tests/console/syncthing\.pm$} } @scheduled;
}

subtest 'schedule syncthing on supported openSUSE Tumbleweed' => sub {
    ok schedule_extra_tests('opensuse', 'Tumbleweed'), 'syncthing scheduled on Tumbleweed';
};

subtest 'schedule syncthing on openSUSE Leap 15.4 and newer' => sub {
    ok schedule_extra_tests('opensuse', $_), "syncthing scheduled on Leap $_" for qw(15.4 15.6 16.0 16.2);
};

subtest 'do not schedule syncthing on openSUSE Leap before 15.4' => sub {
    ok !schedule_extra_tests('opensuse', $_), "syncthing not scheduled on Leap $_" for qw(15.1 15.2 15.3);
};

done_testing;
