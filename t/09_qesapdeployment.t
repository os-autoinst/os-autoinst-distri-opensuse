use strict;
use warnings;
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use Test::Mock::Time;

use List::Util qw(all any none);
use NetAddr::IP;

use testapi 'set_var';
use sles4sap::qesap::qesapdeployment;

set_var('QESAP_CONFIG_FILE', 'MARLIN');

sub create_qesap_prepare_env_mocks_noret {
    my $called_functions = shift;
    my $mock_func = shift;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);

    # First mock functions returning nothing
    foreach (@{$mock_func}) {
        my $fn = $_;
        $called_functions->{$fn} = 0;
        $qesap->redefine($fn => sub { $called_functions->{$fn} = 1; return; });
    }
    return $qesap;
}

sub create_qesap_prepare_env_mocks_with_calls {
    my ($qesap, $called_functions) = @_;

    # then mock functions with some more complex return value
    $called_functions->{_qesap_get_file_paths} = 0;
    $qesap->redefine(_qesap_get_file_paths => sub {
            $called_functions->{_qesap_get_file_paths} = 1;
            my %paths;
            $paths{qesap_conf_src} = '/REEF';
            $paths{qesap_conf_trgt} = '/SYDNEY.YAML';
            $paths{terraform_dir} = '/SPLASH';
            $paths{deployment_dir} = '/WAVE';
            $paths{roles_dir} = '/BRUCE';
            return (%paths);
    });
    $called_functions->{qesap_get_terraform_dir} = 0;
    $qesap->redefine(qesap_get_terraform_dir => sub { $called_functions->{qesap_get_terraform_dir} = 1; return '/SHELL'; });
    $called_functions->{qesap_execute} = 0;
    $qesap->redefine(qesap_execute => sub { $called_functions->{qesap_execute} = 1; return (0, "ALL GOOD"); });

    return $qesap;
}

subtest '[qesap_get_inventory] upper case' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{terraform_dir} = '/BRUCE';
            return (%paths);
    });

    my $inventory_path = qesap_get_inventory(provider => 'NEMO');

    note('inventory_path --> ' . $inventory_path);
    is $inventory_path, '/BRUCE/nemo/inventory.yaml', "inventory_path:$inventory_path is the expected one";
};

subtest '[qesap_get_inventory] lower case' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{terraform_dir} = '/BRUCE';
            return (%paths);
    });

    my $inventory_path = qesap_get_inventory(provider => 'nemo');

    note('inventory_path --> ' . $inventory_path);
    is $inventory_path, '/BRUCE/nemo/inventory.yaml', "inventory_path:$inventory_path is the expected one";
};

subtest '[qesap_get_inventory] qesap_release forwarded' => sub {
    my @calls;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(qesap_get_terraform_dir => sub {
            my (%args) = @_;
            push @calls, {%args};
            return '/BRUCE';
    });

    my $inventory_path = qesap_get_inventory(provider => 'nemo', qesap_release => '2.6.15');

    is $inventory_path, '/BRUCE/inventory.yaml', 'Inventory path built from terraform dir';
    is scalar @calls, 1, 'terraform dir resolved exactly once';
    is $calls[0]{provider}, 'nemo', 'provider forwarded to qesap_get_terraform_dir';
    is $calls[0]{qesap_release}, '2.6.15', 'qesap_release forwarded when provided';
};

subtest '[qesap_get_inventory] qesap_release omitted' => sub {
    my @calls;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(qesap_get_terraform_dir => sub {
            my (%args) = @_;
            push @calls, {%args};
            return '/BRUCE';
    });

    my $inventory_path = qesap_get_inventory(provider => 'nemo');

    is $inventory_path, '/BRUCE/inventory.yaml', 'Path still correct without qesap_release';
    is scalar @calls, 1, 'terraform dir resolved exactly once';
    ok !defined $calls[0]{qesap_release}, 'qesap_release is undef when not provided';
};

subtest '[qesap_ansible_cmd] venv is a sibling of the deployment folder' => sub {
    my @venvs;
    my $cache_probe_ret = 0;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    # _qesap_get_paths() and _qesap_deployment_dir() are not mocked: the venv has to
    # follow the deployment folder that the code resolves on its own.
    $qesap->redefine(script_run => sub { return $cache_probe_ret; });
    $qesap->redefine(qesap_get_inventory => sub { return '/INVENTORY'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @venvs, $args{venv};
            return 0;
    });

    my @cases = (
        {name => 'default deployment folder',
            release => undef, cache_probe_ret => 1,
            expected => '/root/exec_venv'},
        {name => 'cached release baked with its own venv',
            release => '2.6.15', cache_probe_ret => 0,
            expected => '/root/qesap_cache/2.6.15/exec_venv'},
        {name => 'cache miss falls back to the default folder',
            release => '2.6.15', cache_probe_ret => 1,
            expected => '/root/exec_venv'},
    );

    set_var('QESAP_INSTALL_VERSION', undef);
    my $i = 0;
    foreach my $case (@cases) {
        $cache_probe_ret = $case->{cache_probe_ret};
        qesap_ansible_cmd(provider => 'AZURE', cmd => 'uptime', qesap_release => $case->{release});
        is scalar @venvs, $i + 1, "$case->{name}: one venv command executed";
        is $venvs[$i], $case->{expected}, $case->{name};
        $i++;
    }
};

subtest '[qesap_ansible_cmd] forwards qesap_release to the inventory' => sub {
    my @inventory_args;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(script_run => sub { return 1; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_venv_cmd_exec => sub { return 0; });
    $qesap->redefine(qesap_get_inventory => sub {
            my (%args) = @_;
            push @inventory_args, {%args};
            return '/INVENTORY';
    });

    qesap_ansible_cmd(provider => 'AZURE', cmd => 'uptime', qesap_release => '2.6.15');

    is $inventory_args[0]{qesap_release}, '2.6.15', 'qesap_release is forwarded to qesap_get_inventory';
};

subtest '[qesap_ansible_fetch_file] runs in the deployment venv' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_get_inventory => sub { return '/INVENTORY'; });
    $qesap->noop('_qesap_ansible_get_playbook');

    my $ret = qesap_ansible_fetch_file(provider => 'AZURE', host => 'hana[0]', remote_path => '/var/tmp/');

    is $ret, '/tmp/ansible_script_output/testout.txt', 'Returns the expected local path';
    ok((any { /source \/root\/exec_venv\/bin\/activate/ } @calls), 'Fetch runs in the venv next to the deployment folder');
};

subtest '[qesap_ansible_script_output_file] runs in the deployment venv' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_get_inventory => sub { return '/INVENTORY'; });
    $qesap->noop('_qesap_ansible_get_playbook');
    $qesap->redefine(qesap_ansible_fetch_file => sub { return '/tmp/ansible_script_output/testout.txt'; });

    qesap_ansible_script_output_file(provider => 'AZURE', cmd => 'uptime', host => 'hana[0]');

    ok((any { /source \/root\/exec_venv\/bin\/activate/ } @calls), 'Script output runs in the venv next to the deployment folder');
};


sub create_qesap_prepare_env_deployment_code_mocks {
    my ($calls) = @_;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @$calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @$calls, $_[0]; });
    $qesap->redefine(script_run => sub { push @$calls, $_[0]; return 0; });
    $qesap->redefine(_qesap_get_variables => sub { return {}; });
    $qesap->noop(qw(_qesap_create_folder_tree qesap_get_roles_code _qesap_pip_install _qesap_galaxy_install qesap_yaml_replace qesap_upload_logs));
    $qesap->redefine(qesap_get_terraform_dir => sub { return '/BRUCE/OCEAN'; });
    $qesap->redefine(qesap_execute => sub { return (0, 'ALL GOOD'); });
    $qesap->redefine(_qesap_get_paths => sub {
            return (
                deployment_dir => '/BRUCE',
                terraform_dir => '/BRUCE/OCEAN',
                roles_dir => '/BRUCE_ROLES',
                roles_dir_path => '/BRUCE_ROLES/roles',
            );
    });
    return $qesap;
}

subtest '[qesap_prepare_env] deployment code from default github' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*github.*com\/SUSE\/qe-sap-deployment.*\/BRUCE/ } @calls), 'Default repo cloned in /BRUCE');
};

subtest '[qesap_prepare_env] deployment code symlinks' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /ln.*-sfn.*aws.*ec2/ } @calls), 'Link AWS to EC2');
    ok((any { /ln.*-sfn.*gcp.*gce/ } @calls), 'Link GCP to GCE');
};

subtest '[qesap_prepare_env] deployment code from fork' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    set_var('QESAP_INSTALL_GITHUB_REPO', 'WHALE');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_GITHUB_REPO', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*https:\/\/WHALE.*/ } @calls), 'Clone from fork WHALE');
};

subtest '[qesap_prepare_env] deployment code from branch' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    set_var('QESAP_INSTALL_GITHUB_BRANCH', 'TED');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_GITHUB_BRANCH', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*--branch.*TED/ } @calls), 'Checkout expected branch');
};

subtest '[qesap_prepare_env] deployment code from a specific release' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    set_var('QESAP_INSTALL_VERSION', '2.6.14');
    # set to test that it is ignored
    set_var('QESAP_INSTALL_GITHUB_REPO', 'WHALE');
    # no cache folder for the requested version: the download must run
    $qesap->redefine(script_run => sub {
            push @calls, $_[0];
            return ($_[0] =~ /^test -d /) ? 1 : 0;
    });

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    set_var('QESAP_INSTALL_GITHUB_REPO', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v2\.6\.14\.tar\.gz.*-o \/tmp\/v2\.6\.14\.tar\.gz/ } @calls), 'Get release archive from github');
    ok((any { /tar.*-C \/BRUCE.*-xvf \/tmp\/v2\.6\.14\.tar\.gz --strip-components=1/ } @calls), 'Decompress the release archive');
};

subtest '[qesap_prepare_env] deployment code from the latest release' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    $qesap->redefine(script_output => sub { return "MYGITHUBREPO/tag/v1.0.0" });
    # no cache folder for the resolved version: the download must run
    $qesap->redefine(script_run => sub {
            push @calls, $_[0];
            return ($_[0] =~ /^test -d /) ? 1 : 0;
    });
    set_var('QESAP_INSTALL_VERSION', 'latest');
    # set to test that it is ignored
    set_var('QESAP_INSTALL_GITHUB_REPO', 'WHALE');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    set_var('QESAP_INSTALL_GITHUB_REPO', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v1.0.0\.tar\.gz.*-o \/tmp\/v1.0.0\.tar\.gz/ } @calls), 'Get latest release archive from github');
    ok((any { /tar.*-C \/BRUCE.*-xvf \/tmp\/v1.0.0\.tar\.gz --strip-components=1/ } @calls), 'Decompress the release archive');
};

subtest '[qesap_prepare_env] deployment code dies when latest tag cannot be parsed' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    $qesap->redefine(script_output => sub { return "MYGITHUBREPO/unexpected/url" });
    set_var('QESAP_INSTALL_VERSION', 'latest');

    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Failed to parse the latest version/, 'Dies when latest tag cannot be parsed';
    set_var('QESAP_INSTALL_VERSION', undef);
};

subtest '[qesap_prepare_env] non-numeric resolved version dies' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    # parses as a tag, but the captured version is not a numeric release
    $qesap->redefine(script_output => sub { return "MYGITHUBREPO/tag/v1.0." });
    set_var('QESAP_INSTALL_VERSION', 'latest');

    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Invalid QESAP_INSTALL_VERSION/,
      'Dies when the resolved latest version is not numeric';
    set_var('QESAP_INSTALL_VERSION', undef);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /git.*clone.*github.*com\/SUSE\/qe-sap-deployment/ } @calls), 'No git clone of the default branch');
    ok(!(any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive/ } @calls), 'No tarball download attempted');
};

subtest '[qesap_prepare_env] deployment code empties and recreates deployment_dir' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    $qesap->redefine(_qesap_get_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/CUSTOM_DEPLOY_DIR';
            $paths{terraform_dir} = '/CUSTOM_DEPLOY_DIR/OCEAN';
            return (%paths);
    });

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  -->  " . join("\n  -->  ", @calls));
    is $calls[0], 'rm -rf /CUSTOM_DEPLOY_DIR', 'Removes existing deployment_dir first';
    is $calls[1], 'mkdir -p /CUSTOM_DEPLOY_DIR', 'Recreates deployment_dir';
    is $calls[2], 'cd /CUSTOM_DEPLOY_DIR', 'Changes directory into deployment_dir';
};

