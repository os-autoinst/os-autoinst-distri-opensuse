use strict;
use warnings;
use Test::Mock::Time;
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use List::MoreUtils qw(uniq);
use List::Util qw(any none);
use Data::Dumper;
use testapi;
use JSON::PP;
use sles4sap::sap_deployment_automation_framework::deployment;

sub undef_variables {
    my @openqa_variables = qw(
      _SECRET_AZURE_SDAF_APP_ID
      _SECRET_AZURE_SDAF_APP_PASSWORD
      _SECRET_AZURE_SDAF_TENANT_ID
      PUBLIC_CLOUD_AZURE_SUBSCRIPTION_ID
      SDAF_GIT_AUTOMATION_REPO
      SDAF_DEPLOYMENT_ID
      SDAF_ENV_CODE
      PUBLIC_CLOUD_NAMESPACE
    );
    set_var($_, '') foreach @openqa_variables;
}

subtest '[prepare_sdaf_project]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %arguments = (
        sap_sid => 'QAS',
        sdaf_region_code => 'SECE',
        env_code => 'LAB',
        deployer_vnet_code => 'DEP05',
        workload_vnet_code => 'SAP04'
    );

    my @git_commands;
    my %vnet_checks;
    $ms_sdaf->noop(qw(record_info git_clone));
    $ms_sdaf->redefine(get_workload_vnet_code => sub { return 'SAP04'; });
    $ms_sdaf->redefine(log_dir => sub { return '/tmp/openqa_logs'; });
    $ms_sdaf->redefine(script_output => sub { return "v4\nv5"; });
    $ms_sdaf->redefine(assert_script_run => sub {
            push(@git_commands, join('', $_[0])) if grep(/git/, $_[0]);
            return 1; });
    $ms_sdaf->redefine(deployment_dir => sub { return '/root/SDAF/'; });
    # this is to check if internal logic picks correct vnet code for deployment type
    $ms_sdaf->redefine(get_tfvars_path => sub {
            my (%args) = @_;
            $vnet_checks{$args{deployment_type}} = $args{vnet_code};
            return '/some/useless/path'; });
    set_var('SDAF_GIT_AUTOMATION_REPO', 'https://github.com/Azure/sap-automation.git');
    set_var('SDAF_GIT_AUTOMATION_BRANCH', 'latest');

    prepare_sdaf_project(%arguments);

    undef_variables();
    # Check correct vnet codes
    is $vnet_checks{library}, '', 'Return library without vnet code';
    is $vnet_checks{deployer}, $arguments{deployer_vnet_code}, 'Return correct vnet code for deployer';
    is $vnet_checks{workload_zone}, $arguments{workload_vnet_code}, 'Return correct vnet code for workload zone';
    is $vnet_checks{sap_system}, $arguments{workload_vnet_code}, 'Return correct vnet code for sap SUT';
};

subtest '[prepare_sdaf_project] Check directory creation' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %arguments = (
        sap_sid => 'QAS',
        sdaf_region_code => 'SECE',
        env_code => 'LAB',
        deployer_vnet_code => 'DEP05',
        workload_vnet_code => 'SAP04',
        deployment_type => 'workload_zone'
    );
    my $tfvars_file = 'Azure_SAP_Automated_Deployment/WORKSPACES/DEPLOYER/LAB-SECE-DEP05-INFRASTRUCTURE/LAB-SECE-DEP05-INFRASTRUCTURE.tfvars';
    my @mkdir_commands;

    $ms_sdaf->noop(qw(record_info git_clone));
    $ms_sdaf->redefine(script_output => sub { return "v4\nv5"; });
    $ms_sdaf->redefine(assert_script_run => sub { push(@mkdir_commands, $_[0]) if grep(/mkdir/, @_); return 1; });
    $ms_sdaf->redefine(deployment_dir => sub { return '/tmp/SDAF'; });
    $ms_sdaf->redefine(get_tfvars_path => sub { return $tfvars_file; });
    $ms_sdaf->redefine(log_dir => sub { return '/tmp/openqa_logs'; });
    $ms_sdaf->redefine(get_workload_vnet_code => sub { return 'SAP04'; });

    set_var('SDAF_GIT_AUTOMATION_REPO', 'https://github.com/Azure/sap-automation/tree/main');
    set_var('SDAF_GIT_AUTOMATION_BRANCH', 'latest');

    prepare_sdaf_project(%arguments);

    undef_variables();
    is $mkdir_commands[0], 'mkdir -p /tmp/openqa_logs', 'Create logging directory';
    is $mkdir_commands[1], 'mkdir -p Azure_SAP_Automated_Deployment/WORKSPACES/DEPLOYER/LAB-SECE-DEP05-INFRASTRUCTURE',
      'Create workspace directory';
};

