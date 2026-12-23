use strict;
use warnings;
use Test::Mock::Time;
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use testapi;
use POSIX qw(strftime);
use List::Util qw(any none);
use Data::Dumper;
use sles4sap::sap_deployment_automation_framework::subscription_cleanup;

sub undef_variables {
    my @openqa_variables = qw( OPENQA_HOSTNAME SDAF_CLEANUP_RETENTION_SEC );
    set_var($_, undef) foreach @openqa_variables;
}

subtest '[get_orphaned_resource_groups] Check KQM composition' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    # Capture only calls from single execution
    $azcli->redefine(script_run => sub { push @calls, $_[0] if $_[0] =~ /sap_system/; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '[]' if grep /out.json/, $_[0]; }
    );
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    $cleanup->redefine(no_cleanup_tag => sub { return 'no_cleanup'; });

    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_resource_groups();

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /resourcecontainers/ } @calls), 'Query resource containers');
    ok((any { /where name matches regex/ } @calls), 'Query resource name');
    ok((any { /where not\(bag_keys\(tags\) has/ } @calls), 'Filter out "no cleanup" tag');
    ok((any { /project id, name/ } @calls), 'Include resource ID and name in output');
    ok((any { /deployment_id\=tostring\(tags.deployment_id\)/ } @calls), 'Include "deployment_id" tag in output');
    ok((any { /openqa_created_date\=tostring\(tags\.openqa_created_date\)/ } @calls), 'Include "openqa_created_date" tag in output');

    undef_variables();
};

subtest '[get_orphaned_resource_groups] Check deletion list logic' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my $old = '1999-01-01T00:00:00+00:00';
    my $young = strftime('%Y-%m-%dT%H:%M:%S+00:00', gmtime);
    # az graph query return samples
    my @sap_systems = (
        {name => 'SDAF-OpenQA-sap_system-1', openqa_created_date => $old, deployment_id => '1'},
        {name => 'SDAF-OpenQA-sap_system-2', openqa_created_date => $young, deployment_id => '2'},
    );
    my @workload_zones = (
        {name => 'SDAF-OpenQA-workload_zone-1', openqa_created_date => $old, deployment_id => '1'},
        {name => 'SDAF-OpenQA-workload_zone-2', openqa_created_date => $old, deployment_id => '2'},
        {name => 'SDAF-OpenQA-workload_zone-3', openqa_created_date => $old, deployment_id => '3'},
        {name => 'SDAF-OpenQA-workload_zone-4', openqa_created_date => $young, deployment_id => '4'},
    );
    $cleanup->redefine(no_cleanup_tag => sub { return 'no_cleanup'; });
    $cleanup->redefine(az_graph_query => sub {
            my %args = @_;
            my $is_sap_query = grep { /SDAF-OpenQA-sap_system/ } @{$args{statements}};
            return {error => 0, rc => 0, output => $is_sap_query ? \@sap_systems : \@workload_zones};
    });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{sap_systems} = [];
    $cleanup_result->{results}{workload_zones} = [];
    $cleanup_result->get_orphaned_resource_groups();

    my $sap_ids = $cleanup_result->{results}{sap_systems};
    my $zone_ids = $cleanup_result->{results}{workload_zones};

    note("\n SAP systems --> " . join("\n --> ", Dumper($cleanup_result->{results}{sap_systems})));
    note("\n Workload zones--> " . join("\n --> ", Dumper($cleanup_result->{results}{workload_zones})));

    ok((any { $_->{name} eq 'SDAF-OpenQA-sap_system-1' } @$sap_ids), '"sap_system" older than retention time is marked for deletion');
    ok((none { $_->{name} eq 'SDAF-OpenQA-sap_system-2' } @$sap_ids), '"sap_system" younger than retention time is not marked for deletion');
    ok((any { $_->{name} eq 'SDAF-OpenQA-workload_zone-1' } @$zone_ids), 'Old "workload_zone" is marked if its "sap_system" is marked for deletion');
    ok((none { $_->{name} eq 'SDAF-OpenQA-workload_zone-2' } @$zone_ids), 'Do not mark old workload zone for deletion without "sap_system" being marked too.');
    ok((any { $_->{name} eq 'SDAF-OpenQA-workload_zone-3' } @$zone_ids), 'Old "workload_zone" is marked if corresponding "sap_system" does not exist');
    ok((none { $_->{name} eq 'SDAF-OpenQA-workload_zone-4' } @$zone_ids), '"workload_zone" younger than retention time is not marked');

    undef_variables();
};