subtest '[qesap_prepare_env] deployment code dies when deployment_dir is missing or empty' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    $qesap->redefine(_qesap_get_file_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => undef, qesap_conf_trgt => undef, qesap_conf_src => '/src');
    });
    $qesap->redefine(_qesap_get_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => undef);
    });
    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Missing mandatory deployment_dir/, 'Dies when deployment_dir is undef';

    $qesap->redefine(_qesap_get_file_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => '', qesap_conf_trgt => '/target', qesap_conf_src => '/src');
    });
    $qesap->redefine(_qesap_get_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => '');
    });
    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Missing mandatory deployment_dir/, 'Dies when deployment_dir is empty string';

    $qesap->redefine(_qesap_get_file_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => '   ', qesap_conf_trgt => '/target', qesap_conf_src => '/src');
    });
    $qesap->redefine(_qesap_get_paths => sub {
            return (terraform_dir => '/BRUCE/OCEAN', deployment_dir => '   ');
    });
    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Missing mandatory deployment_dir/, 'Dies when deployment_dir is whitespace';
};

subtest '[qesap_prepare_env] deployment code dies when deployment_dir is root directory' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    for my $dir ('/', '//', '///', '  ///  ') {
        $qesap->redefine(_qesap_get_file_paths => sub {
                return (terraform_dir => '/OCEAN', deployment_dir => $dir, qesap_conf_trgt => '/target', qesap_conf_src => '/src');
        });
        $qesap->redefine(_qesap_get_paths => sub {
                return (terraform_dir => '/OCEAN', deployment_dir => $dir);
        });
        throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/cannot be '\/' or '\/root'/, "Dies when deployment_dir is '$dir'";
    }
};

subtest '[qesap_prepare_env] deployment code dies when deployment_dir is /root' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_deployment_code_mocks(\@calls);
    for my $dir ('/root', '/root/', '/root///', '//root', '///root', '///root///', '  //root//  ') {
        $qesap->redefine(_qesap_get_file_paths => sub {
                return (terraform_dir => '/root/OCEAN', deployment_dir => $dir, qesap_conf_trgt => '/target', qesap_conf_src => '/src');
        });
        $qesap->redefine(_qesap_get_paths => sub {
                return (terraform_dir => '/root/OCEAN', deployment_dir => $dir);
        });
        throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/cannot be '\/' or '\/root'/, "Dies when deployment_dir is '$dir'";
    }
};

subtest '[qesap_cache_releases] bakes each version into the cache' => sub {
    my @calls;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(_qesap_cache_providers => sub { push @calls, "cache_providers $_[0]"; });
    # Respect the deployment_dir override passed by qesap_cache_releases
    $qesap->redefine(_qesap_get_paths => sub {
            my (%args) = @_;
            my $deploy = $args{deployment_dir} // '/BRUCE';
            (my $ver_dir = $deploy) =~ s{/qe-sap-deployment$}{};
            return (
                deployment_dir => $deploy,
                terraform_dir => $deploy . '/terraform',
                venv_dir => $ver_dir . '/exec_venv',
                roles_dir => '/BRUCE_ROLES',
                roles_dir_path => '/BRUCE_ROLES/roles',
            );
    });

    qesap_cache_releases('2.6.15', '2.7.0');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v2\.6\.15\.tar\.gz.*-o \/tmp\/v2\.6\.15\.tar\.gz/ } @calls), 'Get release archive for 2.6.15');
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v2\.7\.0\.tar\.gz.*-o \/tmp\/v2\.7\.0\.tar\.gz/ } @calls), 'Get release archive for 2.7.0');
    ok((any { /^rm -rf \/root\/qesap_cache\/2\.6\.15\/qe-sap-deployment$/ } @calls), 'First version baked under its cache folder');
    ok((any { /^rm -rf \/root\/qesap_cache\/2\.7\.0\/qe-sap-deployment$/ } @calls), 'Second version baked under its cache folder');
    ok((any { /^cache_providers 2\.6\.15$/ } @calls), 'Provider plugins cached for 2.6.15');
    ok((any { /^cache_providers 2\.7\.0$/ } @calls), 'Provider plugins cached for 2.7.0');
};

subtest '[qesap_cache_releases] rejects latest and non-numeric versions' => sub {
    throws_ok { qesap_cache_releases('latest') } qr/not a valid numeric release version/, 'Dies on latest';
    throws_ok { qesap_cache_releases('main') } qr/not a valid numeric release version/, 'Dies on branch name';
    throws_ok { qesap_cache_releases('v2.6.15') } qr/not a valid numeric release version/, 'Dies on version with v prefix';
};

subtest '[qesap_cache_releases] bakes venv per version' => sub {
    my @calls;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(script_run => sub {
            push @calls, $_[0];
            return 0;
    });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->noop('_qesap_cache_providers');
    $qesap->redefine(_qesap_get_paths => sub {
            my (%args) = @_;
            my $deploy = $args{deployment_dir} // '/BRUCE';
            (my $ver_dir = $deploy) =~ s{/qe-sap-deployment$}{};
            return (
                deployment_dir => $deploy,
                terraform_dir => $deploy . '/terraform',
                venv_dir => $ver_dir . '/exec_venv',
                roles_dir => '/BRUCE_ROLES',
                roles_dir_path => '/BRUCE_ROLES/roles',
            );
    });

    qesap_cache_releases('2.6.15');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /python3\.11 -m venv \/root\/qesap_cache\/2\.6\.15\/exec_venv/ } @calls), 'Creates venv at per-version path');
    ok((any { /source \/root\/qesap_cache\/2\.6\.15\/exec_venv\/bin\/activate/ } @calls), 'Activates per-version venv');
    ok((any { /pip3\.11 install.*-r \/root\/qesap_cache\/2\.6\.15\/qe-sap-deployment\/requirements\.txt/ } @calls), 'Installs pip requirements from cached code');
};

my $qesap_release_lock = <<'EOL';
# This file is maintained automatically by "tofu init".
# Manual edits may be lost in future updates.

provider "registry.opentofu.org/hashicorp/aws" {
  version     = "5.92.0"
  constraints = "~> 5.92.0"
  hashes = [
    "h1:RELEASEAWS=",
  ]
}

  provider "registry.opentofu.org/hashicorp/local" {
    version = "2.9.1"
    hashes = [
      "h1:RELEASELOCAL=",
    ]
  }

provider "registry.opentofu.org/hashicorp/null" {
  version     = "3.2.4"
  constraints = "~> 3.2.4"
  hashes = [
    "h1:RELEASENULL=",
  ]
}
EOL

my $qesap_terraform_lock = <<'EOL';
# This file is maintained automatically by "terraform init".
# Manual edits may be lost in future updates.

  provider "registry.terraform.io/hashicorp/aws" {
    version = "5.92.0"
    hashes = [
      "h1:TERRAFORMAWS=",
    ]
  }

provider "registry.terraform.io/hashicorp/local" {
  version = "2.9.1"
  hashes = [
    "h1:TERRAFORMLOCAL=",
  ]
}

provider "registry.terraform.io/hashicorp/null" {
  version = "3.2.4"
  hashes = [
    "h1:TERRAFORMNULL=",
  ]
}

  provider "registry.terraform.io/hashicorp/null" {
    version = "3.2.4"
    hashes = [
      "h1:DUPLICATENULL=",
    ]
  }
EOL

subtest '[qesap_cache_releases] caches provider plugins per version' => sub {
    my @calls;
    my %saved_tmp_files;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(script_output => sub {
            push @calls, $_[0];
            return ($_[0] =~ /_release\./) ? $qesap_release_lock : $qesap_terraform_lock;
    });
    $qesap->redefine(save_tmp_file => sub { $saved_tmp_files{$_[0]} = $_[1]; });
    $qesap->redefine(autoinst_url => sub { return 'http://10.0.2.2/tests'; });
    $qesap->redefine(upload_logs => sub { push @calls, "upload_logs $_[0]"; });
    # The code download and the venv bake have their own subtests.
    $qesap->noop(qw(_qesap_get_deployment_code _qesap_pip_install));

    qesap_cache_releases('2.6.15');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /^mkdir -p \/root\/qesap_cache\/2\.6\.15\/plugin-cache$/ } @calls), 'Plugin cache folder created');

    foreach my $provider (qw(aws azure gcp)) {
        my $prov_dir = "/root/qesap_cache/2.6.15/qe-sap-deployment/terraform/$provider";
        my $tf_init = qr/cd \Q$prov_dir\E && TF_PLUGIN_CACHE_DIR=\/root\/qesap_cache\/2\.6\.15\/plugin-cache terraform init -backend=false -no-color/;
        my $tofu_init = qr/cd \Q$prov_dir\E && TF_PLUGIN_CACHE_DIR=\/root\/qesap_cache\/2\.6\.15\/plugin-cache tofu init -backend=false -no-color/;
        ok((any { /$tf_init/ } @calls), "terraform init run in $provider");
        ok((any { /$tofu_init/ } @calls), "tofu init run in $provider");
        ok((any { /^cp \Q$prov_dir\E\/\.terraform\.lock\.hcl \/tmp\/qesap_cache_2\.6\.15_${provider}_release\.lock\.hcl$/ } @calls),
            "Release lock saved for $provider");
        ok((any { /^cp \/tmp\/qesap_cache_2\.6\.15_${provider}_release\.lock\.hcl \Q$prov_dir\E\/\.terraform\.lock\.hcl$/ } @calls),
            "Release lock restored before tofu init for $provider");
        is(scalar(grep { /^rm -rf \Q$prov_dir\E\/\.terraform$/ } @calls), 2, ".terraform removed before tofu init and at the end for $provider");

        my $merged_file = "qesap_cache_2.6.15_${provider}_merged.lock.hcl";
        ok(exists $saved_tmp_files{$merged_file}, "Merged lock file saved via save_tmp_file for $provider");
        if (my $content = $saved_tmp_files{$merged_file}) {
            is(scalar(() = $content =~ /provider "/g), 6, "Merged lock file keeps all six provider blocks for $provider");
            ok(index($content, 'registry.opentofu.org/hashicorp/aws') < index($content, 'registry.terraform.io/hashicorp/aws'),
                "Release blocks come first in the merged lock file for $provider");
            foreach my $hash (qw(h1:RELEASEAWS= h1:RELEASELOCAL= h1:RELEASENULL= h1:TERRAFORMAWS= h1:TERRAFORMLOCAL= h1:TERRAFORMNULL=)) {
                ok($content =~ /\Q$hash\E/, "Every provider block hash survives the merge for $provider ($hash)");
            }
            ok($content !~ /h1:DUPLICATENULL=/, "Indented duplicate provider block dropped for $provider");
        }
        ok((any { /^curl -fL "http:\/\/10\.0\.2\.2\/tests\/files\/$merged_file" -o "\Q$prov_dir\E\/\.terraform\.lock\.hcl"$/ } @calls),
            "Merged lock file downloaded via curl for $provider");
    }

    my $pos = sub {
        my ($re) = @_;
        my $i = 0;
        foreach (@calls) {
            return $i if m{$re};
            $i++;
        }
        return -1;
    };
    my $init_pos = sub {
        my ($provider, $runner) = @_;
        my $dir = quotemeta("/root/qesap_cache/2.6.15/qe-sap-deployment/terraform/$provider");
        return $pos->(qr/cd $dir && TF_PLUGIN_CACHE_DIR=.*$runner init/);
    };
    ok($init_pos->('aws', 'terraform') < $init_pos->('aws', 'tofu'), 'terraform init before tofu init in aws');
    ok($init_pos->('aws', 'tofu') < $init_pos->('azure', 'terraform'), 'aws fully baked before azure starts');
    ok($init_pos->('azure', 'terraform') < $init_pos->('azure', 'tofu'), 'terraform init before tofu init in azure');
    ok($init_pos->('gcp', 'terraform') < $init_pos->('gcp', 'tofu'), 'terraform init before tofu init in gcp');

    is(scalar(grep { /^upload_logs \/tmp\/qesap_cache_2\.6\.15_\w+_init\.log$/ } @calls), 3, 'Init log uploaded per provider dir');
    ok((any { /^test -d \/root\/qesap_cache\/2\.6\.15\/plugin-cache\/registry\.terraform\.io$/ } @calls), 'Sanity check on the registry.terraform.io subtree');
    ok((any { /^test -d \/root\/qesap_cache\/2\.6\.15\/plugin-cache\/registry\.opentofu\.org$/ } @calls), 'Sanity check on the registry.opentofu.org subtree');
    ok($pos->(qr/^test -d \/root\/qesap_cache\/2\.6\.15\/plugin-cache\/registry\.opentofu\.org$/) > $init_pos->('gcp', 'tofu'),
        'Sanity checks run after the last bake');
};

subtest '[qesap_cache_releases] dies when a lock file has no provider block' => sub {
    my @calls;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    # The release lock comes back empty: the merge must die instead of baking
    # a silently incomplete lock file.
    $qesap->redefine(script_output => sub {
            push @calls, $_[0];
            return ($_[0] =~ /_release\./) ? '' : $qesap_terraform_lock;
    });
    $qesap->redefine(save_tmp_file => sub { });
    $qesap->redefine(autoinst_url => sub { return 'http://10.0.2.2/tests'; });
    $qesap->redefine(upload_logs => sub { push @calls, "upload_logs $_[0]"; });
    $qesap->noop(qw(_qesap_get_deployment_code _qesap_pip_install));

    throws_ok { qesap_cache_releases('2.6.15') } qr/no provider blocks found in release lock file of aws/, 'Dies on a release lock without provider blocks';
    ok(!(any { /^curl -fL.*merged\.lock\.hcl/ } @calls), 'No merged lock file written after the failure');
};

subtest '[qesap_get_roles_code] from default github' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(_qesap_roles_paths => sub {
            return (roles_dir => '/BRUCE', roles_dir_path => '/BRUCE/roles');
    });

    qesap_get_roles_code();

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*github.*com\/sap-linuxlab\/community\.sles-for-sap.*BRUCE/ } @calls), 'Git clone of sap-linuxlab/community.sles-for-sap is ok.');
};