subtest '[serial_console_diag_banner] ' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my @printed_lines;
    $ms_sdaf->noop(qw(wait_serial));
    $ms_sdaf->redefine(enter_cmd => sub { push(@printed_lines, $_[0]); return 1; });

    serial_console_diag_banner('Module: deploy_sdaf.pm');

    note("Banner:\n" . join("\n", @printed_lines));
    ok(grep(/Module: deploy_sdaf.pm/, @printed_lines), 'Banner must include message');

    dies_ok { serial_console_diag_banner() } 'Fail with missing test to be printed';
    dies_ok { serial_console_diag_banner('exeCuTing deploYment' x 6) } 'Fail with string exceeds max number of characters';
};

subtest '[set_common_sdaf_os_env]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %arguments = (
        sap_sid => 'RGM-79',
        deployer_vnet_code => 'RX-77-2',
        workload_vnet_code => 'RX-77D',
        sdaf_region_code => 'RX-78-1',
        env_code => 'RX-75',
        sdaf_tfstate_storage_account => 'RMV-1',
        sdaf_key_vault => 'RGT-76',
        subscription_id => 'RX-78-2',
    );
    my @file_content;
    $ms_sdaf->redefine(create_sdaf_os_var_file => sub { @file_content = @{$_[0]}; });
    $ms_sdaf->redefine(get_tfvars_path => sub { return 'RB-79'; });
    $ms_sdaf->redefine(deployment_dir => sub { return 'FF-4'; });
    $ms_sdaf->redefine(get_workload_vnet_code => sub { return 'RX-77D'; });


    my @required_variables = (
        'env_code',
        'deployer_vnet_code',
        'workload_vnet_code',
        'sap_env_code',
        'deployer_env_code',
        'sdaf_region_code',
        'SID',
        'ARM_SUBSCRIPTION_ID',
        'SAP_AUTOMATION_REPO_PATH',
        'DEPLOYMENT_REPO_PATH',
        'CONFIG_REPO_PATH',
        'deployer_parameter_file',
        'library_parameter_file',
        'sap_system_parameter_file',
        'workload_zone_parameter_file',
        'tfstate_storage_account',
        'deployerState',
        'key_vault'
    );

    set_common_sdaf_os_env(%arguments);
    note("\n  File content:\n  -->  " . join("\n  -->  ", @file_content));

    for my $variable (@required_variables) {
        ok(grep(/export $variable=*./, @file_content), "File contains defined variable: $variable");
    }
};

subtest '[az_login] Get credentials from server' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $env_variable_file_content;
    my $credentrials = {
        'sdaf' => {
            'PRD' => {client_id => 'Potato', client_secret => 'Patata', tenant_id => 'Zemiak', subscription_id => 'Batata'}
        }
    };

    $ms_sdaf->noop(qw(record_info assert_script_run script_output));
    $ms_sdaf->redefine(get_credentials => sub { return $credentrials; });
    $ms_sdaf->redefine(write_sut_file => sub { $env_variable_file_content = $_[1]; });
    set_var('PUBLIC_CLOUD_NAMESPACE', 'sdaf');
    set_var('SDAF_ENV_CODE', 'PRD');

    az_login();

    undef_variables();
    ok($env_variable_file_content =~ /export ARM_SUBSCRIPTION_ID=Batata/, 'File contains subscription id');
    ok($env_variable_file_content =~ /export ARM_CLIENT_SECRET=Patata/, 'File contains client secret');
    ok($env_variable_file_content =~ /export ARM_TENANT_ID=Zemiak/, 'File contains tenant id');
    ok($env_variable_file_content =~ /export ARM_CLIENT_ID=Potato/, 'File contains client id');
};

