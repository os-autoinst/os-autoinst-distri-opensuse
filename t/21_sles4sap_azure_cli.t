use strict;
use warnings;
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use Test::Mock::Time;
use List::Util qw(any none);
use JSON::PP;
use sles4sap::azure_cli;

subtest '[az_img_from_vhd_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_img_from_vhd_create(resource_group => 'Arlecchino', name => 'Zanni', source => 'BeppeNappa.vhd');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az image create/ } @calls), 'command creates image');
    ok((any { /--resource-group Arlecchino/ } @calls), 'RG is correctly used');
    ok((any { /-n Zanni/ } @calls), 'name is correctly used');
    ok((any { /--source BeppeNappa.vhd/ } @calls), 'source is correctly used');
};

subtest '[az_group_create] missing args' => sub {
    dies_ok { az_img_from_vhd_create(name => 'Arlecchino', source => 'BeppeNappa.vhd'); } 'Die for missing argument resource_group';
    dies_ok { az_img_from_vhd_create(recource_group => 'Arlecchino', source => 'BeppeNappa.vhd') } 'Die for missing argument name';
    dies_ok { az_img_from_vhd_create(recource_group => 'Arlecchino', name => 'Zanni') } 'Die for missing argument source';
};

subtest '[az_group_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_group_create(name => 'Arlecchino', region => 'Pulcinella');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az group create/ } @calls), 'Correct composition of the main command');
    ok((any { /--location Pulcinella/ } @calls), '--location');
    ok((any { /--name Arlecchino/ } @calls), '--name');
};

subtest '[az_group_create] missing args' => sub {
    dies_ok { az_group_create(region => 'Pulcinella') } 'Die for missing argument name';
    dies_ok { az_group_create(name => 'Arlecchino') } 'Die for missing argument region';
};

subtest '[az_group_name_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0];
            return if grep /err.log/, $_[0];
            return '["Arlecchino","Truffaldino"]' if grep /out.json/, $_[0]; });

    my $res = az_group_name_get();

    note("\n  -->  " . join("\n  -->  ", @calls));

    ok((any { /az group list/ } @calls), 'Correct composition of the main command');
    ok((any { /cat err.log/ } @calls), 'The error file was read');
    is_deeply($res, ["Arlecchino", "Truffaldino"], 'Data matches expected array');
};

subtest '[az_group_name_get] query' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0];
            return if grep /err.log/, $_[0];
            return '["Arlecchino","Truffaldino"]' if grep /out.json/, $_[0]; });

    az_group_name_get(query => 'MASCHERA');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /--query.*MASCHERA/ } @calls), 'Correct composition of the query argument');
};

subtest '[az_group_exists] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return 'true' if grep /out.json/, $_[0]; });

    az_group_exists(name => 'Pantalone');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /group exists/ } @calls), 'Correct composition of the main command');
    ok((grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"'), 'Correct argument about resource group name');
};

subtest '[az_group_exists] Test return values' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { return 0; });
    my @passing_values = ('true', 'false');

    for my $value (@passing_values) {
        $azcli->redefine(script_output => sub {
                return 'out.json' if grep /az.json/, $_[0];
                return $value if grep /out.json/, $_[0]; });
        ok(JSON::PP::is_bool(az_group_exists(name => 'Pantalone')), "Pass with boolean value '$value' returned.");
    }
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return 'Valore non valido' if grep /out.json/, $_[0]; });
    dies_ok { az_group_exists(name => 'Pantalone') } 'Fail with non boolean value returned';
};

subtest '[az_group_delete]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az => sub { my %args = @_; push @calls, $args{az_args}; return {rc => 0}; });

    az_group_delete(name => 'Arlecchino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /group delete/ } @calls), 'Correct composition of the main command');
    ok((none { /^az\s/ } @calls), 'Command "az" must not be present in az_args');
};

subtest '[az_network_vnet_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_vnet_create(
        resource_group => 'Arlecchino',
        region => 'Pulcinella',
        vnet => 'Pantalone');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network vnet create/ } @calls), 'Correct composition of the main command');
    ok((any { /--name Pantalone/ } @calls), 'Correct --name argument');
};

subtest '[az_network_vnet_create] vnet snet' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_vnet_create(
        resource_group => 'Arlecchino',
        region => 'Pulcinella',
        vnet => 'Pantalone',
        snet => 'Colombina');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /--name Pantalone/ } @calls), 'Correct --name argument');
    ok((any { /--address-prefixes/ } @calls), 'Present --address-prefixes argument');
    ok((any { /--subnet-name/ } @calls), 'Present --subnet-name argument');
    ok((any { /--subnet-prefixes/ } @calls), 'Present --subnet-prefixes argument');
};

subtest '[az_network_vnet_create] Invalid patterns that NetAddr::IP->new cannot fix' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    foreach my $arg (qw(address_prefixes subnet_prefixes)) {
        foreach my $test_pattern (qw(192.168..0/16 192.068.0.0/16 1192.168.0.0/16)) {
            dies_ok { az_network_vnet_create(
                    resource_group => 'Arlecchino',
                    region => 'Pulcinella',
                    vnet => 'Pantalone',
                    snet => 'Colombina',
                    $arg => $test_pattern) } "Die for invalid IP $test_pattern as argument $arg";
            ok scalar @calls == 0, "No call to assert_script_run, croak before to run the command for invalid IP $test_pattern as argument $arg";
            note("\n  -->  " . join("\n  -->  ", @calls));
            @calls = ();
        }
    }
};

subtest '[az_network_vnet_create] Invalid patterns that NetAddr::IP->new can fix' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    foreach my $arg (qw(address_prefixes subnet_prefixes)) {
        foreach my $test_pattern (qw(192.168.0/16 192.168.000.000/16 192.168.0.0)) {
            az_network_vnet_create(
                resource_group => 'Arlecchino',
                region => 'Pulcinella',
                vnet => 'Pantalone',
                snet => 'Colombina',
                $arg => $test_pattern);
            ok scalar @calls == 1, "assert_script_run called for pattern $test_pattern as argument $arg";
            note("\n NetAddr transforms $test_pattern in -->  " . join("\n  -->  ", @calls));
            note("\n  -->  " . join("\n  -->  ", @calls));
            @calls = ();
        }
    }
};

subtest '[az_network_vnet_create] valid patterns' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    foreach my $arg (qw(address_prefixes subnet_prefixes)) {
        foreach my $test_pattern (qw(192.168.0.0/16 192.0.0.0/16 2.168.0.0/16 10.4.104.0/21)) {
            az_network_vnet_create(
                resource_group => 'Arlecchino',
                region => 'Pulcinella',
                vnet => 'Pantalone',
                snet => 'Colombina',
                $arg => $test_pattern);
            ok scalar @calls > 0, "Some calls to assert_script_run for valid IP $test_pattern as argument $arg";
            note("\n  -->  " . join("\n  -->  ", @calls));
            @calls = ();
        }
    }
};

subtest '[az_network_vnet_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '{"name": "Arlecchino"}' if grep /out.json/, $_[0]; });

    my $res = az_network_vnet_get(resource_group => 'Arlecchino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network vnet list/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_nsg_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_nsg_create(
        resource_group => 'Arlecchino',
        name => 'Brighella');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nsg create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_nsg_rule_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_nsg_rule_create(
        resource_group => 'Arlecchino',
        nsg => 'Brighella',
        name => 'Pantalone',
        port => 22);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nsg rule create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_publicip_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_publicip_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network public-ip create/ } @calls), 'Correct composition of the main command');
    ok((none { /allocation-method/ } @calls), 'No argument --allocation-method');
    ok((none { /zone/ } @calls), 'No argument --zone');
};

subtest '[az_network_publicip_create] with optional arguments' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_publicip_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        allocation_method => 'Static',
        zone => 'Venezia Mestre');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /--allocation-method Static/ } @calls), 'Argument --allocation-method');
    ok((any { /--zone Venezia Mestre/ } @calls), 'Argument --zone');
};