subtest '[qesap_get_roles_code] from fork' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(_qesap_roles_paths => sub {
            return (roles_dir => '/BRUCE', roles_dir_path => '/BRUCE/roles');
    });
    set_var('QESAP_ROLES_INSTALL_GITHUB_REPO', 'WHALE');

    qesap_get_roles_code();

    set_var('QESAP_ROLES_INSTALL_GITHUB_REPO', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*https:\/\/WHALE.*/ } @calls), 'Clone from fork WHALE');
};

subtest '[qesap_get_roles_code] from branch' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(_qesap_roles_paths => sub {
            return (roles_dir => '/BRUCE', roles_dir_path => '/BRUCE/roles');
    });
    set_var('QESAP_ROLES_INSTALL_GITHUB_BRANCH', 'TED');

    qesap_get_roles_code();

    set_var('QESAP_ROLES_INSTALL_GITHUB_BRANCH', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /git.*clone.*--branch.*TED/ } @calls), 'Checkout expected branch');
};

subtest '[qesap_execute] simple call integrate _qesap_venv_cmd_exec' => sub {
    # Call qesap_execute without to mock _qesap_venv_cmd_exec
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @logs = ();
    my $expected_res = 0;
    my $cmd = 'GILL';

    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { push @logs, $_[0]; note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{venv_dir} = '/BRUCE_VENV';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths);
    });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return $expected_res; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return $expected_res; });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });
    # needed within the _qesap_venv_cmd_exec as activating the vevn
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0] });

    my @res = qesap_execute(cmd => $cmd, logname => 'WALLABY_STREET');

    note("qesap_execute res[0]: $res[0]  res[1]: $res[1]");
    note("\n  -->  " . join("\n  -->  ", @calls));
    # command composition
    ok((any { /.*qesap\.py.*-c.*-b.*$cmd\s+/ } @calls), 'qesap.py cmd composition is fine');
    ok((any { /.*qesap\.py.*tee.*\/tmp\/WALLABY_STREET/ } @calls), 'qesap.py log redirection is fine');

    # venv activate/deactivate
    ok((any { /source \/BRUCE_VENV\/bin\/activate/ } @calls), 'virtual environment from paths is activated');
    ok((any { /.*deactivate/ } @calls), 'virtual environment deactivated');

    ok $res[0] == $expected_res;
};

subtest '[qesap_execute] simplest call' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @logs = ();
    my $expected_res = 0;
    my $cmd = 'GILL';
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { push @logs, $_[0]; note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return $expected_res; });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths); });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    my @res = qesap_execute(cmd => $cmd, logname => 'WALLABY_STREET');

    note("qesap_execute res[0]: $res[0]  res[1]: $res[1]");
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /.*qesap\.py.*-c.*-b.*$cmd\s+/ } @calls), 'qesap.py cmd composition is fine');
    ok(($res[0] == $expected_res), 'The function return what is internally returned by the command call');
};

subtest '[qesap_execute] invalid timeout' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my $cmd = 'GILL';
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{venv_dir} = '/BRUCE_VENV';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths);
    });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    dies_ok { qesap_execute(cmd => $cmd, logname => 'WALLABY_STREET', timeout => 0) } "Call qesap_exec with timeout 0 is invalid";
    note("\n  -->  " . join("\n  -->  ", @calls));

    @calls = ();
    dies_ok { qesap_execute(cmd => $cmd, logname => 'WALLABY_STREET', timeout => -1234) } "Call qesap_exec with negative timeout is invalid";
    note("\n  -->  " . join("\n  -->  ", @calls));
};

subtest '[qesap_execute] cmd_options' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @logs = ();
    my $expected_res = 0;
    my $cmd = 'GILL';
    my $cmd_options = '--tankgang';
    my $expected_log_name = 'qesap_exec_' . $cmd . '__tankgang.log.txt';
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { push @logs, $_[0]; note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return $expected_res;
    });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths);
    });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    my @res = qesap_execute(cmd => $cmd, cmd_options => $cmd_options, logname => 'WALLABY_STREET');

    note("qesap_execute res[0]: $res[0]  res[1]: $res[1]");
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /.*$cmd\s+$cmd_options.*/ } @calls), 'cmd_options result in proper qesap-py command composition');
};

# The mocks are removed when the returned object goes out of scope:
# callers have to keep it in a variable, even if they do not use it.
# The paths are not mocked: they are derived from QESAP_INSTALL_VERSION as in a real job.
# probe results are script_run return codes: 0 means that the folder exists.
sub create_qesap_execute_plugin_cache_mocks {
    my ($calls, %probe) = @_;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->noop('qesap_upload_logs');
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @{$calls}, $args{cmd};
            return 0;
    });
    $qesap->redefine(script_run => sub {
            push @{$calls}, $_[0];
            return ($_[0] =~ /plugin-cache/) ? $probe{plugin_cache} : $probe{code};
    });
    $qesap->redefine(script_output => sub { push @{$calls}, $_[0]; return ""; });
    return $qesap;
}

subtest '[qesap_execute] terraform uses the plugin cache of a cache hit' => sub {
    my @calls;
    my $qesap = create_qesap_execute_plugin_cache_mocks(\@calls, code => 0, plugin_cache => 0);
    set_var('QESAP_INSTALL_VERSION', '2.6.17');

    qesap_execute(cmd => 'terraform', logname => 'WALLABY_STREET');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /^test -d '\/root\/qesap_cache\/2\.6\.17\/plugin-cache'$/ } @calls), 'Plugin cache folder of the release probed');
    # The variable travels through 'env': script_retry() wraps the command in the
    # timeout utility, which cannot exec a bare VAR=value prefix.
    ok((any { /^env TF_PLUGIN_CACHE_DIR=\/root\/qesap_cache\/2\.6\.17\/plugin-cache .*\/root\/qesap_cache\/2\.6\.17\/qe-sap-deployment\/scripts\/qesap\/qesap\.py.* terraform/ } @calls),
        'TF_PLUGIN_CACHE_DIR set only for the qesap.py command, via env');
};

subtest '[qesap_execute] terraform on a cache hit without plugin cache folder is unchanged' => sub {
    my @calls;
    my $qesap = create_qesap_execute_plugin_cache_mocks(\@calls, code => 0, plugin_cache => 1);
    set_var('QESAP_INSTALL_VERSION', '2.6.17');

    qesap_execute(cmd => 'terraform', logname => 'WALLABY_STREET');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /^test -d '\/root\/qesap_cache\/2\.6\.17\/plugin-cache'$/ } @calls), 'Plugin cache folder of the release probed');
    ok(!(any { /TF_PLUGIN_CACHE_DIR/ } @calls), 'TF_PLUGIN_CACHE_DIR not set');
    ok((any { /^\S*python\S* \/root\/qesap_cache\/2\.6\.17\/qe-sap-deployment\/scripts\/qesap\/qesap\.py.* terraform/ } @calls), 'qesap.py command not prefixed');
};

subtest '[qesap_execute] terraform on a cache miss does not use a plugin cache' => sub {
    my @calls;
    my $qesap = create_qesap_execute_plugin_cache_mocks(\@calls, code => 1, plugin_cache => 1);
    set_var('QESAP_INSTALL_VERSION', '2.6.17');

    qesap_execute(cmd => 'terraform', logname => 'WALLABY_STREET');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /^test -d '\/root\/plugin-cache'$/ } @calls), 'Plugin cache folder derived from the default deployment folder');
    ok(!(any { /TF_PLUGIN_CACHE_DIR/ } @calls), 'TF_PLUGIN_CACHE_DIR not set');
    ok((any { /^\S*python\S* \/root\/qe-sap-deployment\/scripts\/qesap\/qesap\.py.* terraform/ } @calls), 'qesap.py command from the default deployment folder, not prefixed');
};

subtest '[qesap_execute] terraform without QESAP_INSTALL_VERSION does not use a plugin cache' => sub {
    my @calls;
    my $qesap = create_qesap_execute_plugin_cache_mocks(\@calls, code => 0, plugin_cache => 1);

    qesap_execute(cmd => 'terraform', logname => 'WALLABY_STREET');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /\/root\/qesap_cache/ } @calls), 'The cache is never looked at');
    ok(!(any { /TF_PLUGIN_CACHE_DIR/ } @calls), 'TF_PLUGIN_CACHE_DIR not set');
};

subtest '[qesap_execute] commands other than terraform never use the plugin cache' => sub {
    foreach my $cmd (qw(configure ansible)) {
        my @calls;
        my $qesap = create_qesap_execute_plugin_cache_mocks(\@calls, code => 0, plugin_cache => 0);
        set_var('QESAP_INSTALL_VERSION', '2.6.17');

        qesap_execute(cmd => $cmd, logname => 'WALLABY_STREET');

        set_var('QESAP_INSTALL_VERSION', undef);
        note("\n  -->  " . join("\n  -->  ", @calls));
        ok(!(any { /plugin-cache/ } @calls), "$cmd: plugin cache never probed");
        ok(!(any { /TF_PLUGIN_CACHE_DIR/ } @calls), "$cmd: TF_PLUGIN_CACHE_DIR not set");
    }
};

subtest '[qesap_execute] failure' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @logs = ();
    my $expected_res = 1;
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { push @logs, $_[0]; note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return $expected_res;
    });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths);
    });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    my @res = qesap_execute(cmd => 'GILL', logname => 'WALLABY_STREET');

    note("\n  -->  " . join("\n  -->  ", @calls));
    note("qesap_execute res[0]: $res[0]  res[1]: $res[1]");
    ok $res[0] == $expected_res, 'result part of the return array is 1 when script_run fails';
};

subtest '[qesap_execute] check_logs' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @logs = ();
    my $expected_res = 1;
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(upload_logs => sub { push @logs, $_[0]; note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return $expected_res;
    });
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{deployment_dir} = '/BRUCE';
            $paths{qesap_conf_trgt} = '/BRUCE/MARIANATRENCH';
            return (%paths);
    });
    $qesap->redefine(enter_cmd => sub {
            push @calls, $_[0]; });
    $qesap->redefine(script_output => sub {
            push @calls, $_[0];
            return <<END
        terraform.init.log.txt
        terraform.apply.log.txt
END
              ; });

    my @res = qesap_execute(cmd => 'GILL', logname => 'WALLABY_STREET');

    note("qesap_execute res[0]: $res[0]  res[1]: $res[1]");
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok $res[1] =~ /\/WALLABY_STREET/, "File pattern '$res[1]' is okay";
    ok((any { /terraform.init.log.txt/ } @logs), 'terraform.init.log.txt in the list of uploaded logs');
};

subtest '[qesap_terraform_conditional_retry] pass at first' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;

    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    my @return_list = ();
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            my @results = (0, 'some_log_name');
            return @results; });

    my @res = qesap_terraform_conditional_retry(
        error_list => ['AERIS'],
        logname => 'WALLABY_STREET',
        retries => 5);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok $res[0] == 0, "Check that the rc of the result $res[0] is 0";
    ok scalar @calls == 1, "Exactly '" . scalar @calls . "' as expected 1 retry";
};