subtest '[az_login] Get credentials from OpenQA settings' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    set_var('_SECRET_AZURE_SDAF_APP_ID', 'Potato');
    set_var('_SECRET_AZURE_SDAF_APP_PASSWORD', 'Patata');
    set_var('_SECRET_AZURE_SDAF_TENANT_ID', 'Zemiak');
    set_var('PUBLIC_CLOUD_AZURE_SUBSCRIPTION_ID', 'Peruna');

    my $env_variable_file_content;
    $ms_sdaf->noop(qw(record_info assert_script_run script_output));
    $ms_sdaf->redefine(write_sut_file => sub { $env_variable_file_content = $_[1]; });

    az_login();

    undef_variables();
    ok($env_variable_file_content =~ /export ARM_SUBSCRIPTION_ID=Peruna/, 'File contains subscription id');
    ok($env_variable_file_content =~ /export ARM_CLIENT_SECRET=Patata/, 'File contains client secret');
    ok($env_variable_file_content =~ /export ARM_TENANT_ID=Zemiak/, 'File contains tenant id');
    ok($env_variable_file_content =~ /export ARM_CLIENT_ID=Potato/, 'File contains client id');
};

subtest '[sdaf_cleanup] Test correct usage' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->noop(qw(record_info
          script_output
          deployment_dir
    ));
    $ms_sdaf->redefine(generate_resource_group_name => sub { return 'ResourceGroup'; });
    $ms_sdaf->redefine(sdaf_execute_remover => sub { return 0; });
    $ms_sdaf->redefine(script_run => sub { return 0; });
    $ms_sdaf->redefine(az_group_exists => sub { return $JSON::PP::true; });
    $ms_sdaf->redefine(find_deployment_id => sub { return '001122'; });
    $ms_sdaf->redefine(az_storage_blob_delete => sub { return 0; });
    $ms_sdaf->redefine(az_storage_blob_list => sub { return ["LAB-SECE-12345-INFRA.terraform.tfstate", "LAB-SECE-12345-SID.terraform.tfstate"]; });
    set_var('PUBLIC_CLOUD_REGION', 'swedencentral');
    set_var('SDAF_DEPLOYER_RESOURCE_GROUP', 'OpenQA-SDAF-testing-group');
    set_var('SDAF_TFSTATE_STORAGE_ACCOUNT', 'OpenQA-SDAF-testing-tf-storage-account');

    my %cleanup_results = %{sdaf_cleanup()};
    ok(!$cleanup_results{remover_failed}, 'Remover passes with correct usage');
    is($cleanup_results{file_cleanup}, 'pass', 'File cleanup passes with correct usage');
};

subtest '[sdaf_cleanup] Test remover script failures' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $force_group_delete;
    $ms_sdaf->noop(qw(script_output deployment_dir generate_resource_group_name ));
    $ms_sdaf->redefine(az_group_exists => sub { return $JSON::PP::true; });
    $ms_sdaf->redefine(sdaf_destroy_resources => sub { $force_group_delete = 1; });
    $ms_sdaf->redefine(sdaf_execute_remover => sub { return 1; });
    $ms_sdaf->redefine(script_run => sub { return 0; });
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', $_[0], ':', $_[1])); });
    $ms_sdaf->redefine(find_deployment_id => sub { return '001122'; });
    $ms_sdaf->redefine(az_storage_blob_delete => sub { return 0; });
    $ms_sdaf->redefine(az_storage_blob_list => sub { return ["LAB-SECE-12345-INFRA.terraform.tfstate", "LAB-SECE-12345-SID.terraform.tfstate"]; });
    set_var('PUBLIC_CLOUD_REGION', 'swedencentral');
    set_var('SDAF_DEPLOYER_RESOURCE_GROUP', 'OpenQA-SDAF-testing-group');
    set_var('SDAF_TFSTATE_STORAGE_ACCOUNT', 'OpenQA-SDAF-testing-tf-storage-account');

    my %cleanup_results = %{sdaf_cleanup()};
    ok($cleanup_results{remover_failed}, 'Remover passes with correct usage');
    ok($force_group_delete, 'Function must delete resource groups after remover failure');
    is($cleanup_results{file_cleanup}, 'pass', 'File cleanup must run even after remover failure');
};

