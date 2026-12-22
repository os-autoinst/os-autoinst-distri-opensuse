use strict;
use warnings;
use List::Util qw(all);
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use testapi;
use sles4sap::sap_deployment_automation_framework::sdaf_registration;

my $class = 'sles4sap::sap_deployment_automation_framework::sdaf_registration';

subtest '[registration_data] Verify data structure' => sub {
    my $registration = sles4sap::sap_deployment_automation_framework::sdaf_registration->new();
    my $reg_data = $registration->registration_data;
    my @expected_checks = qw(zypper_lr suseconnect guestregister_state guestregister_journal zypper_ref);
    my @expected_attributes = qw(description rc cmd_out state command timeout);

    is(ref($reg_data), 'HASH', 'Registration data are stored as HASH.');
    my @data_keys = keys(%{$reg_data});
    for my $check_name (@expected_checks) {
        ok((grep /$check_name/, @data_keys), "Key for '$check_name' exists");
        ok((all { exists $reg_data->{$check_name}{$_} } @expected_attributes), "Key '$check_name' contains all expected attributes");
        ok(($reg_data->{$check_name}{description}), "Key '$check_name' has a defined description");
        ok(!defined($reg_data->{$check_name}{rc}), "Key '$check_name' has clean initial RC");
        ok(!defined($reg_data->{$check_name}{cmd_out}), "Key '$check_name' has clean initial cmd out");
        ok(!defined($reg_data->{$check_name}{state}), "Key '$check_name' has clean initial state");
        ok($reg_data->{$check_name}{command}, "Key '$check_name' has defined command");
    }
};

subtest '[_collect_data] Check command composition' => sub {
    my $mock_function = Test::MockModule->new($class, no_auto => 1);
    my @calls;
    $mock_function->redefine(script_output => sub { push(@calls, @_); return "output\n==RC==0"; });
    my $registration = $class->new();

    $registration->_collect_data();
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /set \+e/, @calls), 'Script must not stop at a failing command');
    ok((grep /echo "==RC==\$\?"/, @calls), 'Script prints return code of the command');
    for my $name (sort keys %{$registration->registration_data}) {
        my $data = $registration->registration_data->{$name};
        ok((grep /timeout -k \d+ $data->{timeout} \Q$data->{command}\E 2>&1/, @calls), "Check '$name' command runs with timeout");
    }
};

subtest '[registercloudguest_clean] Check command composition' => sub {
    my $mock_function = Test::MockModule->new($class, no_auto => 1);
    my @calls;
    $mock_function->redefine(script_run => sub { push(@calls, grep { defined } @_); return 0; });
    my $registration = $class->new();

    $registration->registercloudguest_clean();
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /registercloudguest --clean/, @calls), 'Check main command');

    @calls = ();
    $registration->registercloudguest_clean(sudo => 1);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /sudo/, @calls), 'Command runs with sudo');
};

subtest '[registration_repair] Check register command composition' => sub {
    my $mock_function = Test::MockModule->new($class, no_auto => 1);
    my @calls;
    $mock_function->redefine(is_registered => sub { return 0; });
    $mock_function->redefine(registercloudguest_clean => sub { return; });
    $mock_function->redefine(script_run => sub { push(@calls, @_); return 0; });
    my $registration = $class->new();

    $registration->registration_repair(sleep => 0, retries => 1);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /registercloudguest --force-new/, @calls), 'Check main command');

    @calls = ();
    $registration->registration_repair(sleep => 0, sudo => 1, retries => 1);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /sudo/, @calls), 'Command runs with sudo');
};

subtest '[registration_repair] Check service restart command composition' => sub {
    my $mock_function = Test::MockModule->new($class, no_auto => 1);
    my @calls;
    $mock_function->redefine(is_registered => sub { return 0; });
    $mock_function->redefine(registercloudguest_clean => sub { return; });
    $mock_function->redefine(script_run => sub { push(@calls, @_); return 0; });
    my $registration = $class->new();

    $registration->registration_repair(sleep => 0, retries => 1);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /systemctl restart guestregister.service/, @calls), 'Check main command');

    @calls = ();
    $registration->registration_repair(sleep => 0, sudo => 1, retries => 1);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((grep /sudo systemctl restart/, @calls), 'Command runs with sudo');
};

subtest '[is_registered] Registration check logic' => sub {
    my $mock_function = Test::MockModule->new($class, no_auto => 1);
    $mock_function->redefine(_collect_data => sub { return; });
    $mock_function->noop('record_info');

    my %valid_data = (
        zypper_lr => {rc => 0, cmd_out => '1 | repo | Yes | Yes'},
        suseconnect => {rc => 0, cmd_out => 'Registered'},
        guestregister_state => {rc => 3, cmd_out => 'inactive'},
        guestregister_journal => {rc => 0, cmd_out => 'OK'},
        zypper_ref => {rc => 0, cmd_out => 'OK'},
    );

    my %invalid_data = (
        zypper_lr => {rc => 42, cmd_out => 'No repo...'},
        suseconnect => {rc => 42, cmd_out => 'Not Registered'},
        guestregister_state => {rc => 0, cmd_out => 'failed'},
        guestregister_journal => {rc => 42, cmd_out => 'BAAAD'},
        zypper_ref => {rc => 42, cmd_out => 'Twisted and wicked'},
    );

    my $registration = $class->new(registration_data => {%valid_data});
    ok $registration->is_registered(quiet => 1), 'System is registered when all checks pass';

    $registration->{registration_data} = {%invalid_data};
    ok !$registration->is_registered(quiet => 1), 'System is not registred with failing checks';
};

done_testing;