subtest '[qesap_terraform_conditional_retry] retry after fail with expected error message' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;

    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_cluster_logs => sub { return 1; });
    my @return_list = ();
    # Reverse order than used in the execution,
    # so it simulate 2 consecutive fails and a PASS at 3rd attempt.
    push @return_list, 0;
    push @return_list, 1;
    push @return_list, 1;
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            my $cmd = $args{cmd};
            $cmd .= " $args{cmd_options}" if $args{cmd_options};
            push @calls, $cmd;
            my @results = (pop @return_list, 0);
            return @results; });
    # Simulate qesap_execute always having 'AERIS' in the log
    $qesap->redefine(_qesap_file_find_strings => sub { return 1; });
    #    $qesap->redefine(get_required_var => sub { return ''; });

    my @res = qesap_terraform_conditional_retry(
        error_list => ['AERIS'],
        logname => 'WALLABY_STREET',
        retries => 5);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok $res[0] == 0, "Check that the rc of the result $res[0] is 0";
    ok scalar @calls == 3, "Exactly '" . scalar @calls . "' as expected 3 retry";
};

subtest '[qesap_terraform_conditional_retry] retry with destroy terraform' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @return_list = (0, 0, 1, 0, 1);
    # Simulate sequence of return codes for qesap_execute,
    # and because the pop function is used, they are retrieved in reverse order: from right to left.
    # This sequence is simulating:
    # 1. terraform apply fails with 1
    # 2. terraform destroy, as part of the RETRY procedure, is passing
    # 3. retry terraform apply fails with 1
    # 4. re-retry terraform destroy fails with 1
    # 5. re-retry terraform apply PASS

    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            my $cmd = $args{cmd};
            $cmd .= " $args{cmd_options}" if $args{cmd_options};
            push @calls, $cmd;
            my @results = (pop @return_list, 0);
            return @results; });

    $qesap->redefine(_qesap_file_find_strings => sub { return 1; });

    my @res = qesap_terraform_conditional_retry(
        error_list => ['AERIS'],
        logname => 'FOO',
        retries => 2,
        destroy => 1);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    my @terraform_destroy = grep { $_ eq 'terraform -d' } @calls;
    ok scalar @terraform_destroy == 2, "Terraform destroy as expected 2 retry";
    ok $res[0] == 0, "Check that the rc of the result $res[0] is 0";
};

subtest '[qesap_terraform_conditional_retry] retry with destroy terraform and fail during destruction' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @return_list = (42, 1);

    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            my $cmd = $args{cmd_options} ? $args{cmd} . " " . $args{cmd_options} : $args{cmd};
            push @calls, $cmd;
            my @results = (pop @return_list, 0);
            return @results; });

    $qesap->redefine(_qesap_file_find_strings => sub { return 1; });

    my @res = qesap_terraform_conditional_retry(
        error_list => ['AERIS'],
        logname => 'FOO',
        retries => 2,
        destroy => 1);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    my @terraform_destroy = grep { $_ eq 'terraform -d' } @calls;
    ok scalar @terraform_destroy == 1, "Terraform destroy as expected 1 retry";
    ok $res[0] == 42, "Check that the rc of the result $res[0] is 42";
};

subtest '[qesap_terraform_conditional_retry] dies if expected error message is not found' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    my @calls;
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return (1, 'log');
    });
    # Simulate that 'AERIS' is not in the log, ever
    $qesap->redefine(_qesap_file_find_strings => sub { return 0; });

    my @res = qesap_terraform_conditional_retry(
        logname => 'WALLABY_STREET',
        error_list => ['AERIS'],
        retries => 5);
    # No retry if 'AERIS' is not in the log
    ok scalar @calls == 1, "Exactly '" . scalar @calls . "' as expected 1 retry";
    ok $res[0] == 1, "Check that the rc of the result $res[0] is 1";
};

subtest '[qesap_terraform_conditional_retry] test _qesap_file_find_strings' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;

    $qesap->redefine(record_info => sub {
            note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_cluster_logs => sub { return 1; });
    my @return_list = ();
    # Reverse order than used in the execution,
    # so it simulate 2 consecutive fails and a PASS at 3rd attempt.
    push @return_list, 0;
    push @return_list, 1;
    push @return_list, 1;
    $qesap->redefine(qesap_execute => sub {
            my (%args) = @_;
            my $cmd = $args{cmd};
            $cmd .= " $args{cmd_options}" if $args{cmd_options};
            push @calls, $cmd;
            my @results = (pop @return_list, 'SHARK.log');
            return @results; });
    # internally the function is using grep to search for a set of specific
    # error strings. Here is an example of grep result.
    #      'ERROR    OUTPUT:              "msg": "Timed out waiting for last boot time check (timeout=600)",';

    # The mock will return, within the function under test,
    # the result of the grep. grep return 0 in case of string match
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    my @res = qesap_terraform_conditional_retry(
        error_list => ['AERIS'],
        logname => 'WALLABY_STREET',
        retries => 5);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok $res[0] == 0, "Check that the rc of the result $res[0] is 0";
};

subtest '[qesap_get_nodes_number]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my $str = <<END;
all:
  children:
    hana:
      hosts:
        vmhana01:
          ansible_host: 1.2.3.4
          ansible_python_interpreter: /usr/bin/python3
        vmhana02:
          ansible_host: 1.2.3.5
          ansible_python_interpreter: /usr/bin/python3

    iscsi:
      hosts:
        vmiscsi01:
          ansible_host: 1.2.3.6
          ansible_python_interpreter: /usr/bin/python3

  hosts: null
END
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return $str; });
    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });

    my $res = qesap_get_nodes_number(provider => 'NEMO');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    is $res, 3, 'Number of agents like expected';
    like $calls[0], qr/cat.*\/CRUSH/;
};

subtest '[qesap_remote_hana_public_ips]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    $qesap->redefine(qesap_get_terraform_dir => sub { return '/path/to/qesap/terraform/dir'; });
    $qesap->redefine(script_output => sub { return '{"hana_public_ip":{"value":["10.0.1.1","10.0.1.2"]}}'; });

    my @ips = qesap_remote_hana_public_ips();

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  IP-->  " . join("\n  IP-->  ", @ips));
    ok((any { /^10.0.1.1$/ } @ips), 'IP 1 matches');
    ok((any { /^10.0.1.2$/ } @ips), 'IP 2 matches');
};

subtest '[qesap_wait_for_ssh]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    my $duration = qesap_wait_for_ssh(host => '1.2.3.4');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { /nc.*1\.2\.3\.4.*22/ } @calls), 'nc command properly composed with host and default port 22');
    ok($duration != -1, 'If pass does not return -1');
};

subtest '[qesap_wait_for_ssh] custom port' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    my $duration = qesap_wait_for_ssh(host => '1.2.3.4', port => 1234);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { /nc.*1\.2\.3\.4.*1234/ } @calls), 'nc command properly composed with custom port 1234');
};

subtest '[qesap_wait_for_ssh] some failures' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @return_list = ();
    push @return_list, 0;
    push @return_list, 1;
    push @return_list, 1;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return pop @return_list; });

    my $duration = qesap_wait_for_ssh(host => '1.2.3.4');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok(scalar @calls == 3, 'nc called 3 times as it fails the first two');
    ok($duration != -1, 'If pass does not return -1');
};

subtest '[qesap_wait_for_ssh] timeout' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @return_list = ();
    # each loop sleep 5, and we call the function with a timeout of 1sec.
    # So only one loop is expected before to reach the timeout
    push @return_list, 1;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return pop @return_list; });

    my $duration = qesap_wait_for_ssh(host => '1.2.3.4', timeout => 1);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok($duration == -1, 'If fails it returns -1');
};