subtest '[destroy_orphaned_groups] Groups pass with RC0' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    $cleanup->redefine(az_group_delete => sub {
            return {rc => 0, output => {}, error => ''};
    });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{sap_systems} = [{
            name => 'SDAF-OpenQA-sap_system-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => undef
    }];
    $cleanup_result->{results}{workload_zones} = [{
            name => 'SDAF-OpenQA-workload_zone-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => undef
    }];
    $cleanup_result->destroy_orphaned_groups();
    note("\n SAP systems --> " . join("\n --> ", Dumper($cleanup_result->{results}{sap_systems})));
    note("\n Workload zones--> " . join("\n --> ", Dumper($cleanup_result->{results}{workload_zones})));

    ok(($cleanup_result->{results}{sap_systems}[0]->{result} eq 'deleted'),
        'SAP systems group reports as "deleted" with RC0');
    ok(($cleanup_result->{results}{workload_zones}[0]->{result} eq 'deleted'),
        'Workload zone group reports as "deleted" with RC0');

    undef_variables();
};

subtest '[destroy_orphaned_groups] SAP systems failure skips workload zone' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my @deleted;
    $cleanup->redefine(az_group_delete => sub {
            my %args = @_;
            push @deleted, $args{name};
            return {rc => 1, output => {}, error => ''};
    });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{sap_systems} = [{
            name => 'SDAF-OpenQA-sap_system-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => undef
    }];
    $cleanup_result->{results}{workload_zones} = [{
            name => 'SDAF-OpenQA-workload_zone-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => undef
    }];
    $cleanup_result->destroy_orphaned_groups();
    note("\n SAP systems --> " . join("\n --> ", Dumper($cleanup_result->{results}{sap_systems})));
    note("\n Workload zones--> " . join("\n --> ", Dumper($cleanup_result->{results}{workload_zones})));

    ok(($cleanup_result->{results}{sap_systems}[0]->{result} eq 'failed'),
        'SAP systems group reports as "failed" with RC1');
    ok(($cleanup_result->{results}{workload_zones}[0]->{result} eq 'skipped'),
        'Workload zone group reports as "skipped" with SAP systems failed');
    ok((none { $_ eq 'SDAF-OpenQA-workload_zone-42' } @deleted),
        'Skipped workload zone group is not destroyed');

    undef_variables();
};

subtest '[export_cleanup_report] Summary update' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my @deleted;
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup->noop(qw(write_sut_file upload_logs assert_script_run));
    $cleanup_result->{results}{sap_systems} = [{
            name => 'SDAF-OpenQA-sap_system-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => 'failed'
        },
        {
            name => 'SDAF-OpenQA-sap_system-43',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => 'deleted'
        }
    ];
    $cleanup_result->{results}{workload_zones} = [{
            name => 'SDAF-OpenQA-workload_zone-42',
            deployment_id => '42',
            openqa_created_date => '1999-01-01T00:00:00',
            result => 'skipped'
    }];

    $cleanup_result->export_cleanup_report();

    ok(($cleanup_result->{summary}{deleted} == 1),
        'Deleted summary reflects number of deleted resources');
    ok(($cleanup_result->{summary}{failed} == 1),
        'Deleted summary reflects number of failed resources');
    ok(($cleanup_result->{summary}{skipped} == 1),
        'Deleted summary reflects number of skipped resources');
    ok(($cleanup_result->{summary}{found} == 3),
        'Deleted summary reflects number of found resources');
    undef_variables();
};