subtest '[sdaf_execute_remover] Check command line arguments' => sub {
    # Tested indirectly via sdaf_cleanup()
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my @script_run_calls;

    $ms_sdaf->noop(qw(
          upload_logs
          assert_script_run
          log_dir
          deployment_dir
          sdaf_scripts_dir )
    );
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', join(' : ', @_))); });
    $ms_sdaf->redefine(generate_resource_group_name => sub { return 'sap_system'; });
    $ms_sdaf->redefine(az_group_exists => sub { return $JSON::PP::true if grep /sap_system/, @_; });
    $ms_sdaf->redefine(script_run => sub {
            push @script_run_calls, $_[0] if grep /remover/, $_[0];
            return 0;
    });
    $ms_sdaf->redefine(get_os_variable => sub {
            return '/some/path/LAB-SECE-SAP04-INFRASTRUCTURE-6453.tfvars' if $_[0] eq 'workload_zone_parameter_file';
            return '/some/path/LAB-SECE-SAP04-QES-6453.tfvars' if $_[0] eq 'sap_system_parameter_file';
    });
    $ms_sdaf->redefine(find_deployment_id => sub { return '001122'; });
    $ms_sdaf->redefine(az_storage_blob_delete => sub { return 0; });
    $ms_sdaf->redefine(az_storage_blob_list => sub { return ["LAB-SECE-12345-INFRA.terraform.tfstate", "LAB-SECE-12345-SID.terraform.tfstate"]; });
    set_var('PUBLIC_CLOUD_REGION', 'swedencentral');
    set_var('SDAF_DEPLOYER_RESOURCE_GROUP', 'OpenQA-SDAF-testing-group');
    set_var('SDAF_TFSTATE_STORAGE_ACCOUNT', 'OpenQA-SDAF-testing-tf-storage-account');

    sdaf_cleanup();
    for my $cmd (@script_run_calls) {
        note("\n  CMD: $cmd");
        ok(grep(/^.*\/remover.sh/, split(' ', $cmd)), 'Script "remover.sh called"');
        ok(grep(/--parameterfile/, split(' ', $cmd)), 'Argument "--parameterfile" defined');
        ok(grep(/--type/, split(' ', $cmd)), 'Argument "--type" defined');
        ok(grep(/--auto-approve/, split(' ', $cmd)), 'Disable user interaction');
        ok(grep(/| tee .*\.log/, split(' ', $cmd)), 'Log command output');
        ok(grep(/\$\{PIPESTATUS\[0]}/, split(' ', $cmd)), 'Return command RC instead of tee');
    }

    # Test remover retry
    $ms_sdaf->redefine(script_run => sub { return 1; });
    dies_ok { sdaf_cleanup() } 'Test failing remover script: retried 3 times and failed';
};

subtest '[sdaf_execute_deployment] Test expected failures' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->noop(
        qw(upload_logs
          assert_script_run
          log_dir
          script_run
          record_info
          export_credentials
          get_sdaf_deployment_command
          log_command_output
        )
    );

    my @invalid_deployment_types = ('sap_sys', 'orkload', 'workload', 'zone', 'system', 'sap_system ', ' sap_system', '', ' ');
    dies_ok { sdaf_execute_deployment(deployment_type => $_) } "Fail with incorrect deployment type: '$_'" foreach @invalid_deployment_types;

    # Function must not fail with croak if command fails.
    my $croak_executed = 0;
    $ms_sdaf->redefine(croak => sub { $croak_executed = 1; die(); });
    dies_ok { sdaf_execute_deployment(deployment_type => 'sap_system') } 'Function dies with executed SDAF command RC!=0';
    is $croak_executed, 0, 'Ensure function failing because of correct reason';
};

subtest '[sdaf_execute_deployment] Test generated SDAF deployment command' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $sdaf_command_no_log;

    $ms_sdaf->redefine(script_run => sub { return 0; });
    $ms_sdaf->redefine(sdaf_scripts_dir => sub { return '/tmp/deployment'; });
    $ms_sdaf->redefine(get_os_variable => sub { return '/some/path/LAB-SECE-SAP04-INFRASTRUCTURE-6453.tfvars' });
    $ms_sdaf->redefine(get_required_var => sub { return 'swedencentral'; });

    # Capture command without logging part
    $ms_sdaf->redefine(log_command_output => sub { $sdaf_command_no_log = $_[1]; return; });

    $ms_sdaf->noop(qw(assert_script_run export_credentials record_info upload_logs log_dir set_os_variable));
    # Check if all required parameters are present including any form of value if required
    my @workload_zone_cmdline = ('^/tmp/deployment/install_workloadzone.sh\s',
        '\s--parameterfile\s.*(\s|$)',
        '\s--deployer_environment\s.*(\s|$)',
        '\s--deployer_tfstate_key\s.*(\s|$)',
        '\s--keyvault\s.*(\s|$)',
        '\s--storageaccountname\s.*(\s|$)',
        '\s--subscription\s.*(\s|$)',
        '\s--tenant_id\s.*(\s|$)',
        '\s--spn_id\s\$\{ARM_CLIENT_ID}(\s|$)',
        '\s--spn_secret\s\$\{ARM_CLIENT_SECRET}(\s|$)',
        '\s--auto-approve(\s|$)'
    );

    my @sap_system_cmdline = ('^/tmp/deployment/installer.sh',
        '\s--parameterfile\s.*(\s|$)',
        '\s--type\ssap_system(\s|$)',
        '\s--storageaccountname\s.*(\s|$)',
        '\s--state_subscription\s.*(\s|$)',
        '\s--auto-approve(\s|$)'
    );

    sdaf_execute_deployment(deployment_type => 'workload_zone');
    ok $sdaf_command_no_log =~ m/$_/, "Command for deploying workload zone must contain cmd option: '$_'" foreach @workload_zone_cmdline;
    sdaf_execute_deployment(deployment_type => 'sap_system');
    ok $sdaf_command_no_log =~ m/$_/, "Command for deploying sap systems must contain cmd option: '$_'" foreach @sap_system_cmdline;
};