subtest '[qesap_cluster_logs] log collection runs in the deployment venv' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @exec_calls;

    # _qesap_ansible_collect_logs() and _qesap_get_paths() are not mocked: the venv
    # has to come from the deployment folder on its own. A missing venv argument
    # shows up in the assertions below instead of dying inside the real
    # _qesap_venv_cmd_exec().
    $qesap->redefine(qesap_get_inventory => sub { return '/BERMUDAS/TRIANGLE'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(script_run => sub { return 0; });
    $qesap->noop('_qesap_ansible_get_playbook');
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @exec_calls, {%args};
            return 0; });
    $qesap->noop('_qesap_fetch_and_upload');
    $qesap->redefine(qesap_upload_crm_report => sub { return 0; });
    $qesap->redefine(qesap_save_y2logs => sub { return 0; });
    $qesap->redefine(qesap_az_diagnostic_log => sub { return (); });
    $qesap->noop('qesap_upload_logs');

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');

    # Deployment code outside the cache: the venv sits next to the deployment folder
    set_var('QESAP_INSTALL_VERSION', undef);
    qesap_cluster_logs();

    my @collect_calls = grep { ($_->{cmd} // '') =~ /collect(_hana)?_logs\.yaml/ } @exec_calls;
    my @reach_calls = grep { ($_->{cmd} // '') =~ /-m ping/ } @exec_calls;
    is_deeply([map { $_->{venv} } @collect_calls], ['/root/exec_venv', '/root/exec_venv'],
        'log collection uses the venv next to the deployment folder');
    is_deeply([map { $_->{venv} } @reach_calls], ['/root/exec_venv'],
        'reachability check uses the venv next to the deployment folder');

    # Cache hit: the venv is the one baked into the cached release
    @exec_calls = ();
    set_var('QESAP_INSTALL_VERSION', '2.6.15');
    qesap_cluster_logs();
    set_var('QESAP_INSTALL_VERSION', undef);
    set_var('PUBLIC_CLOUD_PROVIDER', undef);

    @collect_calls = grep { ($_->{cmd} // '') =~ /collect(_hana)?_logs\.yaml/ } @exec_calls;
    is_deeply([map { $_->{venv} } @collect_calls],
        [map { '/root/qesap_cache/2.6.15/exec_venv' } 1 .. 2],
        'log collection uses the venv baked in the cache');
};

subtest '[qesap_cluster_logs] collects two tarballs from all the HANA hosts' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @exec_calls;
    my @fetch_calls;
    my @upload_calls;
    my @crm_report_calls;

    $qesap->redefine(qesap_get_inventory => sub { return '/BERMUDAS/TRIANGLE'; });
    $qesap->redefine(script_run => sub { return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('_qesap_ansible_get_playbook');
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @exec_calls, $args{cmd};
            return 0; });
    $qesap->redefine(qesap_ansible_fetch_file => sub {
            my (%args) = @_;
            push @fetch_calls, "$args{host} $args{file}";
            return; });
    $qesap->redefine(script_output => sub { my $files = $_[0] =~ s/^ls (\S+).*/$1/r; return join("\n", map { $files =~ s/\*/vmhana0$_/r } 1 .. 2); });
    $qesap->redefine(upload_logs => sub { push @upload_calls, $_[0]; return; });
    $qesap->redefine(qesap_upload_crm_report => sub {
            my (%args) = @_;
            push @crm_report_calls, $args{host};
            return 0; });
    $qesap->redefine(qesap_save_y2logs => sub { return 0; });
    $qesap->redefine(qesap_az_diagnostic_log => sub { return (); });
    $qesap->noop('qesap_upload_logs');

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    qesap_cluster_logs();
    set_var('PUBLIC_CLOUD_PROVIDER', undef);

    my @cluster_playbooks = grep { /collect_logs\.yaml/ } @exec_calls;
    my @hana_playbooks = grep { /collect_hana_logs\.yaml/ } @exec_calls;
    note("\n  PLAYBOOK-->  " . join("\n  PLAYBOOK-->  ", @cluster_playbooks));
    note("\n  HANA_PLAYBOOK-->  " . join("\n  HANA_PLAYBOOK-->  ", @hana_playbooks));
    note("\n  FETCH-->  " . join("\n  FETCH-->  ", @fetch_calls));
    note("\n  UPLOAD-->  " . join("\n  UPLOAD-->  ", @upload_calls));

    is(scalar @cluster_playbooks, 1, 'one cluster log collection playbook run for all the hosts');
    is(scalar @hana_playbooks, 1, 'one HANA log collection playbook run for all the hosts');
    my $tarball = qr/\{\{ inventory_hostname \}\}/;
    like($cluster_playbooks[0], qr/-l hana .*$tarball-qesap_logs\.tar\.gz/, 'playbook call uses the HANA group and the expected tarball name');
    like($hana_playbooks[0], qr/-l hana .*$tarball-hana_logs\.tar\.gz/, 'HANA playbook call uses the HANA group and the expected tarball name');

    # The remote commands are JSON encoded in the ansible-playbook -e argument
    ok((any { /zypper\.log/ } @cluster_playbooks), 'zypper.log is collected');
    ok((any { /rpm -qa/ } @cluster_playbooks), 'rpm -qa is collected');
    ok((any { /cloud-init\.log/ } @cluster_playbooks), 'provider specific cloud-init.log is collected');
    ok((none { /lsblk/ } @cluster_playbooks), 'lsblk is not collected');
    ok((none { /lsscsi/ } @cluster_playbooks), 'lsscsi is not collected');
    ok((none { /cloudregister/ } @cluster_playbooks), 'cloudregister is not collected');
    ok((none { /"cmd":"[^"]*>/ } @cluster_playbooks), 'collected commands do not redirect their output');

    # The HANA playbook has its commands hardcoded in the YAML, so its
    # -e payload must stay free of a logs list: a long -e payload overflows
    # the SUT serial console screen buffer.
    ok((none { /"logs"/ } @hana_playbooks), 'HANA playbook call carries no logs extra variable');
    ok(all { length($_) < 1000 } @hana_playbooks, 'HANA playbook calls stay short enough for the serial console');

    is_deeply(\@fetch_calls,
        ['hana {{ inventory_hostname }}-qesap_logs.tar.gz', 'hana {{ inventory_hostname }}-hana_logs.tar.gz'],
        'both tarballs fetched once from all the hosts');
    is_deeply(\@upload_calls,
        [map { my $bundle = $_; map { "/tmp/ansible_script_output/vmhana0$_-$bundle.tar.gz" } 1 .. 2 } ('qesap_logs', 'hana_logs')],
        'both tarballs of each host uploaded');
    is_deeply(\@crm_report_calls, ['hana'], 'crm report collected once from all the hosts');
};

subtest '[qesap_cluster_logs] collection goes on when a host is unreachable' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $cluster_collected = 0;
    my $crm_report_called = 0;

    $qesap->redefine(qesap_get_inventory => sub { return '/BERMUDAS/TRIANGLE'; });
    $qesap->redefine(script_run => sub { return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_venv_cmd_exec => sub { return 1; });
    $qesap->redefine(_qesap_cluster_configured => sub { return 1; });
    $qesap->redefine(_qesap_ansible_collect_logs => sub { $cluster_collected = 1; return 'BOUBLE'; });
    $qesap->redefine(qesap_upload_crm_report => sub { $crm_report_called = 1; return 0; });
    $qesap->redefine(qesap_save_y2logs => sub { return 0; });

    set_var('PUBLIC_CLOUD_PROVIDER', 'NEMO');
    qesap_cluster_logs();
    set_var('PUBLIC_CLOUD_PROVIDER', undef);

    ok($cluster_collected, 'Log collection was called for the other hosts');
    ok($crm_report_called, 'CRM report was called for the other hosts');
};

subtest '[qesap_cluster_logs] crm report only with a cluster configuration on the hosts' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @collect_calls;
    my @ansible_cmds;
    my $crm_report_called;
    my $cluster_check_ret;

    $qesap->redefine(qesap_get_inventory => sub { return '/BERMUDAS/TRIANGLE'; });
    $qesap->redefine(script_run => sub { return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_host_is_reachable => sub { return 1; });
    $qesap->redefine(_qesap_ansible_collect_logs => sub { my (%args) = @_; push @collect_calls, "$args{host} $args{bundle}"; return 'BOUBLE'; });
    $qesap->noop('upload_logs');
    $qesap->redefine(qesap_ansible_cmd => sub { my (%args) = @_; push @ansible_cmds, {%args}; return $cluster_check_ret; });
    $qesap->redefine(qesap_upload_crm_report => sub { $crm_report_called = 1; return 0; });
    $qesap->redefine(qesap_save_y2logs => sub { return 0; });

    # Ansible exit code of the cluster check:
    # 0 all hosts have it, 2 a reachable host has not, 4 some hosts unreachable,
    # 1 Ansible error (for example no host in the pattern)
    my %expected = (0 => 1, 1 => 0, 2 => 0, 4 => 1);
    set_var('PUBLIC_CLOUD_PROVIDER', 'NEMO');
    foreach my $ret (sort keys %expected) {
        @collect_calls = ();
        @ansible_cmds = ();
        $crm_report_called = 0;
        $cluster_check_ret = $ret;
        qesap_cluster_logs();
        is_deeply(\@collect_calls,
            ['hana qesap_logs', 'hana hana_logs'],
            "cluster check exit code $ret: both bundles are collected");
        is($crm_report_called, $expected{$ret},
            "cluster check exit code $ret: crm report " . ($expected{$ret} ? 'collected' : 'skipped'));
        like($ansible_cmds[0]{cmd}, qr/corosync\.conf/, "cluster check exit code $ret: the check looks for the cluster configuration");
        is($ansible_cmds[0]{filter}, '"hana"', "cluster check exit code $ret: the check runs on all the HANA hosts");
        ok($ansible_cmds[0]{failok}, "cluster check exit code $ret: the check does not die");
    }
    set_var('PUBLIC_CLOUD_PROVIDER', undef);
};

subtest '[qesap_failure_log_collection] stops the terminal and collects the logs' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @type_string_calls;
    my $cluster_logs_called;
    my $upload_logs_called;

    $qesap->redefine(type_string => sub { push @type_string_calls, [@_]; return; });
    $qesap->redefine(qesap_cluster_logs => sub { $cluster_logs_called = 1; return; });
    $qesap->redefine(qesap_upload_logs => sub { $upload_logs_called = 1; return; });

    qesap_failure_log_collection();

    is_deeply(\@type_string_calls, [['', 'terminate_with', 'ETX']],
        'a command still running on the serial terminal is stopped');
    ok($cluster_logs_called, 'the cluster logs are collected');
    ok($upload_logs_called, 'the local logs are uploaded');
};

subtest '[_qesap_fetch_and_upload]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my %fetch;
    my @uploads;
    my $local = '/tmp/ansible_script_output';

    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(qesap_ansible_fetch_file => sub { %fetch = @_; push @calls, 'FETCH'; return; });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return "$local/vmhana01-REEF.tar  $local/vmhana02-REEF.tar\n$local/vmhana03-REEF.tar"; });
    $qesap->redefine(upload_logs => sub { push @uploads, $_[0]; return; });

    dies_ok { sles4sap::qesap::qesapdeployment::_qesap_fetch_and_upload(provider => 'SAND', host => 'SALT') } 'Die without file';
    my @res = sles4sap::qesap::qesapdeployment::_qesap_fetch_and_upload(
        provider => 'SAND', host => 'SALT', remote_path => '/SEA/', file => '{{ inventory_hostname }}-REEF.tar');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    is_deeply(\@calls, ["rm -f $local/*-REEF.tar", 'FETCH', "ls $local/*-REEF.tar 2>/dev/null"],
        'local files of a previous collection are removed before the fetch');
    is($fetch{file}, '{{ inventory_hostname }}-REEF.tar', 'each host has its file name');
    is($fetch{out_path}, "$local/", 'files are fetched in the local folder');
    is_deeply(\@uploads, [map { "$local/vmhana0$_-REEF.tar" } 1 .. 3], 'the file of each host is uploaded');
    is_deeply(\@res, \@uploads, 'the local files are returned');
};

subtest '[qesap_upload_crm_report] die for missing mandatory arguments' => sub {
    dies_ok { qesap_upload_crm_report(); } "Expected die if called without arguments";
    dies_ok { qesap_upload_crm_report(provider => 'SAND'); } "Expected die if called without host";
    dies_ok { qesap_upload_crm_report(host => 'SALT'); } "Expected die if called without provider";
};

subtest '[qesap_upload_crm_report]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my %fetch;

    $qesap->redefine(is_sle => sub { return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(qesap_ansible_cmd => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return 0; });
    $qesap->redefine(_qesap_fetch_and_upload => sub { %fetch = @_; return; });

    qesap_upload_crm_report(provider => 'SAND', host => 'SALT');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    my $report = qr/\/var\/log\/\{\{ inventory_hostname \}\}-crm_report/;
    is(scalar(grep { /^rm -f $report\.tar\.bz2$/ } @calls), 2, 'stale remote artifact is removed before and after collection');
    ok((any { /crm report.* $report$/ } @calls), 'crm report file has the inventory name of the host in it');
    is($fetch{host}, 'SALT', 'the report is fetched from the requested hosts');
    is($fetch{file}, '{{ inventory_hostname }}-crm_report.tar.bz2', 'crm report fetch file is properly formatted');
};

subtest '[qesap_supportconfig_logs]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @venvs;

    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(qesap_ansible_cmd => sub {
            my (%args) = @_;
            push @calls, "$args{filter} $args{cmd}";
            return 0; });
    $qesap->redefine(_qesap_fetch_and_upload => sub { my (%args) = @_; push @calls, $args{file}; return; });
    # needed within _qesap_host_is_reachable (private function)
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_venv_cmd_exec => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            push @venvs, $args{venv};
            return 0; });

    qesap_supportconfig_logs(provider => 'SAND');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { /^"hana" sudo supportconfig \-R/ } @calls), 'supportconfig is called on all the HANA hosts');
    ok((any { /supportconfig .* -B \{\{ inventory_hostname \}\}-supportconfig_log / } @calls), 'supportconfig log file has the inventory name of the host in it');
    ok((any { /^scc_\{\{ inventory_hostname \}\}-supportconfig_log\.txz$/ } @calls), 'supportconfig fetch file is properly formatted');
    is_deeply(\@venvs, ['/root/exec_venv'], 'Reachability check uses the venv next to the default deployment folder');
};

subtest '[qesap_save_y2logs]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my $upload_log_called = 0;

    $qesap->redefine(qesap_ansible_cmd => sub {
            my (%args) = @_;
            push @calls, $args{cmd};
            return 0; });
    $qesap->redefine(qesap_ansible_fetch_file => sub { return 0; });
    $qesap->redefine(upload_logs => sub { $upload_log_called = 1; return 0; });

    qesap_save_y2logs(provider => 'SAND', host => 'boo');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { /.*save_y2logs \/tmp\/boo-y2logs.*/ } @calls), 'save_y2logs is called');
    ok((any { /.*chmod/ } @calls), 'chmod is called');
    ok($upload_log_called eq 1, 'upload_log called');
};

subtest '[qesap_calculate_deployment_name]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(get_current_job_id => sub { return 42; });

    my $result = qesap_calculate_deployment_name();

    ok($result eq '42', 'function return is proper deployment_name');
};

subtest '[qesap_calculate_deployment_name] with postfix' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(get_current_job_id => sub { return 42; });

    my $result = qesap_calculate_deployment_name('AUSTRALIA');

    ok($result eq 'AUSTRALIA42', 'function return is proper deployment_name');
};

subtest '[qesap_calculate_deployment_name] dies when job ID cannot be retrieved' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(get_current_job_id => sub { return undef; });

    eval { qesap_calculate_deployment_name(); };
    like($@, qr/Failed to retrieve current job ID from OpenQA API/,
        'dies with a clear message when get_current_job_id returns undef');
};

subtest '[qesap_prepare_env] die for missing argument' => sub {
    dies_ok { qesap_prepare_env(); } "Expected die if called without provider arguments";
};

subtest '[qesap_prepare_env] integration test' => sub {
    # As less mock as possible: only mock external functions outside the library
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my @retries;
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { my ($cmd, %args) = @_; push @calls, $cmd; push @retries, $args{retry}; return 0; });
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return 'DENTIST'; });
    $qesap->redefine(enter_cmd => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop(qw(upload_logs file_content_replace));

    my %variables = (SOMETHING => 'TEST');
    qesap_prepare_env(provider => 'DONALDUCK', openqa_variables => \%variables);

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { /3/ } @retries), 'default retry times is 3 for _qesap_pip_install and _qesap_galaxy_install');
    ok((any { /git.*clone.*github.*com\/SUSE\/qe-sap-deployment.*\/root\/qe-sap-deployment/ } @calls), 'Clones deployment code');
    ok((any { /git.*clone.*github.*com\/sap-linuxlab\/community\.sles-for-sap.*\/root\/community.sles-for-sap/ } @calls), 'Clones roles code');
    ok((any { /qesap\.py.*-c \/root\/qe-sap-deployment\/scripts\/qesap\/MARLIN -b \/root\/qe-sap-deployment configure/ } @calls), 'Runs qesap.py configure');
    ok((any { /python3\.11 -m venv \/root\/exec_venv/ } @calls), 'Venv created next to the default deployment folder');
    ok((any { /source \/root\/exec_venv\/bin\/activate/ } @calls), 'Commands run in that venv');
    ok((none { /\/tmp\/exec_venv/ } @calls), 'The old /tmp/exec_venv path is not used any more');
};