subtest '[az_network_publicip_get] missing argument' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my %run_args;

    dies_ok { az_network_publicip_get(name => 'Truffaldino') } 'Die for missing argument resource_group';
    dies_ok { az_network_publicip_get(resource_group => 'Arlecchino') } 'Die for missing argument name';
};

subtest '[az_network_publicip_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my %run_args;
    $azcli->redefine(assert_script_run => sub {
            push @calls, shift;
    });
    $azcli->redefine(script_run => sub {
            push @calls, shift;
            %run_args = @_;
            return 0;
    });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    my $res = az_network_publicip_get(
        resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    is $res, '10.0.0.1', 'Return public IP address';
    ok((any { /az network public-ip show/ } @calls), 'Correct command composition');
    ok((any { /--resource-group Arlecchino/ } @calls), 'Check for argument "--resource-group"');
    ok((any { /--name Truffaldino/ } @calls), 'Check for argument "--name"');
    ok((any { /--query "ipAddress"/ } @calls), 'Check for argument "--query"');
};

subtest '[az_network_publicip_get] timeout' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my %run_args;
    $azcli->redefine(assert_script_run => sub {
            push @calls, shift;
    });
    $azcli->redefine(script_run => sub {
            push @calls, shift;
            %run_args = @_;
            return 0;
    });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    # Optional timeout
    az_network_publicip_get(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        timeout => 42);

    note("\n  -->  " . join("\n  -->  ", @calls));
    is $run_args{timeout}, 42, 'Pass timeout to az / script_run';
};

subtest '[az_network_publicip_get] return undef when script_run fails (non-zero exit code e.g. ResourceNotFound)' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(assert_script_run => sub {
            push @calls, shift;
            return 0;
    });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    # Return undef when script_run fails (non-zero exit code e.g. ResourceNotFound)
    $azcli->redefine(script_run => sub {
            push @calls, shift;
            return 3; });

    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef on command failure';

    note("\n  -->  " . join("\n  -->  ", @calls));
};

subtest '[az_network_publicip_get] return undef when script_run times out' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(assert_script_run => sub {
            push @calls, shift;
            return 0;
    });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    # Return undef when script_run times out (returns undef)
    $azcli->redefine(script_run => sub {
            push @calls, shift;
            return undef; });

    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef on timeout';

    note("\n  -->  " . join("\n  -->  ", @calls));
};

subtest '[az_network_publicip_get] return undef when command output is empty or whitespace' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(assert_script_run => sub {
            push @calls, shift;
            return 0;
    });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    # Return undef when command output is empty or whitespace
    $azcli->redefine(script_run => sub {
            push @calls, shift;
            return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '   ' if grep /out\.json/, $_[0];
            return '';
    });

    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef on empty output';

    note("\n  -->  " . join("\n  -->  ", @calls));
};

subtest '[az_network_publicip_get] soft_timeout' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my %run_args;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, shift; %run_args = @_; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az\.json/, $_[0];
            return 'err.log' if grep /az\.err/, $_[0];
            return '"10.0.0.1"' if grep /out\.json/, $_[0];
            return '';
    });

    az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino');
    ok((none { /timeout -k/ } @calls), 'No timeout command without soft_timeout');

    @calls = ();
    az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino', soft_timeout => 42);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /^timeout -k 10 42 az network public-ip show/ } @calls), 'timeout command before az');
    is $run_args{timeout}, 62, 'script_run waits longer than the timeout command';
};

subtest '[az_network_publicip_get] retry' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @results;
    my $attempts = 0;
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(az => sub { $attempts++; return shift @results; });

    @results = ({rc => 124, output => {}, error => ''}, {rc => 0, output => '10.0.0.1', error => ''});
    my $start_time = time();
    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), '10.0.0.1', 'Return IP after a timeout';
    is $attempts, 2, 'Stop at the first success';
    is(time() - $start_time, 10, 'Wait retry_delay after the first failure');

    $attempts = 0;
    @results = map { {rc => 124, output => {}, error => ''} } 1 .. 3;
    $start_time = time();
    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef when all attempts fail';
    is $attempts, 3, 'All attempts are done';
    is(time() - $start_time, 30, 'Delay grows at each attempt: 10s + 20s');

    $attempts = 0;
    @results = ({rc => 3, output => {}, error => 'ERROR: (ResourceNotFound) not found'});
    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef for missing resource';
    is $attempts, 1, 'Missing resource is not retried';

    $attempts = 0;
    @results = map { {rc => 0, output => {}, error => ''} } 1 .. 3;
    is az_network_publicip_get(resource_group => 'Arlecchino', name => 'Truffaldino'), undef, 'Return undef when output is not a scalar';
    is $attempts, 3, 'Non-scalar output is retried';
};

subtest '[az_network_lb_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_lb_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        vnet => 'Pantalone',
        snet => 'Colombina',
        backend => 'Smeraldina',
        frontend_ip_name => 'Momolo');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network lb create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_lb_create] with a fixed IP' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });
    foreach my $test_ip (qw(1.2.3.4 10.12.208.50)) {
        az_network_lb_create(
            resource_group => 'Arlecchino',
            name => 'Truffaldino',
            vnet => 'Pantalone',
            snet => 'Colombina',
            backend => 'Smeraldina',
            frontend_ip_name => 'Momolo',
            fip => $test_ip);
        note("\n  -->  " . join("\n  -->  ", @calls));
        ok((any { /az network lb create/ } @calls), 'Correct composition of the main command for the IP:' . $test_ip);
        @calls = ();
    }
};

subtest '[az_network_lb_create] with an invalid fixed IP' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    dies_ok { az_network_lb_create(
            resource_group => 'Arlecchino',
            name => 'Truffaldino',
            vnet => 'Pantalone',
            snet => 'Colombina',
            backend => 'Smeraldina',
            frontend_ip_name => 'Momolo',
            fip => '1.2.3.') } "Die for invalid IP as fip argument '1.2.3.'";
    ok scalar @calls == 0, "No call to assert_script_run if IP is invalid";
};

subtest '[az_vm_as_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_vm_as_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        region => 'Pulcinella');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm availability-set create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_as_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return; });

    az_vm_as_list(resource_group => 'Arlecchino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm availability-set list/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_as_show]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_vm_as_show(resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm availability-set show/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_vm_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        image => 'Mirandolina');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_create] with public IP' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_vm_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        image => 'Mirandolina',
        public_ip => 'Fulgenzio');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /--public-ip-address Fulgenzio/ } @calls), 'custom Public IP address');
    ok((none { /--public-ip-address ""/ } @calls), 'not force empty Public IP address');
};

subtest '[az_vm_create] with no public IP' => sub {
    # Here function call is same of the previous test '[az_vm_create]'
    # What is different is that this test has a dedicated
    # expectation check about --public-ip-address
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_vm_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        image => 'Mirandolina');
    note("\n  -->  " . join("\n  -->  ", @calls));

    ok((any { /--public-ip-address ""/ } @calls), 'empty Public IP address');
};

subtest '[az_vm_create] with empty public IP' => sub {
    # The user can in theory provide a public_ip
    # with an empty string. It doesn't make much sense
    # as the user can obtain the same result without using
    # the public_ip argument at all (like covered by the previous test).
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_vm_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        image => 'Mirandolina',
        public_ip => '""');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /--public-ip-address ""/ } @calls), 'empty Public IP address');
};

subtest '[az_vm_create] SDAF mix' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $tags = 'Balanzone=CapitanSpaventa';
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_vm_create(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        attach_os_disk => 'Mirandolina',
        size => 'Stenterello',
        os_type => 'Tartaglia',
        tags => $tags);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm create/ } @calls), 'Correct composition of the main command');
    ok((any { /.*--tags Balanzone=CapitanSpaventa/ } @calls), 'Correct composition of tags');
};

subtest '[az_vm_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'error.log' if grep /az.err/, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["Mirandolina","Truffaldino"]' if grep /out.json/, $_[0]; });

    my $res = az_vm_list(resource_group => 'Arlecchino', query => 'ZAMZAM');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /vm list/ } @calls), 'Correct composition of the main command');
    ok((any { /-g Arlecchino/ } @calls), 'Correct composition of the -g argument');
    ok((any { /Mirandolina/ } @$res), 'Correct result decoding');
};