subtest '[sdaf_execute_deployment] Test "retry" functionality' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->redefine(get_os_variable => sub { return '/some/path/LAB-SECE-SAP04-INFRASTRUCTURE-6453.tfvars' });
    $ms_sdaf->redefine(get_sdaf_deployment_command => sub { return 'dd if=/dev/zero of=/dev/sda'; });
    my $retry = 0;
    $ms_sdaf->redefine(script_run => sub { $retry++; print $retry; return 0 if $retry == 3; return 1 });

    $ms_sdaf->noop(
        qw(assert_script_run
          record_info
          upload_logs
          export_credentials
          log_dir
          sdaf_scripts_dir
          set_os_variable
          log_command_output
        )
    );
    ok sdaf_execute_deployment(deployment_type => 'workload_zone', retries => 3);
};

subtest '[sdaf_ssh_key_from_keyvault] Test exceptions' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $croak_message;
    $ms_sdaf->redefine(croak => sub { $croak_message = $_[0]; note("\n  -->  $_[0]"); die; });
    $ms_sdaf->noop(qw(assert_script_run homedir record_info az_keyvault_secret_show script_run));

    # Exception is handled by 'az_keyvault_secret_list'
    dies_ok { sdaf_ssh_key_from_keyvault() } 'Croak with missing $args{key_vault}';
    ok($croak_message =~ /key_vault/, 'Check if croak message is correct');

    $ms_sdaf->redefine(az_keyvault_secret_list => sub { return ['Amuro', 'Ray']; });
    dies_ok { sdaf_ssh_key_from_keyvault(key_vault => 'SCV-70 White Base') } 'Croak with az cli returning multiple key vaults';
    ok($croak_message =~ /Multiple/, 'Check if croak message is correct');

    $ms_sdaf->redefine(az_keyvault_secret_list => sub { return ['Amuro']; });

    dies_ok { sdaf_ssh_key_from_keyvault(key_vault => 'SCV-70 White Base') } 'Croak with invalid private key returned';
    ok($croak_message =~ /Failed/, 'Check if croak message is correct');
};

subtest '[sdaf_ssh_key_from_keyvault] Verify executed commands' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my @assert_script_run;
    my @script_run;
    $ms_sdaf->redefine(az_keyvault_secret_list => sub { return ['Amuro']; });
    $ms_sdaf->redefine(assert_script_run => sub { push @assert_script_run, $_[0]; return; });
    $ms_sdaf->redefine(script_run => sub { push @script_run, $_[0]; return; });

    $ms_sdaf->noop(qw(homedir record_info az_keyvault_secret_show));

    sdaf_ssh_key_from_keyvault(key_vault => 'SCV-70 White Base');

    note("\n --> " . join("\n --> ", @assert_script_run));
    ok(grep(/mkdir -p/, @assert_script_run), 'Create ssh directory');
    ok(grep(/touch/, @assert_script_run), 'Create ssh file');
    ok(grep(/chmod 700/, @assert_script_run), 'Set ssh directory permissions');
    ok(grep(/chmod 600/, @assert_script_run), 'Set public key permissions');

    note("\n --> " . join("\n --> ", @script_run));
    ok(grep(//, @assert_script_run), 'Validate ssh key');
};

subtest '[sdaf_deployment_reused]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $record_info_flag;
    $ms_sdaf->redefine(record_info => sub { $record_info_flag = 1; note(join(' ', 'RECORD_INFO -->', @_)); });


    set_var('SDAF_DEPLOYMENT_ID', undef);
    is sdaf_deployment_reused, undef, 'Return "undef" if "SDAF_DEPLOYMENT_ID" is not set.';
    set_var('SDAF_DEPLOYMENT_ID', '42');
    is sdaf_deployment_reused, '42', 'Return deployment ID if "SDAF_DEPLOYMENT_ID" is set.';
    ok($record_info_flag, 'Show record info message by default');
    $record_info_flag = undef;
    sdaf_deployment_reused(quiet => '1');
    ok(!$record_info_flag, 'Do not show "record_info" message with "quiet=>1"');
    undef_variables();
};