subtest '[qesap_prepare_env]' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables
      qesap_yaml_replace
      _qesap_create_folder_tree
      _qesap_get_deployment_code
      qesap_get_roles_code
      _qesap_pip_install
      _qesap_galaxy_install);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    create_qesap_prepare_env_mocks_with_calls($qesap, \%called_functions);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    foreach (qw(_qesap_get_file_paths qesap_get_terraform_dir qesap_execute)) {
        my $fn = $_;
        ok $called_functions{$fn} eq 1, "$fn called by qesap_prepare_env";
    }
    foreach (@mock_func) {
        my $fn = $_;
        ok $called_functions{$fn} eq 1, "$fn called by qesap_prepare_env";
    }
};

subtest '[qesap_prepare_env] openqa_variables' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables
      qesap_yaml_replace
      _qesap_create_folder_tree
      _qesap_get_deployment_code
      qesap_get_roles_code
      _qesap_pip_install
      _qesap_galaxy_install);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    create_qesap_prepare_env_mocks_with_calls($qesap, \%called_functions);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');

    my %variables;
    qesap_prepare_env(openqa_variables => \%variables, provider => 'DONALDUCK');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok $called_functions{_qesap_get_variables} eq 0, "_qesap_get_variables not called by qesap_prepare_env when using openqa_variables";
};

subtest '[qesap_prepare_env] only_configure' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables
      qesap_yaml_replace
      _qesap_create_folder_tree
      _qesap_get_deployment_code
      qesap_get_roles_code
      _qesap_pip_install
      _qesap_galaxy_install);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    create_qesap_prepare_env_mocks_with_calls($qesap, \%called_functions);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');

    qesap_prepare_env(provider => 'DONALDUCK', only_configure => 1);
    note("\n  C-->  " . join("\n  C-->  ", @calls));
    # Check that a specific subset of function is not executed in only_configure mode
    foreach (qw(_qesap_create_folder_tree _qesap_get_deployment_code qesap_get_roles_code _qesap_pip_install _qesap_galaxy_install)) {
        my $fn = $_;
        ok $called_functions{$fn} eq 0, "$fn not called by qesap_prepare_env in only_configure mode";
    }
};

subtest '[qesap_prepare_env] qesap_yaml_replace' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    create_qesap_prepare_env_mocks_with_calls($qesap, \%called_functions);
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; });
    $called_functions{file_content_replace} = 0;
    $qesap->redefine(file_content_replace => sub { $called_functions{file_content_replace} = 1; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');

    qesap_prepare_env(provider => 'DONALDUCK', only_configure => 1);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok $called_functions{file_content_replace} eq 1, "file_content_replace called by qesap_yaml_replace";
};

subtest '[qesap_prepare_env] _qesap_create_folder_tree/_qesap_get_file_paths default' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables
      qesap_yaml_replace
      _qesap_get_deployment_code
      qesap_get_roles_code
      _qesap_pip_install
      _qesap_galaxy_install);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    my @calls;
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    is $calls[0], 'mkdir -p /root/qe-sap-deployment', "Default deployment_dir is /root/qe-sap-deployment";
    ok((any { qr/curl.*\/TORNADO -o \/root\/qe-sap-deployment\/scripts\/qesap\/MARLIN/ } @calls), 'Default location for the openQA conf.yaml templates');
};

subtest '[qesap_prepare_env] QESAP_DEPLOYMENT_DIR is ignored' => sub {
    my %called_functions;
    my @mock_func = qw(_qesap_get_variables
      qesap_yaml_replace
      _qesap_get_deployment_code
      qesap_get_roles_code
      _qesap_pip_install
      _qesap_galaxy_install);
    my $qesap = create_qesap_prepare_env_mocks_noret(\%called_functions, \@mock_func);
    my @calls;
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(script_retry => sub { push @calls, $_[0]; return 0; });
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->noop('qesap_upload_logs');
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return ""; });

    set_var('QESAP_DEPLOYMENT_DIR', '/SUN');
    qesap_prepare_env(provider => 'DONALDUCK');
    set_var('QESAP_DEPLOYMENT_DIR', undef);

    note("\n  -->  " . join("\n  -->  ", @calls));
    is $calls[0], 'mkdir -p /root/qe-sap-deployment', 'QESAP_DEPLOYMENT_DIR is ignored: default folder used';
};

sub create_qesap_prepare_env_mocks() {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(_qesap_get_file_paths => sub {
            my %paths;
            $paths{qesap_conf_src} = '/REEF';
            $paths{qesap_conf_trgt} = '/SYDNEY.YAML';
            $paths{terraform_dir} = '/SPLASH';
            $paths{deployment_dir} = '/WAVE';
            return (%paths);
    });
    $qesap->redefine(get_credentials => sub {
            my %data;
            $data{access_key_id} = 'X';
            $data{secret_access_key} = 'As mute as a fish';
            return (\%data);
    });

    $qesap->noop(qw(_qesap_create_folder_tree _qesap_get_deployment_code qesap_get_roles_code _qesap_pip_install));
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(_qesap_get_variables => sub { return; });
    $qesap->noop(qw(qesap_yaml_replace qesap_upload_logs));
    $qesap->redefine(qesap_execute => sub { return; });
    $qesap->redefine(script_run => sub { return 1; });
    return $qesap;
}

subtest '[qesap_prepare_env] AWS' => sub {
    my $qesap = create_qesap_prepare_env_mocks();

    my $qesap_create_aws_config_called = 0;
    $qesap->redefine(qesap_aws_create_config => sub { $qesap_create_aws_config_called = 1; });
    my $qesap_create_aws_credentials_called = 0;
    $qesap->redefine(qesap_aws_create_credentials => sub { $qesap_create_aws_credentials_called = 1; });

    my @calls;
    $qesap->redefine(assert_script_run => sub { push @calls, $_[0]; });

    qesap_prepare_env(provider => 'EC2', region => 'SOMEWHERE');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok($qesap_create_aws_config_called, '$qesap_create_aws_config called');
    ok($qesap_create_aws_credentials_called, '$qesap_create_aws_credentials called');
};

subtest '[qesap_get_nodes_names]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    my $str = <<END;
all:
  children:
    hana:
      hosts:
        vmhana01:
          ansible_host: 1.2.3.4
          ansible_python_interpreter: /usr/bin/python3
        vmhana02:
          ansible_host: 1.2.3.5
          ansible_python_interpreter: /usr/bin/python3

    iscsi:
      hosts:
        vmiscsi01:
          ansible_host: 1.2.3.6
          ansible_python_interpreter: /usr/bin/python3

  hosts: null
END
    $qesap->redefine(script_output => sub { push @calls, $_[0]; return $str; });
    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });

    my @hosts = qesap_get_nodes_names(provider => 'NEMO');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    note("\n  H-->  " . join("\n  H-->  ", @hosts));
    ok((scalar @hosts == 3), 'Exactly 3 hosts in the example inventory');
};

subtest '[qesap_add_server_to_hosts]' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @calls;
    $qesap->redefine(qesap_ansible_cmd => sub { my (%args) = @_; push @calls, $args{cmd}; });
    set_var('PUBLIC_CLOUD_PROVIDER', 'NEMO');

    qesap_add_server_to_hosts(
        name => 'ISLAND.SEA',
        ip => '1.2.3.4');

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok((any { qr/sed.*\/etc\/hosts/ } @calls), 'AWS Region matches');
};