subtest '[get_orphaned_resources] Check KQM composition' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '[]' if grep /out.json/, $_[0]; }
    );
    $cleanup->redefine(generate_deployer_name => sub { return '42-OpenQA_Deployer_VM'; });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    $cleanup->redefine(no_cleanup_tag => sub { return 'no_cleanup'; });

    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_resources();

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /graph-query "Resources\|/ } @calls), 'Query resources');
    ok((any { /where name matches regex/ } @calls), 'Query resource name');
    ok((any { /where not\(bag_keys\(tags\) has/ } @calls), 'Filter out "no cleanup" tag');
    ok((any { /project id, name/ } @calls), 'Include resource ID and name in output');
    ok((any { /deployment_id\=tostring\(tags.deployment_id\)/ } @calls), 'Include "deployment_id" tag in output');
    ok((any { /openqa_created_date\=tostring\(tags\.openqa_created_date\)/ } @calls), 'Include "openqa_created_date" tag in output');

    undef_variables();
};

subtest '[destroy_orphaned_resources] ' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    $cleanup->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });

    my @deleted;
    $cleanup->redefine(az_resource_delete => sub {
            my %args = @_; push @deleted, $args{ids};
            return 0; });

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{deployer_vms} = [
        {
            'result' => undef,
            'deployment_id' => '42',
            'name' => '42-OpenQA_Deployer_VM_OS',
            'id' => '/GROUP_A/42-OpenQA_Deployer_VM_OS',
            'resourceGroup' => 'GROUP_A',
            'openqa_created_date' => '1999-01-01T00:00:00'
        },
        {
            'id' => '/GROUP_A/42-OPENQA_DEPLOYER_VM',
            # lowercase group name is intentional - Azure is not case sensitive in group naming
            # Azure CLI is also inconsistent in letter case when returning data
            'resourceGroup' => 'group_a',
            'openqa_created_date' => '1999-01-01T00:00:00',
            'result' => undef,
            'deployment_id' => '42',
            'name' => '42-OpenQA_Deployer_VM'
        },
        {
            'id' => '/GROUP_B/43-OpenQA_Deployer_VM',
            'resourceGroup' => 'GROUP_B',
            'openqa_created_date' => '1999-01-01T00:00:00',
            'name' => '43-OpenQA_Deployer_VM',
            'result' => undef,
            'deployment_id' => '43'
        }
    ];
    $cleanup_result->destroy_orphaned_resources();
    note("\n --> " . join("\n --> ", @deleted));
    is scalar(@deleted), 2, 'VM resources must be deleted in two separate groups';
    ok((none { /GROUP_A/ && /GROUP_B/ } @deleted),
        'Resources from different groups must not be deleted together');
    undef_variables();
};

subtest '[_time_test] Check time format parsing' => sub {
    my $orphaned_z = '1999-01-01T00:00:00Z';
    my $orphaned_z_micro = '1999-01-01T00:00:00.123456Z';
    my $orphaned_offset = '1999-01-01T00:00:00+02:00';
    my $orphaned_plain = '1999-01-01T00:00:00';
    my $valid_z = strftime('%Y-%m-%dT%H:%M:%SZ', gmtime);

    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test($orphaned_z, 43200),
      'Parse ISO 8601 timestamp ending with Z and detect orphaned resource';
    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test($orphaned_z_micro, 43200),
      'Parse ISO 8601 timestamp with microseconds and Z suffix';
    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test($orphaned_offset, 43200),
      'Parse ISO 8601 timestamp with +HH:MM offset';
    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test($orphaned_plain, 43200),
      'Parse ISO 8601 timestamp without offset (UTC)';
    ok !sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test($valid_z, 43200),
      'Valid timestamp with Z suffix is not orphaned';
    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test('1999-01-01T00:00:00-05:00', 43200),
      'Parse ISO 8601 timestamp with negative offset';
    ok sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test('1999-01-01T00:00:00.123456', 43200),
      'Parse ISO 8601 timestamp with microseconds and no offset';
    dies_ok { sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test('garbage', 43200) }
    'Fail with unparsable input_time';

    dies_ok { sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test(undef, 43200) }
    'Fail with missing input_time argument';
    dies_ok { sles4sap::sap_deployment_automation_framework::subscription_cleanup::_time_test('1999-01-01T00:00:00Z', undef) }
    'Fail with missing retention_sec argument';
};