subtest '[validate_components]' => sub {
    ok validate_components(components => ['db_install']), "Pass with 'db_install' argument";
    ok validate_components(components => ['db_ha']), "Pass with 'db_ha' argument";
    ok validate_components(components => ['nw_pas']), "Pass with 'nw_pas' argument";
    ok validate_components(components => ['nw_aas']), "Pass with 'nw_aas' argument";
    ok validate_components(components => ['nw_ensa']), "Pass with 'nw_ensa' argument";
};

subtest '[validate_components] Exceptions' => sub {
    my @incorrect_values = ('db', 'pas', 'nw', 'ensa', 'aas', 'ha');

    foreach (@incorrect_values) {
        dies_ok { validate_components(components => [$_]) } "Fail with unsupported value: '$_'";
    }
};

subtest '[get_fencing_mechanism] Check value mapping' => sub {

    # OpenQA settinf => SDAF name
    my %value_mapping = (msi => 'AFA', sbd => 'ISCSI', asd => 'ASD');

    for my $openqa_value (keys %value_mapping) {
        set_var('SDAF_FENCING_MECHANISM', $openqa_value);
        is get_fencing_mechanism(), $value_mapping{$openqa_value},
          "OpenQA setting '$openqa_value' converts to '$value_mapping{$openqa_value}'.";
        set_var('SDAF_FENCING_MECHANISM', undef);
    }
};

subtest '[get_fencing_mechanism] Mandatory Settings' => sub {
    set_var('SDAF_FENCING_MECHANISM', undef);
    dies_ok { get_fencing_mechanism() } 'Croak with "SDAF_FENCING_MECHANISM" not being set';
};

subtest '[get_fencing_mechanism] Unsupported values' => sub {
    for my $bad_value ('msii', 'amsi', 'iscsi', 'sbdf', '', ' ') {
        set_var('SDAF_FENCING_MECHANISM', $bad_value);
        dies_ok { get_fencing_mechanism() } "Croak with unsupported 'SDAF_FENCING_MECHANISM' value: '$bad_value'";
        set_var('SDAF_FENCING_MECHANISM', undef);
    }
};

subtest '[sdaf_upload_logs]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %arguments = (
        hostname => 'QAS-hostname',
        sap_sid => 'QAS'
    );
    $ms_sdaf->noop(qw(record_info script_run script_output upload_logs));

    Test::MockModule->new('basetest');
    $autotest::current_test = new basetest;

    set_var('SUPPORTCONFIG', undef);
    ok sdaf_upload_logs(hostname => $arguments{hostname}, sap_sid => $arguments{sap_sid});

    set_var('SUPPORTCONFIG', '1');
    ok sdaf_upload_logs(hostname => $arguments{hostname}, sap_sid => $arguments{sap_sid});
};

subtest '[get_sdaf_resource_group]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->noop('record_info');
    $ms_sdaf->redefine(az_group_name_get => sub { return ['Resource_group']; });

    is get_sdaf_resource_group(deployment_id => '123',
        resource_group_type => 'workload_zone'), 'Resource_group', 'Return exactly one RG';
};

subtest '[get_sdaf_resource_group] errors' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', $_[0], ':', $_[1])); });
    $ms_sdaf->redefine(az_group_name_get => sub { return ['Resource_group']; });

    is get_sdaf_resource_group(deployment_id => '123',
        resource_group_type => 'workload_zone'), 'Resource_group', 'Return exactly one RG';
};

subtest '[get_sdaf_resource_group] missing args' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    $ms_sdaf->noop('record_info');
    $ms_sdaf->redefine(az_group_name_get => sub { return {data => []}; });
    dies_ok { get_sdaf_resource_group(deployment_id => '123', resource_group_type => 'workload_zone') } 'Fail with empty result';

    $ms_sdaf->redefine(az_group_name_get => sub { return {data => ['First_result', 'Oh_no-second_one']}; });
    dies_ok { get_sdaf_resource_group(deployment_id => '123', resource_group_type => 'workload_zone') } 'Fail with more than one results';
};