subtest '[qesap_terraform_ansible_deploy_retry] no or unknown Ansible failures, no retry, error' => sub {
    # Simulate to call the qesap_terraform_ansible_deploy_retry but
    # error_detection does not find and known error in the log. It is something could
    # happen if this function is called after a failure of some kind error_detection
    # does not know, or if calling this function after a successful deployment.
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $qesap_execute_calls = 0;

    # 0: unable to detect errors
    $qesap->redefine(_qesap_ansible_error_detection => sub { return 0; });
    $qesap->redefine(qesap_execute => sub { $qesap_execute_calls++; return; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = qesap_terraform_ansible_deploy_retry(error_log => 'CORAL', provider => 'NEMO');

    ok $ret eq 1, "Return of qesap_terraform_ansible_deploy_retry '$ret' is expected 1";
    ok $qesap_execute_calls eq 0, "qesap_execute() never called (qesap_execute_calls: $qesap_execute_calls expected 0)";
};

subtest '[qesap_terraform_ansible_deploy_retry] no or unknown Ansible failures, no retry, error. More layers' => sub {
    # Like previous test but only mock testapi
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $qesap_execute_calls = 0;
    my @calls;

    # Simulate we never find the string in the Ansible log file
    # Simulate grep within _qesap_file_find_strings, within _qesap_ansible_error_detection.
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 1; });

    $qesap->redefine(script_output => sub {
            push @calls, shift;
            return ''; });

    $qesap->redefine(qesap_execute => sub { $qesap_execute_calls++; return; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = qesap_terraform_ansible_deploy_retry(error_log => 'CORAL', provider => 'NEMO');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    ok $ret eq 1, "Return of qesap_terraform_ansible_deploy_retry '$ret' is expected 1";
    ok $qesap_execute_calls eq 0, "qesap_execute() never called (qesap_execute_calls: $qesap_execute_calls expected 0)";
};

subtest '[qesap_terraform_ansible_deploy_retry] generic Ansible failures, no retry' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $qesap_execute_calls = 0;

    # 1 means a generic Ansible error
    $qesap->redefine(_qesap_ansible_error_detection => sub { return 1; });
    $qesap->redefine(qesap_execute => sub { $qesap_execute_calls++; return; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = qesap_terraform_ansible_deploy_retry(error_log => 'CORAL', provider => 'NEMO');

    ok $ret == 1, "Return of qesap_terraform_ansible_deploy_retry '$ret' is expected 1";
    ok $qesap_execute_calls eq 0, "qesap_execute() never called (qesap_execute_calls: $qesap_execute_calls expected 0)";
};

subtest '[qesap_terraform_ansible_deploy_retry] no sudo password Ansible failures' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $qesap_execute_calls = 0;

    # 3 means "no sudo password" error
    $qesap->redefine(_qesap_ansible_error_detection => sub { return 3; });
    $qesap->redefine(qesap_execute => sub {
            $qesap_execute_calls++;
            # Simulate that the Ansible retry is just fine
            my @results = (0, 0);
            return @results;
    });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = qesap_terraform_ansible_deploy_retry(error_log => 'CORAL', provider => 'NEMO');

    ok $ret == 0, "Return of qesap_terraform_ansible_deploy_retry '$ret' is expected 0";
    ok $qesap_execute_calls eq 1, "qesap_execute() called once (qesap_execute_calls: $qesap_execute_calls expected 1)";
};

subtest '[qesap_terraform_ansible_deploy_retry] reboot timeout Ansible failures' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $qesap_execute_calls = 0;

    # 2 means "reboot timeout" error
    $qesap->redefine(_qesap_ansible_error_detection => sub { return 2; });
    $qesap->redefine(qesap_execute => sub {
            $qesap_execute_calls++;
            # Simulate that all other qesap.py calls are fine
            my @results = (0, 0);
            return @results;
    });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    my $ret = qesap_terraform_ansible_deploy_retry(error_log => 'CORAL', provider => 'NEMO');

    ok $ret == 0, "Return of qesap_terraform_ansible_deploy_retry '$ret' is expected 0";
    # 3 = "terraform -d" + "terraform" + "ansible"
    ok $qesap_execute_calls eq 3, "qesap_execute() never called (qesap_execute_calls: $qesap_execute_calls expected 3)";
};

subtest '[qesap_create_cidr_from_ip]' => sub {
    my $ret;
    # ipv4 => /32
    $ret = qesap_create_cidr_from_ip(ip => '195.0.0.10');
    note("ipv4 result: $ret");
    ok($ret eq '195.0.0.10/32', 'IPv4 mask');

    # ipv6 => /128
    $ret = qesap_create_cidr_from_ip(ip => '2001:db8::1');
    my $exp = NetAddr::IP->new('2001:db8::1')->cidr;
    note("ipv6 result: $ret");
    like($ret, qr/\Q$exp\E/i, 'IPv6 mask');

    # replace existing mask
    $ret = qesap_create_cidr_from_ip(ip => '195.0.0.10/24');
    note("Strip old mask result: $ret");
    ok($ret eq '195.0.0.10/32', 'Existing mask is removed');

    # invalid ip with proceed_on_failure => undef
    $ret = qesap_create_cidr_from_ip(ip => 'not_an_ip', proceed_on_failure => 1);
    ok(!defined $ret, 'Invalid IP returns undef when proceed_on_failure is true');

    # invalid IP without proceed_on_failure => dies
    dies_ok { qesap_create_cidr_from_ip(ip => 'still_not_an_ip') } 'Dies on invalid IP without proceed_on_failure';
};

subtest '[qesap_ssh_intrusion_detection] die for missing argument' => sub {
    dies_ok { qesap_ssh_intrusion_detection(); } "Expected die if called without provider argument";
};

subtest '[qesap_ssh_intrusion_detection] no inventory' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });
    # script_run returns 1 to simulate missing inventory file
    $qesap->redefine(script_run => sub { return 1; });
    my $ansible_called = 0;
    $qesap->redefine(qesap_ansible_script_output_file => sub { $ansible_called = 1; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    qesap_ssh_intrusion_detection(provider => 'NEMO');

    ok($ansible_called == 0, 'qesap_ansible_script_output_file is not called when inventory is missing');
};

subtest '[qesap_ssh_intrusion_detection] with intrusion attempts' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    $qesap->redefine(script_output => sub {
            push @calls, $_[0];
            return <<'LOG';
2025-09-02T11:59:20.291296+0000 vmhana02 sshd[143121]: Connection closed by authenticating user root 1.2.3.4 port 42 [preauth]
2025-09-02T12:04:21.002220+0000 vmhana02 sshd[160619]: Connection closed by invalid user debian 1.2.3.4 port 42 [preauth]
2025-09-02T12:04:23.503717+0000 vmhana02 sshd[160801]: Connection closed by invalid user debian 5.6.7.8 port 42 [preauth]
LOG
    });
    $qesap->redefine(upload_logs => sub { note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(qesap_ansible_script_output_file => sub {
            my (%args) = @_;
            push @calls, "ANSIBLE:" . $args{cmd};
            return 'BOUBLE_FILE.txt'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    qesap_ssh_intrusion_detection(provider => 'NEMO');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    # Verify both hosts were processed (2 ansible calls, one per host)
    my @ansible_calls = grep { /^ANSIBLE:/ } @calls;
    ok(scalar @ansible_calls == 2, 'Ansible called for both hosts');
    # Verify log files were read for both hosts
    my @cat_calls = grep { /^cat / } @calls;
    ok(scalar @cat_calls == 2, 'Log files read for both hosts');
};

subtest '[qesap_ssh_intrusion_detection] no intrusion attempts' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(qesap_get_inventory => sub { return '/CRUSH'; });
    my @calls;
    $qesap->redefine(script_run => sub { push @calls, $_[0]; return 0; });

    # Return log lines that do NOT match the intrusion pattern
    $qesap->redefine(script_output => sub {
            push @calls, $_[0];
            return <<'LOG';
2025-09-02T12:00:00.000000+0000 vmhana02 sshd[100]: Accepted publickey for cloudadmin from 10.0.0.1 port 22
LOG
    });
    $qesap->redefine(upload_logs => sub { note("UPLOAD_LOGS:$_[0]") });
    $qesap->redefine(qesap_ansible_script_output_file => sub {
            my (%args) = @_;
            push @calls, "ANSIBLE:" . $args{cmd};
            return 'BOUBLE_FILE.txt'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    qesap_ssh_intrusion_detection(provider => 'NEMO');

    note("\n  C-->  " . join("\n  C-->  ", @calls));
    # Verify both hosts were processed (2 ansible calls, one per host)
    my @ansible_calls = grep { /^ANSIBLE:/ } @calls;
    ok(scalar @ansible_calls == 2, 'Ansible called for both hosts');
    # Verify log files were read for both hosts
    my @cat_calls = grep { /^cat / } @calls;
    ok(scalar @cat_calls == 2, 'Log files read for both hosts');
};

subtest '[qesap_gcp_delete_leftover_ncc_spokes] missing hub argument' => sub {
    my $ret = qesap_gcp_delete_leftover_ncc_spokes();
    is $ret, 0, 'Returns 0 when hub argument is missing';
};

subtest '[qesap_gcp_delete_leftover_ncc_spokes] cleanup logic' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my @deleted_spokes;

    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    # Mock GCP spoke listing returning various test cases
    $qesap->redefine(_qesap_gcp_get_ncc_spokes => sub {
            return [
                # 1. Permanent center spoke by name -> SKIP
                {name => 'projects/FF8/locations/global/spokes/ibsm-center-spoke', group => 'center'},
                # 2. Spoke assigned to center group -> SKIP
                {name => 'projects/FF8/locations/global/spokes/custom-center-spoke', group => 'center'},
                # 3. Spoke without trailing digits -> SKIP
                {name => 'projects/FF8/locations/global/spokes/edge-spoke-squall', group => 'edge'},
                # 4. Spoke from an active/running openQA job -> SKIP
                {name => 'projects/FF8/locations/global/spokes/edge-running-100001', group => 'edge'},
                # 5. Spoke from a finished openQA job -> DELETE
                {name => 'projects/FF8/locations/global/spokes/edge-finished-200002', group => 'edge'},
            ];
    });

    # Mock job status check
    $qesap->redefine(qesap_is_job_finished => sub {
            my (%args) = @_;
            return 1 if $args{job_id} eq '200002';
            return 0;
    });

    # Record which spokes get triggered for deletion
    $qesap->redefine(_qesap_gcp_delete_ncc_spoke => sub {
            my (%args) = @_;
            push @deleted_spokes, $args{name};
            return 1;
    });

    my $res = qesap_gcp_delete_leftover_ncc_spokes(hub => 'ibsm-ncc-hub');

    is $res, 1, 'Function returns 1 on successful execution';
    is scalar @deleted_spokes, 1, 'Exactly 1 leftover spoke deleted';
    is $deleted_spokes[0], 'edge-finished-200002', 'Target spoke matching finished job ID was selected for deletion';
};

# Like create_qesap_prepare_env_deployment_code_mocks, but leaves
# _qesap_get_paths and _qesap_get_file_paths running for real, so the
# deployment dir follows _qesap_deployment_dir (the cache lookup).
# Only functions outside the library under test are redefined here.
sub create_qesap_prepare_env_cache_mocks {
    my ($calls) = @_;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(data_url => sub { return '/TORNADO'; });
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(enter_cmd => sub { push @$calls, $_[0]; });
    $qesap->redefine(assert_script_run => sub { push @$calls, $_[0]; });
    $qesap->redefine(script_run => sub { push @$calls, $_[0]; return 0; });
    $qesap->redefine(_qesap_get_variables => sub { return {}; });
    $qesap->noop(qw(_qesap_create_folder_tree qesap_get_roles_code _qesap_pip_install _qesap_galaxy_install qesap_yaml_replace qesap_upload_logs));
    $qesap->redefine(qesap_get_terraform_dir => sub { return '/BRUCE/OCEAN'; });
    $qesap->redefine(qesap_execute => sub { return (0, 'ALL GOOD'); });
    return $qesap;
}

subtest '[qesap_prepare_env] invalid QESAP_INSTALL_VERSION dies' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    set_var('QESAP_INSTALL_VERSION', 'CORAL');

    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Invalid QESAP_INSTALL_VERSION/,
      'Dies on an invalid version';
    set_var('QESAP_INSTALL_VERSION', undef);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /git.*clone.*github.*com\/SUSE\/qe-sap-deployment/ } @calls), 'No git clone of the default branch');
    ok(!(any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive/ } @calls), 'No tarball download attempted');
};

subtest '[qesap_prepare_env] malformed QESAP_INSTALL_VERSION must not fall back to the default branch' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    # Looks like a pinned release but is not a numeric version. Silently
    # cloning the default branch makes the job run unreleased code while
    # its settings claim a pinned release, so this has to fail instead.
    set_var('QESAP_INSTALL_VERSION', 'v2.6.15');

    throws_ok { qesap_prepare_env(provider => 'DONALDUCK') } qr/Invalid QESAP_INSTALL_VERSION/,
      'Malformed version dies instead of falling back';
    set_var('QESAP_INSTALL_VERSION', undef);

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /git.*clone.*--branch main/ } @calls), 'No silent clone of the default branch');
};

subtest '[qesap_prepare_env] cache hit skips the code download' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    $qesap->redefine(_qesap_get_deployment_code => sub { push @calls, '_qesap_get_deployment_code called'; return; });
    set_var('QESAP_INSTALL_VERSION', '2.6.15');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /_qesap_get_deployment_code called/ } @calls), 'Download not called on cache hit');
    ok(!(any { /curl.*github.com\/SUSE\/qe-sap-deployment/ } @calls), 'No release tarball downloaded on cache hit');
    ok((any { /curl -v -fL \/TORNADO -o \/root\/qesap_cache\/2\.6\.15\/qe-sap-deployment\/scripts\/qesap\/MARLIN/ } @calls), 'Config file written into the cached code folder');
    is(scalar(grep { /^test -d / } @calls), 1, 'Cache probed exactly once');
};

subtest '[qesap_prepare_env] cache miss downloads the code' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    # The test -d probe of _qesap_deployment_dir must report a miss,
    # while every other script_run (curl, tar, ...) succeeds.
    $qesap->redefine(script_run => sub {
            push @calls, $_[0];
            return ($_[0] =~ /^test -d /) ? 1 : 0;
    });
    set_var('QESAP_INSTALL_VERSION', '2.6.15');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v2\.6\.15\.tar\.gz.*-o \/tmp\/v2\.6\.15\.tar\.gz/ } @calls), 'Release tarball downloaded on cache miss');
    ok((any { /curl -v -fL \/TORNADO -o \/root\/qe-sap-deployment\/scripts\/qesap\/MARLIN/ } @calls), 'Config file written into the default code folder');
    is(scalar(grep { /^test -d / } @calls), 1, 'Cache probed exactly once');
};

subtest '[qesap_prepare_env] latest resolved then cache hit skips the download' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    $qesap->redefine(_qesap_get_deployment_code => sub { push @calls, '_qesap_get_deployment_code called'; return; });
    $qesap->redefine(script_output => sub { return "MYGITHUBREPO/tag/v2.6.16" });
    set_var('QESAP_INSTALL_VERSION', 'latest');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!(any { /_qesap_get_deployment_code called/ } @calls), 'Download not called when latest resolves to a cached version');
    ok((any { /curl -v -fL \/TORNADO -o \/root\/qesap_cache\/2\.6\.16\/qe-sap-deployment\/scripts\/qesap\/MARLIN/ } @calls), 'Config file written into the cached code folder');
    is(scalar(grep { /^test -d / } @calls), 1, 'Cache probed exactly once');
};

subtest '[qesap_prepare_env] latest resolved then cache miss downloads the resolved version' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    $qesap->redefine(script_output => sub { return "MYGITHUBREPO/tag/v2.6.16" });
    $qesap->redefine(script_run => sub {
            push @calls, $_[0];
            return ($_[0] =~ /^test -d /) ? 1 : 0;
    });
    set_var('QESAP_INSTALL_VERSION', 'latest');

    qesap_prepare_env(provider => 'DONALDUCK');

    set_var('QESAP_INSTALL_VERSION', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    ok((any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive\/refs\/tags\/v2\.6\.16\.tar\.gz.*-o \/tmp\/v2\.6\.16\.tar\.gz/ } @calls), 'Resolved version downloaded on latest cache miss');
    is(scalar(grep { /^test -d / } @calls), 1, 'Cache probed exactly once');
};

subtest '[qesap_resolve_install_version] returns empty string when QESAP_INSTALL_VERSION is not set' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $script_output_called = 0;
    $qesap->redefine(script_output => sub { $script_output_called = 1; return ''; });

    my $result = qesap_resolve_install_version();

    is $result, '', 'Returns empty string when QESAP_INSTALL_VERSION is not set';
    ok(!$script_output_called, 'script_output (GitHub) not called when no version set');
};

subtest '[qesap_resolve_install_version] returns the version when set' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my $script_output_called = 0;
    $qesap->redefine(script_output => sub { $script_output_called = 1; return ''; });
    set_var('QESAP_INSTALL_VERSION', '2.6.15');

    my $result = qesap_resolve_install_version();

    set_var('QESAP_INSTALL_VERSION', undef);
    is $result, '2.6.15', 'Returns the pinned version';
    ok(!$script_output_called, 'script_output (GitHub) not called for a pinned version');
};

subtest '[qesap_resolve_install_version] resolves latest through GitHub' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    $qesap->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });
    $qesap->redefine(script_output => sub { return "https://github.com/SUSE/qe-sap-deployment/releases/tag/v2.7.0" });
    set_var('QESAP_INSTALL_VERSION', 'latest');

    my $result = qesap_resolve_install_version();

    set_var('QESAP_INSTALL_VERSION', undef);
    is $result, '2.7.0', 'Resolves latest to the GitHub release tag';
};