subtest '[get_orphaned_tfstate_files] Check command composition' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my $azcli = Test::MockModule->new('sles4sap::azure_cli', no_auto => 1);
    my @calls;
    $azcli->noop('assert_script_run');
    $azcli->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $azcli->redefine(script_output => sub {
            return 'out.json' if grep /az.json/, $_[0];
            return '[]' if grep /out.json/, $_[0]; }
    );
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{tfstate_files} = [];
    $cleanup_result->get_orphaned_tfstate_files(storage_accounts => ['AccA', 'AccB']);

    note("\n --> " . join("\n --> ", @calls));
    ok((any { /storage blob list/ } @calls), 'Query blob list');
    ok((any { /--container-name tfstate/ } @calls), 'Use "tfstate" container');
    ok((any { /--account-name AccA/ } @calls), 'Query storage account AccA');
    ok((any { /--account-name AccB/ } @calls), 'Query storage account AccB');
    ok((any { /creationTime:properties\.creationTime/ } @calls), 'Include creation time in output');
    ok((any { /leaseState:properties\.lease\.state/ } @calls), 'Include lease state in output');
    ok((any { /vm list/ } @calls), 'Query virtual machines');
    ok((none { /vm list.*-g / } @calls), 'Query virtual machines in the whole subscription');
    ok((any { /tags\.deployment_id/ } @calls), 'Include "deployment_id" tag of virtual machines');

    undef_variables();
};

subtest '[get_orphaned_tfstate_files] Check deletion list logic' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my $orphaned = '1999-01-01T00:00:00+00:00';
    my $protected = strftime('%Y-%m-%dT%H:%M:%S+00:00', gmtime);
    my @blobs = (
        {name => 'ABC-SECE-1-INFRASTRUCTURE.terraform.tfstate', creationTime => $orphaned, leaseState => 'available'},
        {name => 'ABC-SECE-1-SID.terraform.tfstate', creationTime => $orphaned, leaseState => 'available'},
        {name => 'ABC-SECE-2-SID.terraform.tfstate', creationTime => $orphaned, leaseState => 'available'},
        {name => 'ABC-SECE-3-SID.terraform.tfstate', creationTime => $protected, leaseState => 'available'},
        {name => 'ABC-SECE-4-SID.terraform.tfstate', creationTime => $orphaned, leaseState => 'leased'},
        {name => 'ABC-SECE-5-SID.terraform.tfstate', creationTime => $orphaned, leaseState => 'breaking'},
        {name => 'ABC-SECE-DEP05-INFRASTRUCTURE.terraform.tfstate', creationTime => $orphaned, leaseState => 'available'},
        {name => 'random_file.txt', creationTime => $orphaned, leaseState => 'available'},
    );
    $cleanup->redefine(az_vm_list => sub { return ['2']; });
    $cleanup->redefine(az_storage_blob_list => sub { return \@blobs; });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{tfstate_files} = [];
    $cleanup_result->get_orphaned_tfstate_files(storage_accounts => ['AccA']);

    my $files = $cleanup_result->{results}{tfstate_files};
    note("\n tfstate files --> " . join("\n --> ", Dumper($files)));

    ok((any { $_->{name} eq 'ABC-SECE-1-INFRASTRUCTURE.terraform.tfstate' } @$files), 'Old INFRASTRUCTURE file without VM is marked');
    ok((any { $_->{name} eq 'ABC-SECE-1-SID.terraform.tfstate' } @$files), 'Old SID file without VM is marked');
    ok((none { $_->{name} eq 'ABC-SECE-2-SID.terraform.tfstate' } @$files), 'Old file with existing VM is not marked');
    ok((none { $_->{name} eq 'ABC-SECE-3-SID.terraform.tfstate' } @$files), 'File younger than retention time is not marked');
    ok((none { $_->{name} eq 'ABC-SECE-DEP05-INFRASTRUCTURE.terraform.tfstate' } @$files), 'File with non numeric deployment ID is not marked');
    ok((none { $_->{name} eq 'random_file.txt' } @$files), 'File with unexpected name is not marked');
    ok((none { $_->{name} eq 'ABC-SECE-4-SID.terraform.tfstate' } @$files), 'File with active lease is not marked');
    ok((none { $_->{name} eq 'ABC-SECE-5-SID.terraform.tfstate' } @$files), 'File with breaking lease is not marked');
    ok((any { $_->{name} eq 'ABC-SECE-1-SID.terraform.tfstate' and $_->{storage_account} eq 'AccA' and $_->{deployment_id} eq '1' } @$files),
        'Marked file has storage account and deployment ID');

    undef_variables();
};