subtest '[az_vm_wait_running] running at first try' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $reply = <<'END_REPLY';
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM running",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'error.log' if $_[0] =~ /mktemp.*_az\.err/;
            return 'out.json' if $_[0] =~ /mktemp.*_az\.json/;
            return $reply if $_[0] eq 'cat out.json';
            return '' if $_[0] eq 'cat error.log';
    });

    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $wt = az_vm_wait_running(resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((scalar @calls == 1), 'Calls az cli only once if return is running');
    ok($wt eq 0), "WT:$wt is 0 as expected, as getting the Running state at first attempt.";
};

subtest '[az_vm_wait_running] running at second try' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my @outputs;
    push @outputs, <<'END_REPLY'
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM running",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY
      ;
    push @outputs, <<'END_REPLY'
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM starting",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY
      ;
    push @outputs, <<'END_REPLY'
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  }
]
END_REPLY
      ;

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub {
            push @calls, $_[0];
            return 0;
    });
    $azcli->redefine(script_output => sub {
            my ($cmd) = @_;
            return 'error.log' if $cmd =~ /mktemp.*_az\.err/;
            return 'out.json' if $cmd =~ /mktemp.*_az\.json/;
            return pop @outputs if $cmd eq 'cat out.json';
            return '' if $cmd eq 'cat error.log';
            die "Unexpected script_output command: $cmd";
    });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $wt = az_vm_wait_running(resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    note("--> WT:$wt");
    ok((scalar @calls == 3), 'Calls az cli 3 times until the return value does not contain "VM running"');
    ok($wt > 0), "WT:$wt is greate than 0 as expected.";
};

subtest '[az_vm_wait_running] never running default timeout' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $json = <<'END_REPLY';
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM starting",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub {
            push @calls, $_[0];
            return 0;
    });
    $azcli->redefine(script_output => sub {
            my ($cmd) = @_;
            return 'error.log' if $cmd =~ /mktemp.*_az\.err/;
            return 'out.json' if $cmd =~ /mktemp.*_az\.json/;
            return $json if $cmd eq 'cat out.json';
            return '' if $cmd eq 'cat error.log';
            die "Unexpected script_output command: $cmd";
    });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $start_time = time();
    dies_ok {
        az_vm_wait_running(resource_group => 'Arlecchino',
            name => 'Truffaldino');
    } 'Die for timeout after ' . (time() - $start_time);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(((scalar @calls > 8) and (scalar @calls < 12)),
        'Timeout default is 300, sleep is 30. Expected near 10 retry, get ' . (scalar @calls));
};

subtest '[az_vm_wait_running] never running long timeout' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $json = <<'END_REPLY';
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM starting",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub {
            push @calls, $_[0];
            return 0;
    });
    $azcli->redefine(script_output => sub {
            my ($cmd) = @_;
            return 'error.log' if $cmd =~ /mktemp.*_az\.err/;
            return 'out.json' if $cmd =~ /mktemp.*_az\.json/;
            return $json if $cmd eq 'cat out.json';
            return '' if $cmd eq 'cat error.log';
            die "Unexpected script_output command: $cmd";
    });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $start_time = time();
    dies_ok {
        az_vm_wait_running(resource_group => 'Arlecchino',
            name => 'Truffaldino',
            timeout => 600);
    } 'Die for timeout after ' . (time() - $start_time);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(((scalar @calls > 19) and (scalar @calls < 22)),
        'Timeout is 600, sleep is 30. Expected near 20 retry, get ' . (scalar @calls));
};

subtest '[az_vm_wait_running] never running short' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $json = <<'END_REPLY';
[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM starting",
    "level": "Info",
    "message": null,
    "time": null
  }
]
END_REPLY

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub {
            push @calls, $_[0];
            return 0;
    });
    $azcli->redefine(script_output => sub {
            my ($cmd) = @_;
            return 'error.log' if $cmd =~ /mktemp.*_az\.err/;
            return 'out.json' if $cmd =~ /mktemp.*_az\.json/;
            return $json if $cmd eq 'cat out.json';
            return '' if $cmd eq 'cat error.log';
            die "Unexpected script_output command: $cmd";
    });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $start_time = time();
    dies_ok {
        az_vm_wait_running(resource_group => 'Arlecchino',
            name => 'Truffaldino',
            timeout => 10);
    } 'Die for timeout after ' . (time() - $start_time);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(((scalar @calls > 1) and (scalar @calls < 4)),
        'Timeout is 10, sleep is 5. Expected near 2 retry, get ' . (scalar @calls));
};

subtest '[az_vm_wait_running] missing args' => sub {
    dies_ok { az_vm_wait_running(resource_group => 'Arlecchino') } 'Die for missing argument resource_group';
    dies_ok { az_vm_wait_running(name => 'Truffaldino') } 'Die for missing argument name';
};

subtest '[az_vm_openport]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_vm_openport(
        resource_group => 'Arlecchino',
        name => 'Truffaldino',
        port => 80);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm open-port/ } @calls), 'Correct composition of the main command');
    ok((any { /--port 80/ } @calls), 'Correct port argument');
};

subtest '[az_vm_wait_cloudinit]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_vm_wait_cloudinit(
        resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm run-command create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_identity_assign]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return '00000000-0000-0000-0000-000000000000'; });

    my $id = az_vm_identity_assign(
        resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm identity assign/ } @calls), 'Correct composition of the main command');
    ok(($id eq '00000000-0000-0000-0000-000000000000'), 'Correct returned id');
};

subtest '[az_nic_get_id]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return 'Eugenia'; });

    my $res = az_nic_get_id(
        resource_group => 'Arlecchino',
        name => 'Truffaldino');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az vm show/ } @calls), 'Correct composition of the main command');
    ok(($res eq 'Eugenia'), 'Correct return');
};

subtest '[az_nic_name_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return 'Eugenia'; });

    my $res = az_nic_name_get(
        nic_id => 'Fabrizio');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nic show/ } @calls), 'Correct composition of the main command');
    ok((any { /--query.*name/ } @calls), 'Correct filter');
    ok(($res eq 'Eugenia'), 'Correct return');
};

subtest '[az_nic_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '"Mirandolina"' if grep /out.json/, $_[0]; });

    az_nic_create(
        resource_group => 'Arlecchino',
        name => 'Fabrizio',
        vnet => 'Pulcinella',
        subnet => 'Colombina',
        nsg => 'Pantalone',
        pubip_name => 'Ottone');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nic create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_ipconfig_name_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return 'Eugenia'; });

    my $res = az_ipconfig_name_get(
        nic_id => 'Fabrizio');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nic show/ } @calls), 'Correct composition of the main command');
    ok((any { /--query.*ipConfigurations.*name/ } @calls), 'Correct filter');
    ok(($res eq 'Eugenia'), 'Correct return');
};

subtest '[az_ipconfig_update]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    foreach my $test_ip (qw(192.168.0.42 10.12.208.41)) {
        az_ipconfig_update(
            resource_group => 'Arlecchino',
            ipconfig_name => 'Truffaldino',
            nic_name => 'Mirandolina',
            ip => $test_ip);

        note("\n  -->  " . join("\n  -->  ", @calls));
        ok((any { /az network nic ip-config update/ } @calls), 'Correct composition of the main command');
        @calls = ();
    }
};

subtest '[az_ipconfig_delete]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_ipconfig_delete(
        resource_group => 'Arlecchino',
        ipconfig_name => 'Truffaldino',
        nic_name => 'Mirandolina');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nic ip-config delete/ } @calls), 'Correct composition of the main command');
};