subtest '[qesap_resolve_install_version] dies on invalid version' => sub {
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    set_var('QESAP_INSTALL_VERSION', 'not-a-version');

    throws_ok { qesap_resolve_install_version() } qr/Invalid QESAP_INSTALL_VERSION/, 'Dies on invalid version';

    set_var('QESAP_INSTALL_VERSION', undef);
};

subtest '[qesap_prepare_env] qesap_release arg skips GitHub resolution' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    my $script_output_called = 0;
    $qesap->redefine(script_output => sub { $script_output_called = 1; return ''; });
    # Cache hit: test -d returns 0
    $qesap->redefine(_qesap_get_deployment_code => sub { push @calls, '_qesap_get_deployment_code called'; return; });

    qesap_prepare_env(provider => 'DONALDUCK', qesap_release => '2.6.15');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!$script_output_called, 'script_output (GitHub) not called when qesap_release is given');
    ok(!(any { /_qesap_get_deployment_code called/ } @calls), 'Download not called on cache hit with qesap_release');
    ok((any { /curl -v -fL \/TORNADO -o \/root\/qesap_cache\/2\.6\.15\/qe-sap-deployment\/scripts\/qesap\/MARLIN/ } @calls), 'Config written into cached folder');
    is(scalar(grep { /^test -d / } @calls), 1, 'Cache probed exactly once');
};

subtest '[qesap_prepare_env] no version set does git clone without release download' => sub {
    my @calls;
    my $qesap = create_qesap_prepare_env_cache_mocks(\@calls);
    my $script_output_called = 0;
    $qesap->redefine(script_output => sub { $script_output_called = 1; return ''; });

    qesap_prepare_env(provider => 'DONALDUCK');

    note("\n  -->  " . join("\n  -->  ", @calls));
    ok(!$script_output_called, 'script_output (GitHub) not called when no version set');
    ok(!(any { /^test -d / } @calls), 'No cache probe when no version set');
    ok((any { /git.*clone.*github.*com\/SUSE\/qe-sap-deployment/ } @calls), 'Git clone of default branch runs');
    ok(!(any { /curl.*github.com\/SUSE\/qe-sap-deployment\/archive/ } @calls), 'No release tarball download');
};

# Data for qesap_incident_packages_in_image. The first hash has the output of the jumphost commands
# for the repositories: REEF has gzip metadata, WRECK has zstd metadata. The key is the address of the file.
# The second hash has the pages for the downloads from the worker: the pint data and the SBOM of two images.
sub incident_pkg_pages {
    my $pint = sub { return qq({"urn":"suse:nemo:gen2:$_[0]","changeinfo":"https://publiccloudimagechangeinfo.suse.com/microsoft/$_[1]/"}); };
    my $package = sub { return join("\n", "<name>$_[0]", "<arch>$_[1]", qq{<version epoch="0" ver="$_[2]" rel="$_[3]"/}); };
    # marlin-tools is in the SBOM only as a Go module: it is not an RPM package of the image
    my $sbom = '{"components":[{"name":"nemo-settings","version":"0.10-150300.3.7.1","purl":"pkg:rpm/suse/nemo-settings@0.10-150300.3.7.1?arch=noarch"},'
      . '{"name":"python313-bruce","version":"0.13.1-160000.1.2"},{"name":"marlin-tools","version":"v1.0","purl":"pkg:golang/marlin-tools@1.0"},'
      . '{"name":"gill-source","version":"1-1"}]}';
    my %jumphost = (
        'http://ocean/ibs/REEF/repodata/repomd.xml' => 'href="repodata/abc-primary.xml.gz"',
        'http://ocean/ibs/REEF/repodata/abc-primary.xml.gz' => join("\n",
            $package->('nemo-settings', 'noarch', '0.11', '150300.3.10.1'),
            $package->('gill-source', 'src', '0.11', '150300.3.10.1'),
            $package->('marlin-tools', 'x86_64', '2.0', '150600.1.1')),
        'http://ocean/ibs/WRECK/repodata/repomd.xml' => 'href="repodata/def-primary.xml.zst"',
        'http://ocean/ibs/WRECK/repodata/def-primary.xml.zst' => $package->('python313-bruce', 'noarch', '0.13.2', '160000.1.1'),
        'http://ocean/ibs/TANK/repodata/repomd.xml' => 'href="repodata/ghi-primary.xml.gz"',
        'http://ocean/ibs/TANK/repodata/ghi-primary.xml.gz' => 'this is not a package list',
    );
    my $amis = '{"images":[{"id":"ami-0c0ffee","changeinfo":"https://publiccloudimagechangeinfo.suse.com/amazon/SYDNEY/"}]}';
    my %worker = (
        'https://publiccloudimagechangeinfo.suse.com/amazon/SYDNEY/cdx.json' => $sbom,
        'https://publiccloudimagechangeinfo.suse.com/amazon/DARLA/cdx.json' => '{"components":[{"name":"gill","purl":"pkg:golang/gill@1.0"}]}',
        'https://publiccloudimagechangeinfo.suse.com/microsoft/SYDNEY/cdx.json' => $sbom,
        'https://publiccloudimagechangeinfo.suse.com/microsoft/BLOAT/cdx.json' => '{"components":[{"name":"marlin-tools","version":"1.0-150600.1.1"}]}',
        'https://susepubliccloudinfo.suse.com/v1/microsoft/images/active.json' => '{"images":[' . join(',',
            $pint->('2026.09.15', 'BLOAT'), $pint->('2026.10.30', 'SYDNEY'), '{"urn":"suse:nemo:gen1:2026.11.30","changeinfo":"PEACH"}') . ']}',
        'https://susepubliccloudinfo.suse.com/v1/microsoft/images.json' => '{"images":[' . $pint->('2026.09.15', 'BLOAT') . ']}',
        'https://susepubliccloudinfo.suse.com/v1/amazon/images.json' => $amis,
    );
    return (\%jumphost, \%worker);
}

# Mock the jumphost commands, the downloads and record_info. Return the mock object, the caller keeps it alive.
# The 'zstd_missing' argument is the exit code of 'rpm -q zstd'.
sub incident_pkg_mock {
    my ($calls, $info, %args) = @_;
    my $qesap = Test::MockModule->new('sles4sap::qesap::qesapdeployment', no_auto => 1);
    my ($jumphost, $worker) = incident_pkg_pages();
    $qesap->redefine(script_output => sub {
            push @$calls, $_[0];
            my ($url) = $_[0] =~ /curl -sSfL '([^']+)'/;
            return $jumphost->{$url} // die "command failed\n"; });
    $qesap->redefine(script_run => sub { push @$calls, $_[0]; return $args{zstd_missing} // 0; });
    $qesap->redefine(zypper_call => sub { push @$calls, "zypper $_[0]"; return 0; });
    $qesap->redefine(_qesap_http_get => sub { push @$calls, $_[0]; return $worker->{$_[0]} // die "404 Not Found\n"; });
    $qesap->redefine(record_info => sub { push @$info, join(' ', @_); note(join(' ', 'RECORD_INFO -->', @_)); });
    return $qesap;
}

subtest '[qesap_incident_packages_in_image] packages from gzip and zstd metadata' => sub {
    my (@calls, @info);
    my $qesap = incident_pkg_mock(\@calls, \@info);
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');

    my $ret = qesap_incident_packages_in_image(image => 'SYDNEY', repos => 'http://ocean/ibs/REEF/, http://ocean/ibs/WRECK');

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    note("\n  -->  " . join("\n  -->  ", @calls));
    # gill-source is a source package: it is not an update package.
    # marlin-tools is an update package, but the image has only a Go module with this name.
    is_deeply($ret, {
            'nemo-settings' => {image_version => '0.10-150300.3.7.1', update_version => '0.11-150300.3.10.1'},
            'python313-bruce' => {image_version => '0.13.1-160000.1.2', update_version => '0.13.2-160000.1.1'}},
        'Only the binary RPM packages with the exact name are returned, with the two versions');
    ok((any { /Incident packages: marlin-tools nemo-settings python313-bruce$/m } @info), 'All the binary packages of the repositories are recorded');
    ok((any { /abc-primary\.xml\.gz' \| gzip -dc \|/ } @calls), 'gzip decompresses the .gz metadata');
    ok((any { /def-primary\.xml\.zst' \| zstd -dc \|/ } @calls), 'zstd decompresses the .zst metadata');
    ok((none { /^zypper/ } @calls), 'No package installation when zstd is available');
};

subtest '[qesap_incident_packages_in_image] zstd is installed only when necessary' => sub {
    my (@calls, @info);
    my $qesap = incident_pkg_mock(\@calls, \@info, zstd_missing => 1);
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');

    qesap_incident_packages_in_image(image => 'SYDNEY', repos => 'http://ocean/ibs/REEF');
    ok((none { /zstd/ } @calls), 'No check and no installation of zstd for gzip metadata');

    my $ret = qesap_incident_packages_in_image(image => 'SYDNEY', repos => 'http://ocean/ibs/WRECK');
    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    ok((any { /^zypper in zstd$/ } @calls), 'zstd is installed when it is missing and the metadata is .zst');
    is_deeply([keys %$ret], ['python313-bruce'], 'The packages are read after the installation');
};

subtest '[qesap_incident_packages_in_image] Azure URN' => sub {
    my (@calls, @info);
    my $qesap = incident_pkg_mock(\@calls, \@info);
    my $reef = 'http://ocean/ibs/REEF';
    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');

    my $ret = qesap_incident_packages_in_image(image => 'SUSE:nemo:gen2:latest', repos => $reef);
    is_deeply([keys %$ret], ['nemo-settings'], "'latest' selects the newest active image with the same offer and sku");
    $ret = qesap_incident_packages_in_image(image => 'suse:nemo:gen2:2026.09.15', repos => $reef);
    is_deeply([keys %$ret], ['marlin-tools'], 'A fixed version selects the image with this version');
    ok((any { /microsoft\/images\.json$/ } @calls), 'A fixed version is searched in the images of all states');
    $ret = qesap_incident_packages_in_image(image => 'suse:nemo:gen2:2026.09.15', repos => 'http://ocean/ibs/WRECK');
    is_deeply($ret, {}, 'Return an empty hash when the data is available and no package is in the image');
    ok(!qesap_incident_packages_in_image(image => 'suse:nigel:gen2:latest', repos => $reef) && (any { /No image with the URN suse:nigel/ } @info),
        'Record an unknown URN and return a false value');

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
};

subtest '[qesap_incident_packages_in_image] AMI ID' => sub {
    my (@calls, @info);
    my $qesap = incident_pkg_mock(\@calls, \@info);
    my $reef = 'http://ocean/ibs/REEF';
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');

    my $ret = qesap_incident_packages_in_image(image => 'ami-0c0ffee', repos => $reef);
    is_deeply([keys %$ret], ['nemo-settings'], 'The AMI ID selects the image with this ID in pint');
    ok(!qesap_incident_packages_in_image(image => 'ami-0bad', repos => $reef) && (any { /No image with the ID ami-0bad/ } @info),
        'Record an unknown AMI ID and return a false value');

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
};

subtest '[qesap_incident_packages_in_image] only a missing argument dies' => sub {
    my (@calls, @info);
    my $qesap = incident_pkg_mock(\@calls, \@info);
    my $reef = 'http://ocean/ibs/REEF';
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');

    # DROPOFF has no page and TANK has broken metadata: the package data is not complete, also with the good REEF
    ok(!qesap_incident_packages_in_image(image => 'SYDNEY', repos => "$reef,http://ocean/ibs/DROPOFF"), 'Return a false value when a repository has no page');
    ok(!qesap_incident_packages_in_image(image => 'SYDNEY', repos => "http://ocean/ibs/TANK,$reef") && (any { /No binary package in the metadata of http:\/\/ocean\/ibs\/TANK/ } @info),
        'Record a repository with broken metadata and return a false value');
    ok(!qesap_incident_packages_in_image(image => 'SYDNEY', repos => ' , '), 'Return a false value without a repository address');

    # The image data of DARLA has only a Go module
    ok(!qesap_incident_packages_in_image(image => 'DARLA', repos => $reef) && (any { /No package check for the image DARLA/ } @info),
        'Record image data without RPM packages and return a false value');

    set_var('PUBLIC_CLOUD_PROVIDER', 'OPENSTACK');
    ok(!qesap_incident_packages_in_image(image => 'SYDNEY', repos => $reef) && (any { /The provider 'OPENSTACK' is not supported/ } @info),
        'Record an unknown provider and return a false value');

    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    throws_ok { qesap_incident_packages_in_image(repos => $reef) } qr/Missing mandatory image argument/, 'Die without the image argument';
    throws_ok { qesap_incident_packages_in_image(image => 'SYDNEY') } qr/Missing mandatory repos argument/, 'Die without the repos argument';
};

done_testing;