subtest '[destroy_orphaned_tfstate_files] Result per rc' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    my (@deleted, @failok);
    $cleanup->redefine(az_storage_blob_delete => sub {
            my %args = @_;
            push @deleted, $args{name};
            push @failok, $args{failok};
            return $args{name} eq 'ABC-SECE-1-SID.terraform.tfstate' ? 0 : 1;
    });
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{tfstate_files} = [
        {name => 'ABC-SECE-1-SID.terraform.tfstate', storage_account => 'AccA', deployment_id => '1', creationTime => '1999-01-01T00:00:00+00:00', result => undef},
        {name => 'ABC-SECE-2-SID.terraform.tfstate', storage_account => 'AccA', deployment_id => '2', creationTime => '1999-01-01T00:00:00+00:00', result => undef},
        {name => 'ABC-SECE-3-SID.terraform.tfstate', storage_account => 'AccA', deployment_id => '3', creationTime => '1999-01-01T00:00:00+00:00', result => 'deleted'},
    ];
    $cleanup_result->destroy_orphaned_tfstate_files();
    note("\n tfstate files --> " . join("\n --> ", Dumper($cleanup_result->{results}{tfstate_files})));

    ok(($cleanup_result->{results}{tfstate_files}[0]->{result} eq 'deleted'), 'Blob reports as "deleted" with RC0');
    ok(($cleanup_result->{results}{tfstate_files}[1]->{result} eq 'failed'), 'Blob reports as "failed" with RC1');
    ok((none { $_ eq 'ABC-SECE-3-SID.terraform.tfstate' } @deleted), 'Already processed blob is not deleted again');
    ok((@failok > 0 and not grep { !$_ } @failok), 'Delete is called with "failok" set to 1');

    undef_variables();
};

subtest '[get_orphaned_tfstate_files] Missing storage_accounts croaks' => sub {
    my $cleanup = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::subscription_cleanup', no_auto => 1);
    $cleanup->redefine(get_current_job_id => sub { return '42'; });
    $cleanup->redefine(get_job_info => sub { return {t_started => '1999-01-01T00:00:00'}; });
    set_var('OPENQA_HOSTNAME', 'Ivory');

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->{results}{tfstate_files} = [];

    dies_ok { $cleanup_result->get_orphaned_tfstate_files() } 'Die without "storage_accounts"';
    dies_ok { $cleanup_result->get_orphaned_tfstate_files(storage_accounts => 'AccA') } 'Die when "storage_accounts" is not an ARRAY ref';

    undef_variables();
};

done_testing;