subtest '[az_ipconfig_pool_add]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_ipconfig_pool_add(
        resource_group => 'Arlecchino',
        lb_name => 'Pantalone',
        address_pool => 'Clarice',
        ipconfig_name => 'Truffaldino',
        nic_name => 'DottoreLombardi');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network nic ip-config address-pool add/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_lb_probe_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_lb_probe_create(
        resource_group => 'Arlecchino',
        lb_name => 'Pantalone',
        name => 'Clarice',
        port => '4242',
        protocol => 'Udp',
    );

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network lb probe create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_lb_rule_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_network_lb_rule_create(
        resource_group => 'Arlecchino',
        lb_name => 'Pantalone',
        hp_name => 'Truffaldino',
        frontend_ip => 'openqa-fe',
        backend => 'openqa-be',
        name => 'Clarice',
        port => '4242'
    );

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network lb rule create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_vm_diagnostic_log_enable]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'http://storage/Truffaldino'; });
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; });

    az_vm_diagnostic_log_enable(
        resource_group => 'Arlecchino',
        storage_account => 'Pantalone',
        vm_name => 'Pulcinella');

    note("\n  -->  " . join("\n  -->  ", @calls));

    ok((any { /az storage account show/ } @calls), 'Correct composition of the account show command');
    ok((any { /az vm boot-diagnostics enable/ } @calls), 'Correct composition of the enable command');
    ok((any { /enable.*--storage.*Truffaldino/ } @calls), 'Correct argument from one to the other command');
};

subtest '[az_vm_diagnostic_log_get]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az_vm_list => sub {
            # simulate 2 VM
            return [{id => '0001', name => 'Truffaldino'}, {id => '0002', name => 'Mirandolina'}];
    });
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my @ret = az_vm_diagnostic_log_get(resource_group => 'Arlecchino');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  R-->  " . join("\n  R-->  ", @ret));
    ok((any { /az vm boot-diagnostics get-boot-log/ } @calls), 'Correct composition of the main command');
    ok((any { /--ids 0001.*Truffaldino\.txt/ } @calls), 'Correct composition of the --id for the first VM');
    ok((any { /--ids 0002.*Mirandolina\.txt/ } @calls), 'Correct composition of the --id for the second VM');
    ok((none { /.*tee.*/ } @calls), 'Correctly not use tee to redirect output to file');

    ok scalar @ret == 2, "Two logs one for each VM";
    ok((any { /\/tmp\/boot-diagnostics_.*/ } @ret), 'Correct log filenames');
};

subtest '[az_vm_diagnostic_log_get] verbose' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az_vm_list => sub {
            # simulate 2 VM
            return [{id => '0001', name => 'Truffaldino'}, {id => '0002', name => 'Mirandolina'}];
    });
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my @ret = az_vm_diagnostic_log_get(resource_group => 'Arlecchino', verbose => 1);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  R-->  " . join("\n  R-->  ", @ret));
    ok((any { /.*tee.*/ } @calls), 'Correctly use tee to redirect output to file');
};

subtest '[az_vm_diagnostic_log_get] no VMs' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az_vm_list => sub { return []; });
    $azcli->redefine(script_run => sub { push @calls, $_[0]; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my @ret = az_vm_diagnostic_log_get(resource_group => 'Arlecchino');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  R-->  " . join("\n  R-->  ", @ret));
    ok((none { /az vm boot-diagnostics get-boot-log/ } @calls), 'Correct composition of the main command');
    ok scalar @ret == 0, "No logs";
};

subtest '[az_vm_diagnostic_log_get] one fail' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az_vm_list => sub {
            # simulate 2 VM
            return [{id => '0001', name => 'Truffaldino'}, {id => '0002', name => 'Mirandolina'}];
    });
    $azcli->redefine(script_run => sub {
            my ($cmd) = @_;
            push @calls, $cmd;
            return ($cmd =~ /Mirandolina/) ? 1 : 0; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my @ret = az_vm_diagnostic_log_get(resource_group => 'Arlecchino');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  R-->  " . join("\n  R-->  ", @ret));
    ok((any { /az vm boot-diagnostics get-boot-log/ } @calls), 'Correct composition of the main command');
    ok((any { /--ids 0001.*Truffaldino\.txt/ } @calls), 'Correct composition of the --id for the first VM');
    ok((any { /--ids 0002.*Mirandolina\.txt/ } @calls), 'Correct composition of the --id for the second VM');

    ok scalar @ret == 1, "One log for the non failing VM";
    ok((any { /\/tmp\/boot-diagnostics_.*/ } @ret), 'Correct log filenames');
};

subtest '[az_storage_account_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });

    az_storage_account_create(
        resource_group => 'Arlecchino',
        region => 'Pulcinella',
        name => 'Cassandro');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az storage account create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_peering_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;

    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '"\/some\/long\/id\/string"' if grep /out.json/, $_[0]; });

    az_network_peering_create(
        name => 'Pantalone',
        source_rg => 'ArlecchinoQui',
        source_vnet => 'TruffaldinoQui',
        target_rg => 'ArlecchinoLi',
        target_vnet => 'TruffaldinoLi');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network vnet show.*--query \"id\"/ } @calls), 'Correct composition of the main command');
    ok((any { /az network vnet peering create/ } @calls), 'Correct composition of the main command');
    ok((any { /--remote-vnet.*\/some\/long\/id\/string/ } @calls), 'Correct target ID');
};

subtest '[az_network_peering_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return '{"name": "Arlecchino"}' if grep /out.json/, $_[0]; });

    my $res = az_network_peering_list(
        resource_group => 'ArlecchinoQui',
        vnet => 'TruffaldinoQui');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network vnet peering list/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_peering_delete]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { push @calls, $_[0]; return; });
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    my $res = az_network_peering_delete(
        name => 'Pantalone',
        resource_group => 'ArlecchinoQui',
        vnet => 'TruffaldinoQui');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /az network vnet peering delete/ } @calls), 'Correct composition of the main command');
};

subtest '[az_disk_create] Create disk by cloning with source' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_disk_create(
        resource_group => 'Pa_a_Pi',
        name => 'Od_Kuka_do_Kuka',
        source => 'Harvepino');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az disk create/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pa_a_Pi/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--name Od_Kuka_do_Kuka/, @calls), 'Check for argument "--name"');
    ok(grep(/--source Harvepino/, @calls), 'Check for argument "--source"');
};

subtest '[az_disk_create] Create empty disk defining size' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return 'err.log' if grep /az.err/, $_[0]; });

    az_disk_create(
        resource_group => 'Pa_a_Pi',
        name => 'Od_Kuka_do_Kuka',
        size_gb => '42');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--size-gb 42/, @calls), 'Check for argument "--size-gb"');
};

subtest '[az_disk_create] Check exceptions' => sub {
    dies_ok { az_disk_create(resource_group => 'Pa_a_Pi', size_gb => '42') } "Croak with missing mandatory argument 'resource_group'";
    dies_ok { az_disk_create(name => 'Od_Kuka_do_Kuka', size_gb => '42') } "Croak with missing mandatory argument 'name'";
    dies_ok { az_disk_create(resource_group => 'Pa_a_Pi', name => 'Od_Kuka_do_Kuka') } "Croak with missing mandatory argument 'size_gb'";
    dies_ok { az_disk_create(resource_group => 'Pa_a_Pi', name => 'Od_Kuka_do_Kuka') } "Croak with missing mandatory argument 'source'";
    dies_ok { az_disk_create(resource_group => 'Pa_a_Pi', name => 'Od_Kuka_do_Kuka', size_gb => '42', source => 'Slovenska_televizia') } "Croak with both 'size_gb' and 'source' defined at the same time";
};

subtest '[az_resource_delete] by name' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_run => sub { return; });
    $azcli->redefine(assert_script_run => sub { return 1; });
    $azcli->redefine(write_sut_file => sub { @calls = $_[1]; return; });

    az_resource_delete(resource_group => 'Pa_a_Pi', name => 'Od_Kuka_do_Kuka');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az resource delete/ } @calls), 'Correct composition of the main command');
    ok((any { /--resource-group Pa_a_Pi/ } @calls), 'Check for argument "--resource-group"');
    ok((any { /--name Od_Kuka_do_Kuka/ } @calls), 'Check for argument "--name"');
};