subtest '[Check credentials] Long name regex ' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %credentials = (client_id => 'Potato', client_secret => 'Patata', tenant_id => 'Zemiak', subscription_id => 'Batata');
    set_var('SDAF_ENV_CODE', 'PRD');
    set_var('SDAF_DEPLOYER_KEY_VAULT', 'prdseceasdf');
    set_var('SDAF_DEPLOYER_VNET_CODE', 'DEP00');
    set_var('PUBLIC_CLOUD_REGION', 'swedencentral');

    my @expected_result = (
        'https://fire/penguin/disco/panda/PRD-SECE-DEP00-client-secret',
        'https://fire/penguin/disco/panda/PRD-SECE-DEP00-client-id',
        'https://fire/penguin/disco/panda/PRD-SECE-DEP00-tenant-id',
        'https://fire/penguin/disco/panda/PRD-SECE-DEP00-subscription-id'
    );
    my @secrets_found;
    $ms_sdaf->redefine(export_credentials => sub { return \%credentials; });
    $ms_sdaf->redefine(az_keyvault_secret_show => sub { my %arguments = @_; push(@secrets_found, $arguments{id});
            return 'secret' });
    $ms_sdaf->redefine(define_secret_variable => sub { return 0; });
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', "$_[0]", ':', "$_[1]")); });
    $ms_sdaf->redefine(script_run => sub { return 0; });
    $ms_sdaf->redefine(az_keyvault_secret_list => sub { return [
                'https://fire/penguin/disco/panda/PRD-SECE-DEP00-client-secret',
                'https://fire/penguin/disco/panda/PRD-SECE-DEP00-client-id',
                'https://fire/penguin/disco/panda/PRD-SECE-DEP00-tenant-id',
                'https://fire/penguin/disco/panda/PRD-SECE-DEP00-subscription-id',
                'https://just/a/boring/whale-id'
            ];
    });

    check_credentials();

    undef_variables();
    for my $secret (@secrets_found) {
        ok(grep($secret, @expected_result), "Long secret '$secret' found in keyvault");
    }
    ok(!grep(/whale-id/, @secrets_found), 'Incorrect secret ID must be ommited');
};

subtest '[Check credentials] Short name regex ' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my %credentials = (client_id => 'Potato', client_secret => 'Patata', tenant_id => 'Zemiak', subscription_id => 'Batata');
    set_var('SDAF_ENV_CODE', 'PRD');
    set_var('SDAF_DEPLOYER_KEY_VAULT', 'prdseceasdf');
    set_var('SDAF_DEPLOYER_VNET_CODE', 'DEP00');
    set_var('PUBLIC_CLOUD_REGION', 'swedencentral');

    my @expected_result = (
        'https://fire/penguin/disco/panda/PRD-client-secret',
        'https://fire/penguin/disco/panda/PRD-client-id',
        'https://fire/penguin/disco/panda/PRD-tenant-id',
        'https://fire/penguin/disco/panda/PRD-subscription-id'
    );
    my @secrets_found;
    $ms_sdaf->redefine(export_credentials => sub { return \%credentials; });
    $ms_sdaf->redefine(az_keyvault_secret_show => sub { my %arguments = @_; push(@secrets_found, $arguments{id});
            return 'secret' });
    $ms_sdaf->redefine(define_secret_variable => sub { return 0; });
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', "$_[0]", ':', "$_[1]")); });
    $ms_sdaf->redefine(script_run => sub { return 0; });
    $ms_sdaf->redefine(az_keyvault_secret_list => sub { return [
                'https://fire/penguin/disco/panda/PRD-client-secret',
                'https://fire/penguin/disco/panda/PRD-client-id',
                'https://fire/penguin/disco/panda/PRD-tenant-id',
                'https://fire/penguin/disco/panda/PRD-subscription-id',
                'https://just/a/boring/whale-id'
            ];
    });

    check_credentials();

    undef_variables();
    for my $secret (@secrets_found) {
        ok(grep($secret, @expected_result), "Short secret '$secret' found in keyvault");
    }
};