subtest '[az_resource_delete] by id' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_run => sub { return; });
    $azcli->redefine(assert_script_run => sub { return 1; });
    $azcli->redefine(write_sut_file => sub { @calls = $_[1]; return; });

    az_resource_delete(resource_group => 'Pa_a_Pi', ids => 'odKukadoKuka');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--ids odKukadoKuka/, @calls), 'Check for argument "--ids"');
};

subtest '[az_resource_delete]' => sub {
    dies_ok { az_resource_delete(ids => 'od Kuka do Kuka') } "Dies with missing argument 'resource_group'";
    dies_ok { az_resource_delete(resource_group => 'Pa_a_Pi') } "Dies with missing argument 'name'";
    dies_ok { az_resource_delete(resource_group => 'Pa_a_Pi') } "Dies with missing argument 'ids'";
    dies_ok { az_resource_delete(resource_group => 'Pa_a_Pi', ids => 'od Kuka do Kuka', name => 'Od_Kuka_do_Kuka') }
    "Dies with both 'ids' and 'name' being defined";
};

subtest '[az_network_nat_gateway_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { @calls = $_[0]; return; });

    az_network_nat_gateway_create(
        resource_group => 'Arlecchino',
        region => 'Pulcinella',
        name => 'CavaliereDiRipafratta',
        public_ip => 'Fulgenzio');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network nat gateway create/ } @calls), 'Correct composition of the main command');
};

subtest '[az_network_vnet_subnet_update]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { @calls = $_[0]; return; });

    az_network_vnet_subnet_update(
        resource_group => 'Arlecchino',
        vnet => 'Pantalone',
        snet => 'Colombina',
        nat_gateway => 'Momolo');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network vnet subnet update/ } @calls), 'Correct composition of the main command');
};

subtest '[az_validate_uuid_pattern] valid UUID' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->redefine(diag => sub { return; });
    my @uuid_list = ('c0ffeeee-c0ff-eeee-1234-123456abcdef',
        'C0fFeeee-c0ff-EEEE-1234-123456ABcdEF');

    foreach my $good_uuid (@uuid_list) {
        is az_validate_uuid_pattern(uuid => $good_uuid), $good_uuid, "Return UUID if valid: $good_uuid ";
    }
};

subtest '[az_validate_uuid_pattern] invalid UUID' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->redefine(diag => sub { return; });
    my @uuid_list = ('OhCaptainMyCaptain',    # complete nonsense
        'c0ffeee-c0ff-eeee-1234-123456abcdef',    # First 7 characters instead of 8
        'c0ffeeee-c0ff-eeee-xxxx-123456abcde',    # Using non hexadecimal values 'x'
        'c0ffeeee_c0ff-eeee-1234-123456abcdef',    # Underscore instead of dash
        <<'END_MSG'
There is already a lease present.
RequestId:'c0ffeeee-c0ff-eeee-1234-123456abcdef
Time:2025-07-21T00:00:eciapili70Z
ErrorCode:LeaseAlreadyPresent
END_MSG
    );    # A message with a UUID inside, but not a valid UUID
    foreach my $bad_uuid (@uuid_list) {
        is az_validate_uuid_pattern(uuid => $bad_uuid), undef, "Return 'undef' with invalid UUID: $bad_uuid";
    }
};

subtest '[az_resource_list] Check return values' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '["Carlo","Goldoni"]' if grep /out.json/, $_[0];
    });
    $azcli->redefine(script_run => sub { return 0 });

    my $output = az_resource_list();

    note("\n --> " . join("\n --> ", join(' ', @$output)));
    is join(' ', @$output), 'Carlo Goldoni', 'Check json based output';
};

subtest '[az_storage_blob_upload]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { @calls = $_[0]; return; });

    az_storage_blob_upload(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
        file => 'Colombina',
        name => 'Smeraldina'
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az storage blob upload/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--container-name Arlecchino/, @calls), 'Check for argument "--container-name"');
    ok(grep(/--account-name Pantalone/, @calls), 'Check for argument "--account-name"');
    ok(grep(/--name Smeraldina/, @calls), 'Check for argument "--name"');
    ok(grep(/--file Colombina/, @calls), 'Check for argument "--file"');
};

subtest '[az_storage_blob_lease_acquire] valid UUID' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    my $uuid = '521fa121-4e04-448e-a8ec-d17e6b9c5e78';
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return qq/"$uuid"/ if grep /out.json/, $_[0]; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = az_storage_blob_lease_acquire(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
        blob_name => 'Colombina',
        lease_duration => 30
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az storage blob lease acquire/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--container-name Arlecchino/, @calls), 'Check for argument "--container-name"');
    ok(grep(/--account-name Pantalone/, @calls), 'Check for argument "--account-name"');
    ok(grep(/--blob-name Colombina/, @calls), 'Check for argument "--blob-name"');
    ok(grep(/--lease-duration 30/, @calls), 'Check for argument "--lease-duration"');
    ok($ret eq $uuid), "The return value '$ret' is the UUID:'$uuid'";
};

subtest '[az_storage_blob_lease_acquire] invalid UUID' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '"Pantalone"' if grep /out.json/, $_[0]; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = az_storage_blob_lease_acquire(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
        blob_name => 'Colombina',
        lease_duration => 30
    );

    note("\n --> " . join("\n --> ", @calls));
    my $ret_val = $ret // 'undef';
    is $ret, undef, "The return value '$ret_val' is undef as expected";
};

subtest '[az_storage_blob_lease_acquire] valid UUID with error ErrorCode' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '"521fa121-4e04-448e-a8ec-d17e6b9c5e78 ErrorCode"' if grep /out.json/, $_[0]; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = az_storage_blob_lease_acquire(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
        blob_name => 'Colombina',
        lease_duration => 30
    );

    note("\n --> " . join("\n --> ", @calls));
    my $ret_val = $ret // 'undef';
    is $ret, undef, "The return value '$ret_val' is undef as expected";
};

subtest '[az_storage_blob_delete]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '["Arlecchino","Pantalone","blobfilename"]' if grep /out.json/, $_[0]; });

    my $return_value = az_storage_blob_delete(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
        name => 'Frittellino',
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /storage blob delete/ } @calls), 'Correct composition of the main command');
    ok(grep(/--container-name Arlecchino/, @calls), 'Check for argument "--container-name"');
    ok(grep(/--account-name Pantalone/, @calls), 'Check for argument "--account-name"');
    ok(grep(/--name Frittellino/, @calls), 'Check for argument "--name"');
};

subtest '[az_storage_blob_delete] failok' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { return 1; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '["Arlecchino","Pantalone","blobfilename"]' if grep /out.json/, $_[0]; });

    dies_ok { az_storage_blob_delete(
            container_name => 'Arlecchino',
            storage_account_name => 'Pantalone',
            name => 'Frittellino',
    ) } 'Die on failure without failok';
    my $rc;
    lives_ok { $rc = az_storage_blob_delete(
            container_name => 'Arlecchino',
            storage_account_name => 'Pantalone',
            name => 'Frittellino',
            failok => 1,
    ) } 'Do not die with failok';
    is $rc, 1, 'Return rc with failok';
};

subtest '[az_storage_blob_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '["Arlecchino","Pantalone"]' if grep /out.json/, $_[0]; });

    my $return_value = az_storage_blob_list(
        container_name => 'Arlecchino',
        storage_account_name => 'Pantalone',
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /storage blob list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--container-name Arlecchino/, @calls), 'Check for argument "--container-name"');
    ok(grep(/--account-name Pantalone/, @calls), 'Check for argument "--account-name"');
    is(join(' ', @{$return_value}), 'Arlecchino Pantalone', 'Return correct value');
};

subtest '[az_storage_blob_update]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '"wololo"' if grep /out.json/, $_[0]; });

    az_storage_blob_update(
        container_name => 'Arlecchino',
        account_name => 'Pantalone',
        name => 'Colombina'
    );
    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az storage blob update/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--container-name Arlecchino/, @calls), 'Check for argument "--container-name"');
    ok(grep(/--account-name Pantalone/, @calls), 'Check for argument "--account-name"');
    ok(grep(/--output json/, @calls), 'Return output in "json" format');
    ok(grep(/--name Colombina/, @calls), 'Return output in "json" format');

    az_storage_blob_update(
        container_name => 'Arlecchino',
        account_name => 'Pantalone',
        name => 'Colombina',
        lease_id => '12345'
    );
    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--lease-id 12345/, @calls), 'Check for argument "--lease-id"');

    az_storage_blob_update(
        container_name => 'Arlecchino',
        account_name => 'Pantalone',
        name => 'Colombina',
        if_unmodified_since => '1999-12-31T00:00Z'
    );
    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--if-unmodified-since 1999-12-31T00:00Z/, @calls), 'Check for argument "--lease-id"');
};

subtest '[az_keyvault_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["Arlecchino", "Pantalone"]' if grep /out.json/, $_[0]; });

    my $return_value = az_keyvault_list(
        resource_group => 'Arlecchino',
        query => '[].Pantalone',
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az keyvault list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--resource-group Arlecchino/, @calls), 'Check for argument "--resource_group"');
    ok(grep(/--query \"\[\].Pantalone\"/, @calls), 'Check for argument "--query"');
    ok(grep(/--output json/, @calls), 'Return output in "json" format');
    is(join(' ', @$return_value), 'Arlecchino Pantalone', 'Return correct value');
};

subtest '[az_keyvault_list] Test exception' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(croak => sub { @calls = $_[0]; die; });

    dies_ok { az_keyvault_list() } 'Fail with missing "resource_group" argument';
    ok(grep(/resource_group/, @calls), 'Check if test fails for correct reason - Missing resource group argument');
};

subtest '[az_keyvault_secret_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["Arlecchino", "Pantalone"]' if grep /out.json/, $_[0]; });

    my $return_value = az_keyvault_secret_list(
        vault_name => 'Arlecchino',
        query => '[].Pantalone',
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az keyvault secret list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--vault-name Arlecchino/, @calls), 'Check for argument "--vault-name"');
    ok(grep(/--query \"\[\].Pantalone\"/, @calls), 'Check for argument "--query"');
    ok(grep(/--output json/, @calls), 'Return output in "json" format');
    is(join(' ', @$return_value), 'Arlecchino Pantalone', 'Return correct value');
};

subtest '[az_keyvault_secret_list] Test exception' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(croak => sub { @calls = $_[0]; die; });

    dies_ok { az_keyvault_secret_list() } 'Fail with missing "resource_group" argument';
    ok(grep(/vault_name/, @calls), 'Check if test fails for correct reason - Missing vault name argument');
};

subtest '[az_keyvault_secret_show] Test exception' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->redefine(croak => sub { note("\n --> " . join("\n --> ", $_[0])); die; });
    dies_ok { az_keyvault_secret_show(id => '123', vault_name => 'Arlecchino', name => 'Colombina') }
    'Fail with mutually exclusive arguments defined';
    dies_ok { az_keyvault_secret_show(vault_name => 'Pantalone') } 'Fail with missing "name" argument';
    dies_ok { az_keyvault_secret_show(name => 'Colombina') } 'Fail with missing "vault_name" argument';
    dies_ok { az_keyvault_secret_show() } 'Fail with missing "id" argument';
};

subtest '[az_keyvault_secret_show] Calling with "id" argument' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { @calls = $_[0]; return 'SUper$ecretStuffAnD_even_m0re_secret$tuFF'; });

    az_keyvault_secret_show(id => 'Arlecchino');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az keyvault secret show/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--id Arlecchino/, @calls), 'Check for argument "--id"');
    ok(grep(/--query value/, @calls), 'Check for argument "--query"');
    ok(grep(/--output tsv/, @calls), 'Return output in "tsv" format');
};

subtest '[az_keyvault_secret_show] Calling with "name" and "vault_name" arguments' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { @calls = $_[0]; return '"SUper$ecretStuffAnD_even_m0re_secret$tuFF"'; });

    my $result = az_keyvault_secret_show(name => 'Arlecchino', vault_name => 'Pantalone', output => 'json');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az keyvault secret show/ } @calls), 'Correct composition of the main command');
    ok(grep(/--only-show-errors/, @calls), 'Check for argument "--only-show-errors"');
    ok(grep(/--name Arlecchino/, @calls), 'Check for argument "--name"');
    ok(grep(/--vault-name Pantalone/, @calls), 'Check for argument "--vault-name"');
    ok(grep(/--query value/, @calls), 'Check for argument "--query"');
    ok(grep(/--output json/, @calls), 'Return output in "json" format');
    is $result, 'SUper$ecretStuffAnD_even_m0re_secret$tuFF', 'Decode JSON output';
};

subtest '[az_nic_list] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { @calls = $_[0]; return '[]'; });

    az_nic_list(resource_group => 'Pantalone');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network nic list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--query "\[].name"/, @calls), 'Check for default query');
};

subtest '[az_nic_list] Optional args' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { @calls = $_[0]; return '[]'; });

    az_nic_list(resource_group => 'Pantalone', query => '[].Scapino');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--query "\[].Scapino"/, @calls), 'Check for optional argument "--query"');
};

subtest '[az_network_vnet_show] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub { return '[]' if grep /out.json/, $_[0]; });

    az_network_vnet_show(resource_group => 'Pantalone', name => 'Sandrone');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network vnet show/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--name Sandrone/, @calls), 'Check for argument "--name"');
};

subtest '[az_network_vnet_show] Optional arg' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub { return '[]' if grep /out.json/, $_[0]; });

    az_network_vnet_show(resource_group => 'Pantalone', name => 'Sandrone', query => 'MeoPatacca');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--query "MeoPatacca"/, @calls), 'Check for argument "--query"');
};

subtest '[az_network_dns_zone_create] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return '[]' if grep /out.json/, $_[0]; });

    az_network_dns_zone_create(resource_group => 'Pantalone', name => 'Rosaura');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network private-dns zone create/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--name Rosaura/, @calls), 'Check for argument "--name"');
};

subtest '[az_network_dns_zone_delete] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return '[]' if grep /out.json/, $_[0]; });

    az_network_dns_zone_delete(resource_group => 'Pantalone', zone_name => 'Rosaura');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network private-dns zone delete/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--name Rosaura/, @calls), 'Check for argument "--name"');
    ok(grep(/--yes/, @calls), 'Autoapprove option "--yes"');
};

subtest '[az_network_dns_add_record] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return '[]' if grep /out.json/, $_[0]; });

    az_network_dns_add_record(
        resource_group => 'Pantalone',
        zone_name => 'Tartaglia',
        record_name => 'Meneghino',
        ip_addr => '192.168.1.5'
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az.*network private-dns record-set a add-record/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--zone-name Tartaglia/, @calls), 'Check for argument "--zone-name"');
    ok(grep(/--record-set-name Meneghino/, @calls), 'Check for argument "--record-set-name"');
    ok(grep(/--ipv4-address 192.168.1.5/, @calls), 'Check for argument "--ipv4-address"');
};

subtest '[az_network_dns_link_create] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return '[]' if grep /out.json/, $_[0]; });

    az_network_dns_link_create(
        resource_group => 'Pantalone',
        zone_name => 'Tartaglia',
        vnet => 'vnet_rg',
        name => 'link_to_rg_vnet'
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az.*network private-dns link vnet create/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--zone-name Tartaglia/, @calls), 'Check for argument "--zone-name"');
    ok(grep(/--virtual-network vnet_rg/, @calls), 'Check for argument "--virtual-network"');
    ok(grep(/--name link_to_rg_vnet/, @calls), 'Check for argument "--name"');
    ok(grep(/--registration-enabled false/, @calls), 'Check for argument "--auto-registration"');
};

subtest '[az_network_dns_zone_list] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["zone1", "zone2"]' if grep /out.json/, $_[0]; });

    az_network_dns_zone_list(resource_group => 'Pantalone');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az network private-dns zone list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--query "\[].name"/, @calls), 'Check for default argument "--query" value');
};