subtest '[apply_no_cleanup_tag]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my $tag_called;
    $ms_sdaf->redefine(az_resource_tag => sub { $tag_called = '1' });
    $ms_sdaf->redefine(az_resource_list => sub { return []; });
    $ms_sdaf->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    set_var('SDAF_NO_CLEANUP_TAG', '1');
    apply_no_cleanup_tag(resource_group => 'firepenguindiscopanda', no_cleanup_tag => 'justaboringwhale');
    is $tag_called, undef, '"az_resource_tag" is not called if no resource is found';

    $ms_sdaf->redefine(az_resource_list => sub { return ['fire', 'penguin', 'disco', 'panda']; });
    apply_no_cleanup_tag(resource_group => 'firepenguindiscopanda', no_cleanup_tag => 'justaboringwhale');
    is $tag_called, '1', '"az_resource_tag" is called if resource is found';

    set_var('SDAF_NO_CLEANUP_TAG', undef);
};

subtest '[collect_instance_view_info]' => sub {
    my $ms_sdaf = Test::MockModule->new('sles4sap::sap_deployment_automation_framework::deployment', no_auto => 1);
    my @az_vm_list_calls;
    my @instance_view_calls;
    my ($record_title, $record_msg);

    $ms_sdaf->redefine(find_deployment_id => sub { return '112233'; });
    $ms_sdaf->redefine(get_sdaf_resource_group => sub {
            my (%args) = @_;
            return 'workload-rg' if $args{resource_group_type} eq 'workload_zone';
            return 'sapsystem-rg' if $args{resource_group_type} eq 'sap_system';
            return '';
    });
    $ms_sdaf->redefine(get_deployer_vm_name => sub {
            return 'deployer-vm';
    });
    $ms_sdaf->redefine(az_vm_list => sub {
            my (%args) = @_;
            push @az_vm_list_calls, \%args;
            return ['iscsi-vm'] if $args{resource_group} eq 'workload-rg';
            return ['sut-vm1', 'sut-vm2'] if $args{resource_group} eq 'sapsystem-rg';
            return undef;
    });
    $ms_sdaf->redefine(az_vm_instance_view_get => sub {
            my (%args) = @_;
            push @instance_view_calls, \%args;
            if ($args{query} eq 'instanceView.statuses') {
                return (
                    {code => 'ProvisioningState/succeeded', displayStatus => 'Provisioning succeeded'},
                    {code => 'PowerState/running', displayStatus => 'VM running'},
                );
            }
            return (
                {code => 'ProvisioningState/succeeded', displayStatus => 'Ready'},
            );
    });
    $ms_sdaf->redefine(record_info => sub {
            ($record_title, $record_msg) = @_;
            note(join(' ', 'RECORD_INFO -->', $_[0], ':', $_[1]));
    });

    set_var('SDAF_DEPLOYER_RESOURCE_GROUP', 'OpenQA-SDAF-DEPLOYER-RG');

    collect_instance_view_info();

    undef_variables();
    set_var('SDAF_DEPLOYER_RESOURCE_GROUP', undef);

    # Verify az_vm_list is skipped for DEPLOYER RG
    is scalar(@az_vm_list_calls), 2, 'az_vm_list called only for workload and sap_system RGs';
    is $az_vm_list_calls[0]{resource_group}, 'workload-rg', 'First az_vm_list call targets workload-rg';
    is $az_vm_list_calls[0]{query}, '[?tags.deployment_id].name', 'az_vm_list uses expected JMESPath query';
    is $az_vm_list_calls[1]{resource_group}, 'sapsystem-rg', 'Second az_vm_list call targets sapsystem-rg';

    # 4 VMs * 2 queries = 8 calls
    is scalar(@instance_view_calls), 8, 'az_vm_instance_view_get called twice per VM';

    # Verify record_info title and formatted output
    is $record_title, 'VM status', 'record_info title is "VM status"';
    like $record_msg, qr/# VM: deployer-vm \(RG: OpenQA-SDAF-DEPLOYER-RG\)/, 'Output contains deployer VM';
    like $record_msg, qr/# VM: iscsi-vm \(RG: workload-rg\)/, 'Output contains workload/iSCSI VM';
    like $record_msg, qr/# VM: sut-vm1 \(RG: sapsystem-rg\)/, 'Output contains first SUT VM';
    like $record_msg, qr/# VM: sut-vm2 \(RG: sapsystem-rg\)/, 'Output contains second SUT VM';
    like $record_msg, qr/# query: instanceView\.statuses\nProvisioningState\/succeeded: Provisioning succeeded\nPowerState\/running: VM running/, 'instanceView.statuses formatted properly';
    like $record_msg, qr/# query: instanceView\.vmAgent\.statuses\nProvisioningState\/succeeded: Ready/, 'instanceView.vmAgent.statuses formatted properly';
};

done_testing;