subtest '[az_network_dns_zone_list] check custom query' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["zone1", "zone2"]' if grep /out.json/, $_[0]; });

    az_network_dns_zone_list(resource_group => 'Pantalone', query => '[].id');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--query "\[].id"/, @calls), 'Check for custom argument "--query" value');
};

subtest '[az_network_dns_link_list] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["zone1", "zone2"]' if grep /out.json/, $_[0]; });

    az_network_dns_link_list(resource_group => 'Pantalone', zone_name => 'opensuse.org');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az.*network private-dns link vnet list/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--zone-name opensuse.org/, @calls), 'Check for argument "--zone-name"');
    ok(grep(/--query "\[].name"/, @calls), 'Check for custom argument "--query" value');
};

subtest '[az_network_dns_link_list] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '["zone1", "zone2"]' if grep /out.json/, $_[0]; });

    az_network_dns_link_list(resource_group => 'Pantalone', zone_name => 'opensuse.org', query => '[].id');

    note("\n --> " . join("\n --> ", @calls));
    ok(grep(/--query "\[].id"/, @calls), 'Check for custom argument "--query" value');
};

subtest '[az_network_dns_link_delete] Compose command' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            push @calls, $_[0];
            return 'out.json' if grep /az.json/, $_[0];
            return '[]' if grep /out.json/, $_[0]; });

    az_network_dns_link_delete(
        resource_group => 'Pantalone',
        zone_name => 'opensuse.org',
        link_name => 'link_to_rg_vnet'
    );

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az.*network private-dns link vnet delete/ } @calls), 'Correct composition of the main command');
    ok(grep(/--resource-group Pantalone/, @calls), 'Check for argument "--resource-group"');
    ok(grep(/--zone-name opensuse.org/, @calls), 'Check for argument "--zone-name"');
    ok(grep(/--name link_to_rg_vnet/, @calls), 'Check for argument "--name"');
    ok(grep(/--yes/, @calls), 'Check for autoapprove argument "--yes"');
};

# stderr that Azure returns when it still lists a just deleted DNS link as nested resource of the zone
my $az_dns_nested_stderr = "ERROR: (CannotDeleteResource) Cannot delete resource while nested resources exist. Some existing nested resource IDs include: "
  . "'Microsoft.Network/privateDnsZones/calzini/virtualNetworkLinks/Colombina'.\n";

subtest '[az_network_dns_zone_delete] Always failok and return the az() result' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my %az_args;
    my $az_res = {rc => 1, output => {}, error => $az_dns_nested_stderr};
    $azcli->redefine(az => sub { %az_args = @_; return $az_res; });

    my $res;
    lives_ok { $res = az_network_dns_zone_delete(resource_group => 'Pantalone', zone_name => 'calzini') } 'No die on az cli error';
    ok($az_args{failok}, 'failok is always passed to az()');
    is_deeply($res, $az_res, 'Whole az() result returned');
};

subtest '[az_network_dns_zones_cleanup] retry zone deletion refused because of nested resources' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az_network_dns_zone_list => sub { return ['calzini', 'camicia']; });
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(az_network_dns_zone_delete => sub {
            my %args = @_;
            push @calls, $args{zone_name};
            # Azure refuses the first two deletions of 'camicia' and accepts all the others
            return {rc => 1, output => {}, error => $az_dns_nested_stderr}
              if $args{zone_name} eq 'camicia' && grep(/camicia/, @calls) < 3;
            return {rc => 0, output => {}, error => ''}; });

    my $start_time = time();
    az_network_dns_zones_cleanup(resource_group => 'Pantalone');

    note("\n --> " . join("\n --> ", @calls));
    is_deeply(\@calls, ['calzini', 'camicia', 'camicia', 'camicia'], 'Each zone is deleted until it succeeds, no retry for the accepted one');
    is(time() - $start_time, 20, 'Wait retry_delay (10s) between the attempts');
};

subtest '[az_network_dns_zones_cleanup] give up and keep the original error' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my $attempts = 0;
    my $res = {rc => 1, output => {}, error => $az_dns_nested_stderr};
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(az_network_dns_zone_list => sub { return ['Pulcinella']; });
    $azcli->redefine(az_network_dns_zone_delete => sub { $attempts++; return $res; });

    my $start_time = time();
    throws_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone') } qr/CannotDeleteResource/, 'Die when Azure never accepts the deletion';
    like($@, qr/^\QError messages present during az cli execution:\E\n\Q$az_dns_nested_stderr\E/, 'The error is the same az() would die with');
    is($attempts, 13, 'Default timeout 120s and retry_delay 10s: 1 attempt + 12 retries');
    is(time() - $start_time, 120, 'Overall wait is limited to the default timeout of 120s');

    $attempts = 0;
    $start_time = time();
    throws_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone', timeout => 0) } qr/CannotDeleteResource/, 'Die at first failure with timeout 0';
    is($attempts, 1, 'Timeout 0 disables retry');
    is(time() - $start_time, 0, 'No wait with timeout 0');

    $attempts = 0;
    $res = {rc => 1, output => {}, error => "ERROR: (ResourceNotFound) The Resource 'calzini' was not found.\n"};
    throws_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone') } qr/ResourceNotFound/, 'Die for any other error';
    is($attempts, 1, 'Other errors are not retried');

    $attempts = 0;
    $res = {rc => 2, output => {}, error => ''};
    throws_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone') } qr/^AZ CLI returned non zero value:2/, 'Die for non zero rc without stderr';
    is($attempts, 1, 'Non zero rc without stderr is not retried');
    dies_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone', retry_delay => 0) } 'retry_delay 0 is refused';
    dies_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone', timeout => -10) } 'Negative timeout is refused';
};

subtest '[az_network_dns_zones_cleanup] retry is driven by the real az() stderr' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my ($last_az, $stderr, $zone_deletions) = ('', '', 0);
    my @rm;
    $azcli->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $azcli->redefine(assert_script_run => sub { push @rm, $_[0] if $_[0] =~ /^rm /; return; });
    $azcli->redefine(script_run => sub {
            $last_az = $_[0];
            return 0 unless $last_az =~ /zone delete/;
            # First deletion is refused by Azure, the second one is accepted
            $stderr = $zone_deletions++ ? '' : 'ERROR: (CannotDeleteResource) Cannot delete resource while nested resources exist.';
            return $stderr ? 1 : 0; });
    $azcli->redefine(script_output => sub {
            return '/tmp/az.err' if $_[0] =~ /mktemp --suffix _az.err/;
            return '/tmp/az.json' if $_[0] =~ /mktemp --suffix _az.json/;
            return $stderr if $_[0] =~ /cat \/tmp\/az.err/;
            return $last_az =~ /zone list/ ? '["Pulcinella"]' : ''; });

    lives_ok { az_network_dns_zones_cleanup(resource_group => 'Pantalone') } 'Zone deletion is retried after the Azure refusal';
    is($zone_deletions, 2, 'Zone deleted at second attempt');
    is(scalar(@rm), 3, 'Temporary files removed for every az call (1 list + 2 deletions), also the refused one');
};

subtest '[az_role_definition_list]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(script_output => sub { push @calls, $_[0]; return '["Pantalone"]'; });

    my $ret = az_role_definition_list(name => 'Pulcinella');

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az role definition list/ } @calls), 'Correct composition of the main command');
    ok((any { /\[\?roleName=='Pulcinella'\]\.id/ } @calls), 'Query uses roleName filter');
    ok(($ret eq 'Pantalone'), 'Ret is the expected value, of type string');
};

subtest '[az_resource_tag] Check command composition' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(assert_script_run => sub { @calls = $_[0]; return; });
    my $resource_ids = ['/sub/A', '/sub/B'];
    my $tags = ['pcw_ignore=1'];

    az_resource_tag(resource_ids => $resource_ids, tags => $tags);

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az resource tag/ } @calls), 'Correct composition of the main command');
    ok((any { /--ids "\/sub\/A" "\/sub\/B"/ } @calls), 'Check for --ids option.');
    ok((any { /--tags "pcw_ignore=1"/ } @calls), 'Check for --tags');
};

subtest '[az_resource_tag] Test exceptions' => sub {
    dies_ok { az_resource_tag(resource_ids => ['A', 'B']) } 'Fail with missing "tags" argument';
    dies_ok { az_resource_tag(tags => ['pcw_ignore=1']) } 'Fail with missing "resource_ids" argument';
    dies_ok { az_resource_tag(resource_ids => 'string', tags => ['pcw_ignore=1']) } 'Fail with non arrayref argument - resource_ids';
    dies_ok { az_resource_tag(resource_ids => ['A', 'B'], tags => 'string') } 'Fail with non arrayref argument - tags';
};

subtest '[az_*] pathological tags' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    $azcli->redefine(assert_script_run => sub { return; });
    $azcli->redefine(script_run => sub { return 0; });
    $azcli->redefine(script_output => sub {
            return 'Lelio_az.err' if $_[0] =~ /mktemp.*_az\.err/;
            return 'Lelio_az.json' if $_[0] =~ /mktemp.*_az\.json/;
            return '{}' if $_[0] =~ /cat Lelio_az\.json/;
            return ''; });

    # Each function accepting tags, with its mandatory arguments
    # and some pathological values that are specific to it.
    my %funcs = (
        az_group_create => {args => {name => 'Arlecchino', region => 'Pulcinella'}},
        az_network_vnet_create => {args => {resource_group => 'Arlecchino', region => 'Pulcinella', vnet => 'Pantalone'}},
        az_network_nsg_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone'}},
        az_network_publicip_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone'}},
        az_network_nat_gateway_create => {args => {resource_group => 'Arlecchino', region => 'Pulcinella', name => 'Pantalone', public_ip => 'Colombina'}},
        az_network_lb_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone', vnet => 'Colombina', snet => 'Brighella', backend => 'Balanzone', frontend_ip_name => 'Tartaglia'}},
        az_vm_as_create => {args => {resource_group => 'Arlecchino', region => 'Pulcinella', name => 'Pantalone'}},
        az_img_from_vhd_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone', source => 'Colombina.vhd'}},
        az_vm_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone', image => 'Colombina'}},
        az_nic_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone', vnet => 'Colombina', subnet => 'Brighella', nsg => 'Balanzone', pubip_name => 'Tartaglia'}},
        az_storage_account_create => {
            args => {resource_group => 'Arlecchino', region => 'Pulcinella', name => 'pantalone'},
            pathological => ['a' x 129 . '=Colombina']},
        az_disk_create => {args => {resource_group => 'Arlecchino', name => 'Pantalone', size_gb => 42}},
        az_network_dns_zone_create => {
            args => {resource_group => 'Arlecchino', name => 'Pulcinella'},
            pathological => ['1Pantalone=Colombina', 'Panta.lone=Colombina', 'Panta-lone=Colombina',
                join(' ', map { "Arlecchino$_=Colombina" } 1 .. 16)]},
        az_resource_tag => {args => {resource_ids => ['/sub/A']}, array_tags => 1},
    );

    my @pathological = (
        # Shell injection and shell interpreted characters
        'Arlecchino=1234; rm -rf /',
        'Arlecchino=$(reboot)',
        'Arlecchino=`reboot`',
        'Arlecchino=${HOME}',
        'Arlecchino=a|b',
        'Arlecchino=a&&b',
        'Arlecchino=a>b',
        'Arlecchino=a<b',
        'Arlecchino=a#b',
        'Arlecchino=*',
        "Arlecchino='Colombina'",
        'Arlecchino="Colombina"',
        'Arlecchino=Colombina\\',
        "Arlecchino=Colombina\nPantalone=Balanzone",
        "Arlecchino=Colombina\tPantalone=Balanzone",
        # Format
        'Arlecchino=with space',
        'Arlecchino=aaa=bbb',
        'Arlecchino',
        '=Colombina',
        '   ',
        # Injection of az cli options
        '--debug=Colombina',
        '-o=Colombina',
        # Azure limits
        join(' ', map { "Arlecchino$_=Colombina" } 1 .. 51),
        'a' x 513 . '=Colombina',
        'Arlecchino=' . 'a' x 257,
        'Arlecchino=Colombina arlecchino=Pantalone',
        # Forbidden characters in the name
        (map { "Arlec${_}chino=Colombina" } ('<', '>', '%', '&', '\\', '?', '/')),
        # Non ASCII
        'Arlecchino=Colombìna',
    );

    my $valid = 'openqa_var_job_id=12345 openqa_var_name=12345-sle-15-SP6-Azure-x86_64-Build1.2-sles4sap_ipaddr2@64bit openqa_var_server=openqa.suse.de openqa_build=N/A openqa_created_date=2026-10-05T11:54:56';
    for my $func (sort keys %funcs) {
        my $f = \&{"sles4sap::azure_cli::$func"};
        my $tags_arg = sub { $funcs{$func}{array_tags} ? [$_[0]] : $_[0] };
        lives_ok { $f->(%{$funcs{$func}{args}}, tags => $tags_arg->($valid)) } "$func lives with valid tags";
        for my $tags (@pathological, @{$funcs{$func}{pathological} // []}) {
            throws_ok { $f->(%{$funcs{$func}{args}}, tags => $tags_arg->($tags)) } qr/Invalid tags/,
              "$func dies with tags '" . substr($tags, 0, 40) . "'";
        }
    }
};

subtest '[az_graph_query] Test exceptions' => sub {
    dies_ok { az_graph_query() } 'Fail with missing "statements" argument';
    dies_ok { az_graph_query(statements => 'almost_and_array') } 'Check if "statement" is and ARRAY';
};

subtest '[az_graph_query] ' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '"result"' if grep /out.json/, $_[0]; }
    );

    my $result = az_graph_query(statements => ['a', 'b', 'c']);

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /az graph query/ } @calls), 'Check for main command');
    ok((any { /--graph-query/ } @calls), 'Check for --graph-query');
    ok((any { /"a| b| c"/ } @calls), 'Check graph query composition');
    is ref($result), 'HASH', 'Function returns az() return structure';
};

subtest '[az_account_get_subscription_id]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az => sub { my %args = @_; push @calls, $args{az_args}; return {output => '0f2a99ba-10c7-4dd8-83fe-90c313f48030', rc => 0}; });

    my $sub_id = az_account_get_subscription_id();

    note("\n  -->  " . join("\n  -->  ", @calls));
    is($sub_id, '0f2a99ba-10c7-4dd8-83fe-90c313f48030', 'Subscription ID matches expected output');
    ok((any { /account show/ } @calls), 'Command calls account show');
};

subtest '[az_role_assignment_create] missing args' => sub {
    dies_ok { az_role_assignment_create(role => 'RoleA', scope => 'ScopeA'); } 'Die for missing assignee_object_id';
    dies_ok { az_role_assignment_create(assignee_object_id => 'ObjA', scope => 'ScopeA'); } 'Die for missing role';
    dies_ok { az_role_assignment_create(assignee_object_id => 'ObjA', role => 'RoleA'); } 'Die for missing scope';
};

subtest '[az_role_assignment_create]' => sub {
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->redefine(az => sub { my %args = @_; push @calls, $args{az_args}; return {rc => 0}; });

    az_role_assignment_create(
        assignee_object_id => 'c0ffeeee-c0ff-eeee-1234-123456abcdef',
        role => 'Linux Fence Agent Role',
        scope => '/subscriptions/sub123/resourceGroups/rg123',
        assignee_principal_type => 'ServicePrincipal'
    );

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /role assignment create/ } @calls), 'Main command creates role assignment');
    ok((any { /--assignee-object-id c0ffeeee-c0ff-eeee-1234-123456abcdef/ } @calls), 'Assignee object ID included');
    ok((any { /--role 'Linux Fence Agent Role'/ } @calls), 'Role included');
    ok((any { /--scope '\/subscriptions\/sub123\/resourceGroups\/rg123'/ } @calls), 'Scope included');
    ok((any { /--assignee-principal-type ServicePrincipal/ } @calls), 'Principal type included');
};

done_testing;
