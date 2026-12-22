# SUSE's openQA tests
#
# Copyright 2022 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Functions to use qe-sap-deployment project
# Maintainer: QE-SAP <qe-sap@suse.de>

## no critic (RequireFilenameMatchesPackage);

=encoding utf8

=head1 NAME

    qe-sap-deployment test lib

=head1 COPYRIGHT

    Copyright 2025 SUSE LLC
    SPDX-License-Identifier: FSFAP

=head1 AUTHORS

    QE SAP <qe-sap@suse.de>

=cut

package sles4sap::qesap::qesapdeployment;

use strict;
use warnings;
use Carp qw(croak);
use Mojo::JSON qw(decode_json encode_json);
use YAML::PP;
use NetAddr::IP;
use Exporter 'import';
use Scalar::Util qw(looks_like_number);
use File::Basename;
use Mojo::UserAgent;
use utils qw(file_content_replace script_retry zypper_call);
use version_utils qw(is_sle);
use publiccloud::utils qw(get_credentials detect_worker_ip);
use sles4sap::qesap::aws;
use sles4sap::qesap::azure;
use sles4sap::qesap::utils;
use sles4sap::azure_cli;
use mmapi qw(get_current_job_id);
use testapi;

my @log_files = ();

# Terraform requirement that constrain QESAPDEPLOY_PREFIX value
#  terraform/azure/infrastructure.tf  "azurerm_storage_account" "mytfstorageacc"
# stdiag<PREFIX><JOB_ID> can only consist of lowercase letters and numbers,
# and must be between 3 and 24 characters long
use constant QESAPDEPLOY_PREFIX => 'qesapdep';

use constant QESAPDEPLOY_PY_DEFAULT_VER => '3.11';
use constant QESAPDEPLOY_DEFAULT_DIR => '/root/qe-sap-deployment';
use constant QESAP_CACHE_ROOT => '/root/qesap_cache';
# Package data of each SUSE public cloud image, and pint API to find the image from an Azure URN or an AMI ID
use constant QESAP_IMAGE_INFO_URL => 'https://publiccloudimagechangeinfo.suse.com';
use constant QESAP_PINT_URL => 'https://susepubliccloudinfo.suse.com/v1';

# Ansible replaces it with the inventory name of each host
use constant ANSIBLE_HOSTNAME => '{{ inventory_hostname }}';

our @EXPORT = qw(
  qesap_cache_releases
  qesap_resolve_install_version
  qesap_upload_logs
  qesap_get_roles_code
  qesap_get_inventory
  qesap_get_nodes_number
  qesap_get_nodes_names
  qesap_get_terraform_dir
  qesap_ansible_get_roles_dir
  qesap_prepare_env
  qesap_execute
  qesap_terraform_conditional_retry
  qesap_ansible_softfail
  qesap_ansible_cmd
  qesap_ansible_script_output_file
  qesap_ansible_script_output
  qesap_ansible_fetch_file
  qesap_ansible_reg_module
  qesap_ansible_create_section
  qesap_remote_hana_public_ips
  qesap_wait_for_ssh
  qesap_cluster_logs
  qesap_failure_log_collection
  qesap_upload_crm_report
  qesap_supportconfig_logs
  qesap_save_y2logs
  qesap_add_server_to_hosts
  qesap_calculate_deployment_name
  qesap_export_instances
  qesap_import_instances
  qesap_aws_delete_leftover_tgw_attachments
  qesap_terraform_ansible_deploy_retry
  qesap_create_cidr_from_ip
  qesap_ssh_intrusion_detection
  qesap_gcp_delete_leftover_ncc_spokes
  qesap_incident_packages_in_image
);

=head1 DESCRIPTION

    Package with common methods and default or constant values for qe-sap-deployment

=head2 Methods


=head3 _qesap_is_valid_version

    Validate string against qe-sap-deployment version format
=cut

sub _qesap_is_valid_version {
    my ($version) = @_;
    return $version =~ /^\d+\.\d+(\.\d+)?$/;
}

=head3 qesap_resolve_install_version

    Reads QESAP_INSTALL_VERSION, if needed resolves 'latest' through GitHub.
    Returns the resolved version string, or an empty string if QESAP_INSTALL_VERSION is not set.
    Dies if the value is neither a numeric release version nor 'latest'.
    It always returns exactly one value.

    Test modules should call this once in run() and pass the result as the
    optional qesap_release argument to the library functions, so that the version
    (and 'latest') is resolved only once per module.
=cut

sub qesap_resolve_install_version {
    my $version = get_var('QESAP_INSTALL_VERSION', '');
    # Intentionally not a bare 'return'
    return '' unless length $version;
    $version = qesap_get_latest_version() if $version eq 'latest';
    die "Invalid QESAP_INSTALL_VERSION '$version': expected a numeric release version (e.g. 2.6.15) or 'latest'"
      unless (_qesap_is_valid_version($version));
    return $version;
}

=head3 _qesap_deployment_dir

    Returns the effective deployment code directory. When QESAP_INSTALL_VERSION
    names a release with a complete folder under QESAP_CACHE_ROOT,
    that cached folder is returned;
    otherwise the default deployment folder QESAPDEPLOY_DEFAULT_DIR (/root/qe-sap-deployment).

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), as returned by
    qesap_resolve_install_version(). Accepted values:
    - a numeric release: the cache lookup is attempted;
    - an empty string: returned by qesap_resolve_install_version() when
      QESAP_INSTALL_VERSION is not set; the cache lookup is skipped;
    - undef (omitted): QESAP_INSTALL_VERSION is read and 'latest' is resolved
      through GitHub.

=back
=cut

sub _qesap_deployment_dir {
    my (%args) = @_;
    # '' (unset) is defined but false: no re-resolve, no cache lookup.
    # undef (omitted) re-resolves via '//', which is cheap get_var.
    my $version = $args{qesap_release} // qesap_resolve_install_version();
    if ($version) {
        my $dir = QESAP_CACHE_ROOT . "/$version/qe-sap-deployment";
        return $dir if script_run("test -d '$dir/terraform'") == 0;
    }
    return QESAPDEPLOY_DEFAULT_DIR;
}

=head3 _qesap_get_paths

    Returns a hash containing directory paths for qe-sap-deployment:
    deployment_dir, terraform_dir, venv_dir, plugin_cache_dir, roles_dir, roles_dir_path.
    plugin_cache_dir is the sibling of deployment_dir where the Terraform and OpenTofu
    providers of a cached release are baked. The folder exists only for a cache hit.
    Unlike _qesap_get_file_paths(), this does not require QESAP_CONFIG_FILE.

=over

=item B<DEPLOYMENT_DIR> - optional override for deployment_dir (and the default
derived terraform_dir). When omitted, _qesap_deployment_dir() is used, which
prefers a complete cache folder over the default deployment folder.

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_deployment_dir(). When omitted,
QESAP_INSTALL_VERSION is read and 'latest' is resolved through GitHub.

=back
=cut

sub _qesap_get_paths {
    my (%args) = @_;
    my %paths;
    $paths{deployment_dir} = $args{deployment_dir} // _qesap_deployment_dir(qesap_release => $args{qesap_release});
    $paths{terraform_dir} = $paths{deployment_dir} . '/terraform';
    # The Python virtualenv is always a sibling of the deployment code folder, dirname(deployment_dir)/exec_venv.
    # In this way a cached release uses the venv baked next to it and a code download uses the venv next to the
    # default deployment folder. The venv is used in place and never moved.
    $paths{venv_dir} = dirname($paths{deployment_dir}) . '/exec_venv';
    # The Terraform/OpenTofu plugin cache is a sibling too: <cache>/<ver>/plugin-cache.
    # For the default deployment folder it points to a folder that does not exist.
    $paths{plugin_cache_dir} = dirname($paths{deployment_dir}) . '/plugin-cache';
    $paths{roles_dir} = get_var('QESAP_ROLES_DIR', '/root/community.sles-for-sap');
    $paths{roles_dir_path} = $paths{roles_dir} . '/roles';
    return (%paths);
}

=head3 _qesap_roles_paths

    Returns a hash containing the roles directory paths:
    roles_dir, roles_dir_path.
    Unlike _qesap_get_paths(), this does not resolve QESAP_INSTALL_VERSION.
=cut

sub _qesap_roles_paths {
    my $roles_dir = get_var('QESAP_ROLES_DIR', '/root/community.sles-for-sap');
    return (roles_dir => $roles_dir, roles_dir_path => $roles_dir . '/roles');
}

=head3 _qesap_get_file_paths

    Returns a hash containing file paths for configuration files

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths(). When omitted,
QESAP_INSTALL_VERSION is read and 'latest' is resolved through GitHub.

=back
=cut

sub _qesap_get_file_paths {
    my (%args) = @_;
    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    $paths{qesap_conf_filename} = get_required_var('QESAP_CONFIG_FILE');
    $paths{qesap_conf_trgt} = $paths{deployment_dir} . '/scripts/qesap/' . $paths{qesap_conf_filename};
    $paths{qesap_conf_src} = data_url('sles4sap/qe_sap_deployment/' . $paths{qesap_conf_filename});
    return (%paths);
}

=head3 _qesap_create_folder_tree

    Create all needed folders

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths().

=back
=cut

sub _qesap_create_folder_tree {
    my (%args) = @_;
    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    die 'Missing deployment_dir in paths' unless $paths{deployment_dir};
    assert_script_run("mkdir -p $paths{deployment_dir}", quiet => 1);
    die 'Missing roles_dir in paths' unless $paths{roles_dir};
    assert_script_run("mkdir -p $paths{roles_dir}", quiet => 1);
}

=head3 _qesap_get_variables

    Scans yaml configuration for '%OPENQA_VARIABLE%' placeholders and
    searches for values in OpenQA defined variables.
    Returns hash with openqa variable key/value pairs.
=cut

sub _qesap_get_variables {
    my %paths = _qesap_get_file_paths();
    die "Missing mandatory qesap_conf_src from _qesap_get_file_paths()" unless $paths{'qesap_conf_src'};
    my $yaml_file = $paths{'qesap_conf_src'};
    my %variables;
    my $cmd = join(' ',
        'curl -s -fL', $yaml_file, '|',
        'grep -v', "'#'", '|',
        'grep -oE %[A-Z0-9_]*%', '|',
        'sed s/%//g');

    for my $variable (split(" ", script_output($cmd))) {
        $variables{$variable} = get_required_var($variable);
    }
    return \%variables;
}

=head3 qesap_ansible_create_section

    Writes "ansible" section into yaml configuration file.
    $args{ansible_section} defines section(key) name.
    $args{section_content} defines content of names section.

    Example:
        @playbook_list = ("pre-cluster.yaml", "cluster_sbd_prep.yaml");
        qesap_ansible_create_section(ansible_section=>'create', section_content=>\@playbook_list);

=over

=item B<ANSILE_SECTION> - name of the yaml section within the ansible section
                          usually it is 'create', 'destroy' or 'hana_vars'

=item B<SECTION_CONTENT> - content as a perl hash

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_file_paths(). When omitted,
QESAP_INSTALL_VERSION is read and 'latest' is resolved through GitHub.

=back
=cut

sub qesap_ansible_create_section {
    my (%args) = @_;
    foreach (qw(ansible_section section_content)) {
        croak "Missing mandatory $_ argument" unless $args{$_}; }

    my %paths = _qesap_get_file_paths(qesap_release => $args{qesap_release});
    my $yaml_config_path = $paths{qesap_conf_trgt};
    assert_script_run("test -e $yaml_config_path",
        fail_message => "Yaml config file '$yaml_config_path' does not exist.");

    my $ypp = YAML::PP->new;
    my $raw_file = script_output("cat $yaml_config_path");
    my $yaml_data = $ypp->load_string($raw_file);

    die "Missing ansible section in $yaml_config_path" unless $yaml_data->{ansible};
    if ($yaml_data->{apiver} && (int($yaml_data->{apiver}) >= 4) && (grep { $_ eq $args{ansible_section} } ('create', 'destroy', 'test'))) {
        $yaml_data->{ansible}{sequences}{$args{ansible_section}} = $args{section_content};
    } else {
        $yaml_data->{ansible}{$args{ansible_section}} = $args{section_content};
    }

    # write into file
    my $yaml_dumped = $ypp->dump_string($yaml_data);
    save_tmp_file($paths{qesap_conf_filename}, $yaml_dumped);
    my $cmd = join(' ', 'curl', '-v',
        '-fL', autoinst_url . "/files/" . $paths{qesap_conf_filename},
        '-o', $paths{qesap_conf_trgt});
    assert_script_run($cmd);
    return;
}

=head3 _qesap_venv_cmd_exec

    Run a command within the Python virtualenv
    created by _qesap_pip_install.

    This function never dies: it always returns an error to the caller.
    Timeout error is 124 (the one reported by timeout command line utility).

=over

=item B<CMD> - command to run within the .venv, usually it is a qesap.py based command

=item B<TIMEOUT> - default 90 secs, has to be an integer greater than 0

=item B<LOG_FILE> - optional argument that results in changing the command to redirect the output to a log file

=item B<RETRY> - number of retry attempts, default is 1

=item B<PROGRESS> - instead of the command output, print a C<dd> style progress to stdout. If set to a number
bigger than one, also print that number of lines from the output after the command finishes.

=item B<VENV> - mandatory path to the Python virtualenv to activate. Callers get it from
C<< $paths{venv_dir} >> of _qesap_get_paths().

=back
=cut

sub _qesap_venv_cmd_exec {
    my (%args) = @_;
    croak 'Missing mandatory cmd argument' unless $args{cmd};
    croak 'Missing mandatory venv argument' unless $args{venv};
    $args{timeout} //= bmwqemu::scale_timeout(90);
    croak "Invalid timeout value $args{timeout}" unless $args{timeout} > 0;
    my $retry = $args{retry} // 1;
    my $print_tail = ($args{progress} && looks_like_number($args{progress}) && $args{progress} > 1);
    $args{progress} //= 0;
    my $venv = $args{venv};

    my $cmd = $args{cmd};
    # pipefail is needed as at the end of the command line there could be a pipe
    # to redirect all output to a log_file.
    # pipefail allow script_run always getting the exit code of the cmd command
    # and not only the one from tee
    script_run 'set -o pipefail' if ($args{log_file} || $args{progress});

    # always use tee in append mode
    $cmd .= " |& tee -a $args{log_file}" if ($args{log_file});
    # pass the output to 'dd status=progress' to print a progress report instead of the output
    $cmd .= ' |& dd status=progress of=/dev/null 2>&1' if ($args{progress});

    my $ret = script_run('source ' . $venv . '/bin/activate');
    if ($ret) {
        record_info('_qesap_venv_cmd_exec error', "source $venv ret:$ret");
        return $ret;
    }
    $ret = script_retry($cmd, timeout => $args{timeout}, retry => $retry, die => 0);

    # deactivate python virtual environment
    eval { script_run('deactivate'); };
    _check_bsc1258357($@) if ($@);

    script_run "tail -n $args{progress} $args{log_file}" if ($print_tail);

    return $ret;
}

=head3 _check_bsc1258357

  Check system for bsc#1258357 and report findings, then fail the test.
=cut

sub _check_bsc1258357 {
    my $errmsg = shift;
    # If this function was called, probably the active terminal used by the test is
    # blocked due to bsc#1258357. We need to switch to a different terminal/console
    # that allows the test to type in commands to confirm. The lines below will attempt
    # to switch to 'root-console' unless test was already running in 'root-console'
    my $console = current_console() eq 'root-console' ? 'user-console' : 'root-console';
    reset_consoles;
    select_console $console;
    my $out = script_output(q@journalctl -b | grep -B 5 -A 5 'Disabling IRQ #25'@, proceed_on_failure => 1);
    if ($out =~ /(Disabling IRQ #25|irq 25: nobody cared)/) {
        record_info('bsc#1258357 Failure', "err_msg => $errmsg\nkernel trace => $out", result => 'fail');
        die 'bsc#1258357 - [QE] Writing large amount of text into virtio console breaks input handling on 15-SP7';
    }
    die $errmsg;
}

=head3 _qesap_py

  Return string of the python to use
=cut

sub _qesap_py {
    return 'python' . get_var('QESAP_PYTHON_VERSION', QESAPDEPLOY_PY_DEFAULT_VER);
}

=head3 _qesap_pip

  Return string of the pip to use
=cut

sub _qesap_pip {
    return 'pip' . get_var('QESAP_PIP_VERSION', QESAPDEPLOY_PY_DEFAULT_VER);
}

=head3 _qesap_pip_install

  Install all Python requirements of the qe-sap-deployment
  in a dedicated virtual environment.
  This function has no return code but it is expected to die
  if something internally fails.

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths().

=item B<DEPLOYMENT_DIR> - optional override for the deployment directory, forwarded to _qesap_get_paths().

The virtualenv path is derived by _qesap_get_paths() as a sibling of the
deployment folder, so a cached release reuses the venv baked next to it.

=back
=cut

sub _qesap_pip_install {
    my (%args) = @_;
    my %paths = _qesap_get_paths(deployment_dir => $args{deployment_dir}, qesap_release => $args{qesap_release});
    my $venv = $paths{venv_dir};
    my $pip_install_log = '/tmp/pip_install.txt';
    my $pip_ints_cmd = join(' ', _qesap_pip(), 'install --no-color --no-cache-dir',
        '-r', "$paths{deployment_dir}/requirements.txt");

    record_info('QESAP venv', (script_run("test -e $venv/bin/activate") == 0) ?
          "Reusing existing venv $venv" : "Creating venv $venv");

    # Create a Python virtualenv.
    # Re-running this command on an existing venv keeps the installed packages.
    assert_script_run(join(' ', _qesap_py(), '-m venv', $venv));

    # Configure pip in it, ignore the return value
    # and does not provide any timeout as it should be
    # instantaneous
    _qesap_venv_cmd_exec(cmd => _qesap_pip() . ' config --site set global.progress_bar off', venv => $venv);

    push(@log_files, $pip_install_log);
    record_info('QESAP repo', 'Installing all qe-sap-deployment python requirements');
    my $ret = _qesap_venv_cmd_exec(
        cmd => $pip_ints_cmd,
        timeout => 720,
        retry => 3,
        log_file => $pip_install_log,
        venv => $venv);

    # here it is possible to retry in case of exit code 124
    die "cmd:$pip_ints_cmd  --> ret:$ret" if $ret;
}


=head3 _qesap_galaxy_install

  Install all Ansible requirements of the qe-sap-deployment.
  This function has no return code but it is expected to die
  if something internally fails.

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths().

=back
=cut

sub _qesap_galaxy_install {
    my (%args) = @_;
    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    my $galaxy_install_log = '/tmp/galaxy_install.txt';

    my $ans_req = "$paths{deployment_dir}/requirements.yml";
    my $ans_galaxy_cmd = join(' ',
        'ansible-galaxy install',
        '-r', $ans_req);

    push(@log_files, $galaxy_install_log);
    my $ret = _qesap_venv_cmd_exec(
        cmd => $ans_galaxy_cmd,
        timeout => 720,
        retry => 3,
        log_file => $galaxy_install_log,
        venv => $paths{venv_dir});

    # here it is possible to retry in case of exit code 124
    die "cmd:$ans_galaxy_cmd  --> ret:$ret" if $ret;
}

=head3 qesap_upload_logs

    qesap_upload_logs([failok=1])

    Collect and upload logs present in @log_files.
    This is about logs generated locally on the jumphost.

=over

=item B<FAILOK> - used as failok for the upload_logs. continue even in case upload fails

=back
=cut

sub qesap_upload_logs {
    my (%args) = @_;
    $args{failok} //= 0;
    record_info("Uploading logfiles failok:$args{failok}", join("\n", @log_files));
    while (my $file = pop @log_files) {
        upload_logs($file, failok => $args{failok});
    }
}

=head3 qesap_get_latest_version

    Queries GitHub for the latest release tag of qe-sap-deployment
    and returns the parsed version string.
=cut

sub qesap_get_latest_version {
    my $official_repo = 'github.com/SUSE/qe-sap-deployment';
    my $latest_release_url = "https://$official_repo/releases/latest";
    my $redirect_url = script_output("curl -s -L -o /dev/null -w %{url_effective} $latest_release_url");
    die "Failed to parse the latest version from $redirect_url" if ($redirect_url !~ /\/tag\/v([0-9.]+)$/);
    my $version = $1;
    record_info("Version latest", "Latest QE-SAP-DEPLOYMENT release used: $version");
    return $version;
}

=head3 _qesap_get_deployment_code

    Get the qe-sap-deployment code

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15),
as returned by qesap_resolve_install_version(). When set, the release tarball is downloaded;
when not set, undef or empty, the repository is cloned from a branch instead.
'latest' is not accepted: dies if the value is not a numeric release version.
It is also forwarded to _qesap_get_paths() for the cache lookup.

=item B<DEPLOYMENT_DIR> - optional target directory for the code. When omitted,
_qesap_deployment_dir() decides: the cached release folder on a hit,
QESAPDEPLOY_DEFAULT_DIR otherwise. Paths pointing into the qesap cache are
refused: the cache root and a version folder.

=back
=cut

sub _qesap_get_deployment_code {
    my (%args) = @_;
    my $official_repo = 'github.com/SUSE/qe-sap-deployment';
    my $qesap_git_clone_log = '/tmp/git_clone.txt';
    my %paths = _qesap_get_paths(deployment_dir => $args{deployment_dir}, qesap_release => $args{qesap_release});
    die "Missing mandatory terraform_dir from _qesap_get_paths()" unless $paths{'terraform_dir'};
    die "Missing mandatory deployment_dir from _qesap_get_paths()" unless ($paths{'deployment_dir'} && $paths{'deployment_dir'} =~ /\S/);

    # deployment_dir is either the fixed default folder, a cached release folder,
    # or an explicit argument (the producer). The checks below ensure that a
    # pathological value dies before running rm -rf.
    my $clean_deployment_dir = $paths{deployment_dir};
    $clean_deployment_dir =~ s/^\s+|\s+$//g;
    $clean_deployment_dir =~ s{/{2,}}{/}g;
    $clean_deployment_dir =~ s{/+$}{};
    $clean_deployment_dir = '/' if $clean_deployment_dir eq '';
    die "deployment_dir cannot be '/' or '/root': '$paths{deployment_dir}'" if ($clean_deployment_dir eq '/' || $clean_deployment_dir eq '/root');

    # Never delete the cache root itself or a whole version folder. Paths inside
    # a version folder are allowed: the producer bakes there, and deleting cached
    # code on a consumer miss lands on the job's disposable overlay.
    my $cache_root = QESAP_CACHE_ROOT;
    my $refuse_delete = $clean_deployment_dir eq $cache_root
      || $clean_deployment_dir =~ m{^\Q$cache_root\E/[^/]+$};
    die "refusing to delete qesap cache content: '$paths{deployment_dir}'" if $refuse_delete;

    record_info('QESAP repo', 'Preparing qe-sap-deployment repository');

    assert_script_run("rm -rf $paths{deployment_dir}");
    assert_script_run("mkdir -p $paths{deployment_dir}");

    enter_cmd("cd " . $paths{deployment_dir});
    push(@log_files, $qesap_git_clone_log);

    # Script from a release
    if ($args{qesap_release}) {
        # Only an already resolved release is accepted: 'latest' has to be
        # resolved by the caller with qesap_resolve_install_version().
        die "_qesap_get_deployment_code: '$args{qesap_release}' is not a valid numeric release version"
          unless _qesap_is_valid_version($args{qesap_release});
        record_info('WARNING', 'QESAP_INSTALL_GITHUB_REPO will be ignored') if (get_var('QESAP_INSTALL_GITHUB_REPO'));
        record_info('WARNING', 'QESAP_INSTALL_GITHUB_BRANCH will be ignored') if (get_var('QESAP_INSTALL_GITHUB_BRANCH'));
        my $ver_artifact = "v$args{qesap_release}.tar.gz";

        my $curl_cmd = "curl -v -fL https://$official_repo/archive/refs/tags/$ver_artifact -o /tmp/$ver_artifact";
        assert_script_run("set -o pipefail ; $curl_cmd | tee " . $qesap_git_clone_log, quiet => 1);

        my $tar_cmd = "tar -C $paths{deployment_dir} -xvf /tmp/$ver_artifact --strip-components=1";
        assert_script_run($tar_cmd);
    }
    else {
        # Get the code for the qe-sap-deployment by cloning its repository
        assert_script_run('git config --global http.sslVerify false', quiet => 1) if get_var('QESAP_INSTALL_GITHUB_NO_VERIFY');
        my $git_branch = get_var('QESAP_INSTALL_GITHUB_BRANCH', 'main');

        my $git_repo = get_var('QESAP_INSTALL_GITHUB_REPO', $official_repo);
        my $git_clone_cmd = 'git clone --depth 1 --branch ' . $git_branch . ' https://' . $git_repo . ' ' . $paths{deployment_dir};
        assert_script_run("set -o pipefail ; $git_clone_cmd  |& tee $qesap_git_clone_log", quiet => 1);
    }
    # Add symlinks for different provider directory naming between OpenQA and qesap-deployment
    assert_script_run("ln -sfn " . $paths{terraform_dir} . "/aws " . $paths{terraform_dir} . "/ec2");
    assert_script_run("ln -sfn " . $paths{terraform_dir} . "/gcp " . $paths{terraform_dir} . "/gce");
}

=head3 qesap_cache_releases

    Bakes a list of qe-sap-deployment release versions into the local disk cache
    under QESAP_CACHE_ROOT, so that downstream jobs can reuse them without
    re-downloading. For each version, bakes:
    - the code tarball under <cache>/<ver>/qe-sap-deployment
    - a Python virtualenv with pip requirements under <cache>/<ver>/exec_venv
    - the Terraform/OpenTofu provider plugins under <cache>/<ver>/plugin-cache,
      with lock files merged so that both runners find their providers cached

    Only explicit numeric release versions are supported; 'latest' is rejected.

    =over

    =item B<VERSIONS> - list of explicit numeric release version strings (e.g. '2.6.15').

    =back

    Dies if any version is not a numeric release version, or on any download/install failure.
=cut

sub qesap_cache_releases {
    my (@versions) = @_;
    foreach my $version (@versions) {
        die "qesap_cache_releases: '$version' is not a valid numeric release version" unless _qesap_is_valid_version($version);
        my $ver_dir = QESAP_CACHE_ROOT . "/$version";
        my $deploy_dir = "$ver_dir/qe-sap-deployment";

        record_info('QESAP cache', "Baking qe-sap-deployment $version into cache");
        _qesap_get_deployment_code(
            deployment_dir => $deploy_dir,
            qesap_release => $version,
        );

        record_info('QESAP cache', "Baking venv for $version");
        # The venv path is derived from the deployment folder and is
        # <cache>/<ver>/exec_venv, the layout used by the consumers.
        _qesap_pip_install(deployment_dir => $deploy_dir);

        _qesap_cache_providers($version);
    }
}

=head3 _qesap_cache_providers

    Bakes the Terraform and OpenTofu provider plugins of one release into the
    per-version plugin cache <cache>/<ver>/plugin-cache, so that downstream
    jobs can run "init" without re-downloading the provider binaries.

    For each provider folder (aws, azure, gcp) the bake runs "terraform init"
    and "tofu init" with TF_PLUGIN_CACHE_DIR pointing at the plugin cache.
    Each runner fills the subtree of its own registry host
    (registry.terraform.io and registry.opentofu.org), so both runners share
    one cache folder without conflicts.

    The lock files are merged afterwards: each runner only consults the cache
    for providers locked under its own registry host, and the lock files
    shipped with the release carry registry.opentofu.org entries only. Without
    the merged lock file a terraform-runner job would re-download every provider
    despite a full cache. The merge writes the release registry.opentofu.org
    entries plus the registry.terraform.io entries generated by the terraform
    init of the bake.

    Dies on any failure: a half-baked provider cache must not be shipped in
    the image.
=cut

sub _qesap_cache_providers {
    my ($version) = @_;
    # Same layout helper used by the consumers: the plugin cache is a sibling of the deployment folder.
    my %paths = _qesap_get_paths(deployment_dir => QESAP_CACHE_ROOT . "/$version/qe-sap-deployment");
    my $tf_root = $paths{terraform_dir};
    my $plugin_cache = $paths{plugin_cache_dir};

    # Both runners refuse a plugin cache folder that does not exist.
    assert_script_run("mkdir -p $plugin_cache");

    foreach my $provider (qw(aws azure gcp)) {
        my $prov_dir = "$tf_root/$provider";
        my $lock = "$prov_dir/.terraform.lock.hcl";
        my $release_lock = "/tmp/qesap_cache_${version}_${provider}_release.lock.hcl";
        my $terraform_lock = "/tmp/qesap_cache_${version}_${provider}_terraform.lock.hcl";
        my $init_log = "/tmp/qesap_cache_${version}_${provider}_init.log";

        my $start = time();
        record_info('QESAP cache', "Baking provider plugins for $provider ($version)");

        # Save the original release lock file: it carries the registry.opentofu.org entries.
        assert_script_run("cp $lock $release_lock");

        # terraform init fills the registry.terraform.io subtree and rewrites
        # the lock file with registry.terraform.io entries only.
        assert_script_run(
            "set -o pipefail ; (cd $prov_dir && TF_PLUGIN_CACHE_DIR=$plugin_cache terraform init -backend=false -no-color) |& tee -a $init_log",
            timeout => 900);
        assert_script_run("cp $lock $terraform_lock");

        # Restore the release lock file before running tofu init:
        # terraform init just rewrote $lock with registry.terraform.io entries.
        # If tofu init ran against that, it would prune those foreign entries.
        assert_script_run("cp $release_lock $lock");
        assert_script_run("rm -rf $prov_dir/.terraform");
        assert_script_run(
            "set -o pipefail ; (cd $prov_dir && TF_PLUGIN_CACHE_DIR=$plugin_cache tofu init -backend=false -no-color) |& tee -a $init_log",
            timeout => 900);

        # Merge the lock files: each runner only consults the cache for providers
        # locked under its own registry host, so the baked lock file must hold the
        # release registry.opentofu.org blocks plus the registry.terraform.io
        # blocks written by terraform init. A provider address present in both is
        # kept once, or both runners would reject the lock file.
        my %locks = (
            release => script_output("cat $release_lock"),
            terraform => script_output("cat $terraform_lock"),
        );
        my @merged_blocks;
        for my $label (qw(release terraform)) {
            my @found = $locks{$label} =~ /^(\s*provider "[^"]+" \{.*?^\s*\})/msg;
            die "_qesap_cache_providers: no provider blocks found in $label lock file of $provider" unless @found;
            push @merged_blocks, @found;
        }
        my %seen;
        @merged_blocks = grep { my ($addr) = /^\s*provider "([^"]+)"/; !$seen{$addr}++ } @merged_blocks;
        my $merged = "# Merged by qesap_cache_releases: registry.opentofu.org entries from the\n"
          . "# release plus registry.terraform.io entries from \"terraform init\".\n"
          . "# Manual edits may be lost in future updates.\n\n"
          . join("\n\n", @merged_blocks) . "\n";

        my $merged_filename = "qesap_cache_${version}_${provider}_merged.lock.hcl";
        save_tmp_file($merged_filename, $merged);
        assert_script_run(sprintf('curl -fL "%s/files/%s" -o "%s"', autoinst_url, $merged_filename, $lock));
        record_info('QESAP cache', "Merged lock file for $provider ($version):\n$merged");
        assert_script_run("rm -rf $prov_dir/.terraform");

        upload_logs($init_log, failok => 1);
        assert_script_run("rm -f $release_lock $terraform_lock $init_log");
        record_info('QESAP cache', "Provider plugins baked for $provider ($version) in " . int(time() - $start) . " s");
    }

    # Sanity check: both registry subtrees must have been filled.
    assert_script_run("test -d $plugin_cache/registry.terraform.io");
    assert_script_run("test -d $plugin_cache/registry.opentofu.org");
}


=head3 qesap_get_roles_code
    Get the Ansible roles code from github.com/sap-linuxlab/community.sles-for-sap

    Keep in mind that to allow qe-sap-deployment to use roles from this repo,
    your config.yaml has to have a specific setting ansible::roles_path.
=cut

sub qesap_get_roles_code {
    my $official_repo = 'github.com/sap-linuxlab/community.sles-for-sap';
    my $roles_git_clone_log = '/tmp/git_clone_roles.txt';
    my %paths = _qesap_roles_paths();

    record_info('SLES4SAP Roles repo', 'Preparing community.sles-for-sap repository');

    enter_cmd("cd " . $paths{roles_dir});
    push(@log_files, $roles_git_clone_log);

    # Script from a release
    if (get_var('QESAP_ROLES_INSTALL_VERSION')) {
        die('community.sles-for-sap does not implement releases yet.');
    }
    else {
        # Get the code for the community.sles-for-sap by cloning its repository
        assert_script_run('git config --global http.sslVerify false', quiet => 1) if get_var('QESAP_INSTALL_GITHUB_NO_VERIFY');
        my $git_branch = get_var('QESAP_ROLES_INSTALL_GITHUB_BRANCH', 'main');

        my $git_repo = get_var('QESAP_ROLES_INSTALL_GITHUB_REPO', $official_repo);
        my $git_clone_cmd = join(' ', 'git clone',
            '--depth 1',
            "--branch $git_branch",
            'https://' . $git_repo,
            $paths{roles_dir});
        assert_script_run("set -o pipefail ; $git_clone_cmd |& tee $roles_git_clone_log", quiet => 1);
    }
}

=head3 qesap_yaml_replace

    Replaces yaml configuration file variables with parameters
    defined by OpenQA test code, yaml template or yaml schedule.
    Openqa variables need to be added as a hash
    with key/value pair inside %run_args{openqa_variables}.
    Example:
        my %variables;
        $variables{HANA_SAR} = get_required_var("HANA_SAR");
        $variables{HANA_CLIENT_SAR} = get_required_var("HANA_CLIENT_SAR");
        qesap_yaml_replace(openqa_variables=>\%variables);

=over

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_file_paths().

=back
=cut

sub qesap_yaml_replace {
    my (%args) = @_;
    my $variables = $args{openqa_variables};
    my %replaced_variables = ();
    my %paths = _qesap_get_file_paths(qesap_release => $args{qesap_release});
    push(@log_files, $paths{qesap_conf_trgt});

    for my $variable (keys %{$variables}) {
        $replaced_variables{"%" . $variable . "%"} = $variables->{$variable};
    }
    file_content_replace($paths{qesap_conf_trgt}, %replaced_variables);
    qesap_upload_logs();
}

=head3 qesap_execute

    qesap_execute(
        cmd => '<configure|terraform,|ansible>',
        logname => '<SOMENAME>.log.txt'
        [, verbose => 1, cmd_options => <cmd_options>] );

    Example:
        qesap_execute(cmd => 'terraform', logname => 'terraform_destroy.log.txt', cmd_options => '-d')
    result in:
        qesap.py terraform -d

    For the 'terraform' command, if the Terraform/OpenTofu plugin cache baked in the
    qe-sap-deployment cache exists (see qesap_cache_releases), qesap.py is run with
    TF_PLUGIN_CACHE_DIR pointing to it. In this way 'init' does not download the providers.
    Without the plugin cache (cache miss, no QESAP_INSTALL_VERSION, image without
    the providers baked) the command is unchanged.

    Execute qesap glue script commands. Check project documentation for available options:
    https://github.com/SUSE/qe-sap-deployment
    Function returns a two element array:
      - first element is an integer representing the execution result
      - second element is the file path of the execution log
    This function is not expected to internally die, any failure has to be handled by the caller.

=over

=item B<CMD> - qesap.py subcommand to run

=item B<LOGNAME> - filename of the log file. This file will be saved in `/tmp` folder

=item B<CMD_OPTIONS> - set of arguments for the qesap.py subcommand

=item B<VERBOSE> - activate verbosity in qesap.py. 0 is no verbosity (default), 1 is to enable verbosity

=item B<TIMEOUT> - max expected execution time, default 90sec

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_file_paths().

=back
=cut

sub qesap_execute {
    my (%args) = @_;
    foreach (qw(cmd logname)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $verbose = $args{verbose} ? "--verbose" : "";
    $args{cmd_options} //= '';
    $args{cmd_options} .= ' --numbered-logs' if $args{cmd} eq 'ansible';
    $args{timeout} //= bmwqemu::scale_timeout(90);

    my %paths = _qesap_get_file_paths(qesap_release => $args{qesap_release});
    my $exec_log = '/tmp/' . ($args{cmd} eq 'ansible' ? '00-ansible-' : '') . $args{logname};

    my @env;
    if ($args{cmd} eq 'terraform' && $paths{plugin_cache_dir} && script_run("test -d '$paths{plugin_cache_dir}'") == 0) {
        # The command is wrapped by script_retry() in the timeout utility, which
        # cannot exec a bare VAR=value prefix: 'env' carries the variable instead.
        push @env, 'env', "TF_PLUGIN_CACHE_DIR=$paths{plugin_cache_dir}";
        record_info('QESAP plugin cache', "Terraform providers from $paths{plugin_cache_dir}");
    }

    my $qesap_cmd = join(' ', @env, _qesap_py(), $paths{deployment_dir} . '/scripts/qesap/qesap.py',
        $verbose,
        '-c', $paths{qesap_conf_trgt},
        '-b', $paths{deployment_dir},
        $args{cmd},
        $args{cmd_options});

    push(@log_files, $exec_log);
    record_info("QESAP exec $args{cmd}", "Executing: \n$qesap_cmd \n\nlog to $exec_log");

    my $exec_rc = _qesap_venv_cmd_exec(
        cmd => $qesap_cmd,
        timeout => $args{timeout},
        log_file => $exec_log,
        progress => ($args{cmd} eq 'ansible' ? 10 : 0),
        venv => $paths{venv_dir});

    my @qesap_logs;

    # look for logs produced directly by the qesap.py
    my $qesap_log_find = 'find . -type f -name "*.log.txt"';
    foreach my $log (split(/\n/, script_output($qesap_log_find, proceed_on_failure => 1))) {
        push(@log_files, $log);
        # Also record them in a dedicated list
        # to be able to delete them as soon as they are uploaded.
        # It is needed to not create duplicated uploads
        # from different deployment stages (terraform, ansible, destroy, retry, ...)
        push(@qesap_logs, $log);
    }

    qesap_upload_logs();

    foreach (@qesap_logs) {
        enter_cmd("rm -f $_");
    }

    my @results = ($exec_rc, $exec_log);
    return @results;
}

=head3 qesap_terraform_conditional_retry

    qesap_terraform_conditional_retry(
        error_list => ['Fatal:'],
        logname => 'somefile.txt'
        [, verbose => 1, cmd_options => '--parallel 3', timeout => 1200, retries => 5, destroy => 1, delay_sec => 6, random_factor => 0.3] );

    Executes 'qesap.py ... terraform' and provides a robust retry mechanism for transient
    cloud provider errors. The primary motivation is to avoid a slow and brittle
    destroy-and-recreate cycle for sporadic issues, such as an Azure API timeout like
    "InternalExecutionError: An internal execution error occurred. Please retry later.".

    Upon detecting a recoverable error from the `error_list`, the function waits for a
    randomized backoff period and then re-executes the 'terraform plan' and 'apply'
    commands. This approach works because the 'plan' command implicitly refreshes the
    state from the cloud, detecting any drift or partially completed operations. This
    allows Terraform to intelligently correct the state on the next apply, rather than
    starting from scratch.

    The function returns its execution result in the same format as `qesap_execute`.

=over

=item B<ERROR_LIST> - list of error strings to search for in the log file. If any is found, it enables terraform retry

=item B<LOGNAME> - filename of the log file.

=item B<CMD_OPTIONS> - set of arguments for the qesap.py subcommand

=item B<TIMEOUT> - max expected execution time, default 90sec

=item B<RETRIES> - number of retries in case of expected error

=item B<VERBOSE> - activate verbosity in qesap.py. 0 is no verbosity (default), 1 is to enable verbosity

=item B<DESTROY> - destroy terraform before retrying terraform apply

=item B<DELAY_SEC> - seconds of delay before retry

=item B<RANDOM_FACTOR> - random factor for delay to avoid concurrent retries. 0 is no random factor, 1 is max random factor.

=back
=cut

sub qesap_terraform_conditional_retry {
    my (%args) = @_;
    foreach (qw(error_list logname)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    $args{timeout} //= bmwqemu::scale_timeout(90);
    $args{retries} //= 3;
    my $retries_count = $args{retries};
    $args{delay_sec} //= 60;
    $args{random_factor} //= 0.3;
    $args{random_factor} = 1 if $args{random_factor} > 1;
    $args{random_factor} = 0 if $args{random_factor} < 0;
    my %exec_args = (
        cmd => 'terraform',
        verbose => $args{verbose},
        timeout => $args{timeout},
        logname => $args{logname}
    );
    $exec_args{cmd_options} = $args{cmd_options} if $args{cmd_options};

    my @ret = qesap_execute(%exec_args);

    while ($retries_count > 0) {
        # Stop re-trying as soon as it PASS
        return @ret if ($ret[0] == 0);

        # Immediately fails if the output does not have one of the errors indicated by the caller
        return @ret if (!_qesap_file_find_strings(file => $ret[1], search_strings => $args{error_list}));
        record_info('DETECTED ERROR', "Retrying (left: $retries_count)");

        # Wait and retry terraform apply
        my $base = $args{delay_sec};
        my $fractional_diff = int($base * $args{random_factor});
        my $rand_delay = $fractional_diff ? (int(rand(2 * $fractional_diff + 1)) - $fractional_diff) : 0;
        my $sleep_sec = $base + $rand_delay;
        $sleep_sec = 0 if $sleep_sec < 0;
        record_info('BACKOFF', "Sleeping ${sleep_sec}s before retry");
        sleep $sleep_sec if $sleep_sec > 0;

        # Optionally destroy before retry
        if ($args{destroy}) {
            my @destroy_ret = qesap_execute(
                cmd => 'terraform',
                cmd_options => '-d',
                logname => "qesap_exec_terraform_destroy_before_retry$retries_count.log.txt",
                verbose => 1,
                timeout => 1200
            );
            return @destroy_ret if ($destroy_ret[0] != 0);
        }

        $exec_args{logname} = 'qesap_terraform_retry_' . ($args{retries} - $retries_count) . '.log.txt';
        @ret = qesap_execute(%exec_args);

        $retries_count--;
    }

    return @ret;
}

=head3 _qesap_file_find_strings

    Search for a list of strings in the Ansible log file.
    Returns 1 if any of the strings are found in the log file, 0 otherwise.

=over

=item B<FILE> - Path to the Ansible log file. (Required)

=item B<SEARCH_STRINGS> - Array of strings to search for in the log file. (Required)

=back
=cut

sub _qesap_file_find_strings {
    my (%args) = @_;
    foreach (qw(file search_strings)) {
        croak "Missing mandatory $_ argument" unless $args{$_};
    }

    for my $s (@{$args{search_strings}}) {
        my $ret = script_run("grep \"$s\" $args{file}");
        return 1 if $ret == 0;
    }
    return 0;
}

=head3 qesap_get_inventory

    Return the path of the generated inventory

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to qesap_get_terraform_dir(). When omitted,
QESAP_INSTALL_VERSION is read and 'latest' is resolved through GitHub.

=back
=cut

sub qesap_get_inventory {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    return join('/', qesap_get_terraform_dir(provider => $args{provider}, qesap_release => $args{qesap_release}), 'inventory.yaml');
}

=head3 qesap_get_nodes_number

Get the number of cluster nodes from the inventory.yaml

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=back
=cut

sub qesap_get_nodes_number {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    my $inventory = qesap_get_inventory(provider => $args{provider});
    my $yp = YAML::PP->new();

    my $inventory_content = script_output("cat $inventory");
    my $parsed_inventory = $yp->load_string($inventory_content);
    my $num_hosts = 0;
    while ((my $key, my $value) = each(%{$parsed_inventory->{all}->{children}})) {
        $num_hosts += keys %{$value->{hosts}};
    }
    return $num_hosts;
}

=head3 qesap_get_nodes_names

Get the cluster nodes' names from the inventory.yaml

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=back
=cut

sub qesap_get_nodes_names {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    my $inventory = qesap_get_inventory(provider => $args{provider});
    my $yp = YAML::PP->new();

    my $inventory_content = script_output("cat $inventory");
    my $parsed_inventory = $yp->load_string($inventory_content);
    my @hosts;
    while ((my $key, my $value) = each(%{$parsed_inventory->{all}->{children}})) {
        if (exists $value->{hosts}) {
            push @hosts, keys %{$value->{hosts}};
        }
    }
    return @hosts;
}

=head3 qesap_get_terraform_dir

    Return the path used by the qesap script as -chdir argument for terraform
    It is useful if test would like to call terraform

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_file_paths().

=back
=cut

sub qesap_get_terraform_dir {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    my %paths = _qesap_get_file_paths(qesap_release => $args{qesap_release});
    return join('/', $paths{terraform_dir}, lc $args{provider});
}

=head3 qesap_ansible_get_roles_dir

    Return the path where sap-linuxlab/community.sles-for-sap
    has been installed
=cut

sub qesap_ansible_get_roles_dir {
    my %paths = _qesap_roles_paths();
    return $paths{roles_dir_path};
}

=head3 qesap_prepare_env

    qesap_prepare_env(variables=>{dict with variables}, provider => 'aws');

    Prepare terraform environment.
    - creates file structures
    - pulls git repository
    - external configuration files
    - installs pip requirements and OS packages
    - generates configuration files with qesap script

    For variables example see 'qesap_yaml_replace'
    Returns only result, failure handling has to be done by calling method.

=over

=item B<PROVIDER> - Cloud provider name, used to optionally activate AWS credential code

=item B<REGION> - only needed when provider value is EC2

=item B<OPENQA_VARIABLES> -

=item B<ONLY_CONFIGURE> -

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. When omitted, QESAP_INSTALL_VERSION is read and
'latest' is resolved through GitHub once. Forwarded to the internal calls.

=back
=cut

sub qesap_prepare_env {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    croak "Missing mandatory argument 'region' when 'provider' is EC2" if (($args{provider} eq 'EC2') && !$args{region});

    my $install_version = $args{qesap_release} // qesap_resolve_install_version();
    my $variables = $args{openqa_variables} ? $args{openqa_variables} : _qesap_get_variables();
    my $provider_folder = lc $args{provider};
    my %paths = _qesap_get_file_paths(qesap_release => $install_version);
    die "Missing mandatory deployment_dir from _qesap_get_file_paths()" unless $paths{'deployment_dir'};
    die "Missing mandatory qesap_conf_trgt from _qesap_get_file_paths()" unless $paths{'qesap_conf_trgt'};

    # Option to skip straight to configuration
    unless ($args{only_configure}) {
        die "Missing mandatory qesap_conf_src from _qesap_get_file_paths()" unless $paths{'qesap_conf_src'};
        _qesap_create_folder_tree(qesap_release => $install_version);

        if ($install_version) {
            if (index($paths{deployment_dir}, QESAP_CACHE_ROOT . '/') == 0) {
                record_info('QESAP repo', "Using cached qe-sap-deployment code at $paths{deployment_dir}, skipping download");
            }
            else {
                record_info('QESAP cache miss', "no complete cache for $install_version, downloading");
                _qesap_get_deployment_code(deployment_dir => $paths{deployment_dir}, qesap_release => $install_version);
            }
        }
        else {
            _qesap_get_deployment_code(deployment_dir => $paths{deployment_dir});
        }
        qesap_get_roles_code();
        _qesap_pip_install(qesap_release => $install_version);
        # for the moment run it only conditionally
        # to allow this test code also to work with older
        # qe-sap-deployment versions
        _qesap_galaxy_install(qesap_release => $install_version) if (script_run("test -e $paths{deployment_dir}/requirements.yml") == 0);

        record_info('QESAP yaml', 'Preparing yaml config file');
        assert_script_run('curl -v -fL ' . $paths{qesap_conf_src} . ' -o ' . $paths{qesap_conf_trgt});
    }

    qesap_yaml_replace(openqa_variables => $variables, qesap_release => $install_version);
    push(@log_files, $paths{qesap_conf_trgt});

    record_info('QESAP conf', 'Generating all terraform and Ansible configuration files');
    my $terraform_tfvars = join('/',
        qesap_get_terraform_dir(provider => $args{provider}, qesap_release => $install_version),
        'terraform.tfvars');
    push(@log_files, $terraform_tfvars);
    my $hana_media = "$paths{deployment_dir}/ansible/playbooks/vars/hana_media.yaml";
    my $hana_vars = "$paths{deployment_dir}/ansible/playbooks/vars/hana_vars.yaml";
    my @exec_rc = qesap_execute(cmd => 'configure', logname => 'qesap_configure.log.txt', verbose => 1, qesap_release => $install_version);

    if ($args{provider} eq 'EC2') {
        my $data = get_credentials(url_suffix => 'aws.json');
        qesap_aws_create_config(region => $args{region});
        qesap_aws_create_credentials(
            conf_trgt => $paths{qesap_conf_trgt},
            key => $data->{access_key_id},
            secret => $data->{secret_access_key});
    }

    push(@log_files, $hana_media) if (script_run("test -e $hana_media") == 0);
    push(@log_files, $hana_vars) if (script_run("test -e $hana_vars") == 0);
    qesap_upload_logs(failok => 1);
    die("Qesap deployment returned non zero value during 'configure' phase.") if $exec_rc[0];
}

=head3 qesap_ansible_softfail

    qesap_ansible_softfail(logfile => '/tmp/ansible.log.txt' )

    Call record_soft_failure if a conventional message is detected in the ansible log
    from qe-sap-deployment (check the README of it).
    This function does not return anything.

=over

=item B<LOGFILE> - Filename of the log produced by 'qesap.py ansible'

=back
=cut

sub qesap_ansible_softfail {
    my (%args) = @_;
    croak 'Missing mandatory logfile argument' unless $args{logfile};
    # use grep as the log is huge
    my $ansible_output = script_output(
        'grep -E "\[OSADO\]\[softfail\] ([a-zA-Z]+#\S+)( .*)?" ' . $args{logfile},
        proceed_on_failure => 1);
    my $reference;
    my $description;
    foreach my $ansible_line (split /\n/, $ansible_output) {
        chomp $ansible_line;
        if ($ansible_line =~ qr/\[OSADO\]\[softfail\] ([a-zA-Z]+#\S+)( .*)?/) {
            # Using a variable named $reference is needed to pass test-soft_failure-no-reference.
            # Refer to CONTRIBUTING.md
            $reference = $1;
            $description = $2 ? ' - ' . $2 : '';
            record_soft_failure($reference . $description);
        }
    }
}

=head3 _qesap_ansible_get_playbook

    Download the playbook from the test code repo
    that is on the worker within the running JompHost.

=cut

sub _qesap_ansible_get_playbook {
    my (%args) = @_;
    croak 'Missing mandatory playbook argument' unless $args{playbook};
    if (script_run("test -e $args{playbook}")) {
        my $cmd = join(' ',
            'curl', '-v', '-fL',
            data_url("sles4sap/$args{playbook}"),
            '-o', $args{playbook});
        assert_script_run($cmd);
    }
}

=head3 qesap_ansible_cmd

    Use Ansible to run a command remotely on some or all
    the hosts from the inventory.yaml

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<CMD> - command to run remotely

=item B<USER> - user on remote host, default to 'cloudadmin'

=item B<FILTER> - filter hosts in the inventory

=item B<FAILOK> - if not set, Ansible failure result in die

=item B<HOST_KEYS_CHECK> - if set, add some extra argument to the Ansible call
                           to allow contacting hosts not in the  KnownHost list yet.
                           This enables the use of this api before the call to qesap.py ansible

=item B<TIMEOUT> - default 90 secs

=item B<VERBOSE> - enable verbosity, default is OFF

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths(). When omitted,
QESAP_INSTALL_VERSION is read and 'latest' is resolved through GitHub.

=back

Return the Ansible exit code, when it does not die.
=cut

sub qesap_ansible_cmd {
    my (%args) = @_;
    foreach (qw(provider cmd)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{user} //= 'cloudadmin';
    $args{filter} //= 'all';
    $args{timeout} //= bmwqemu::scale_timeout(90);
    $args{failok} //= 0;
    my $verbose = $args{verbose} ? ' -vv' : '';

    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    my $inventory = qesap_get_inventory(provider => $args{provider}, qesap_release => $args{qesap_release});
    record_info('Ansible cmd:', "Run on '$args{filter}' node\ncmd: '$args{cmd}'");

    my $ansible_cmd = join(' ',
        'ansible' . $verbose,
        $args{filter},
        '-i', $inventory,
        '-u', $args{user},
        '-b', '--become-user=root',
        '-a', "\"$args{cmd}\"");

    $ansible_cmd = $args{host_keys_check} ?
      join(' ', $ansible_cmd,
        '-e',
        "'ansible_ssh_common_args=\"-o UpdateHostKeys=yes -o StrictHostKeyChecking=accept-new\"'") :
      $ansible_cmd;

    my $ret = _qesap_venv_cmd_exec(cmd => $ansible_cmd, timeout => $args{timeout}, venv => $paths{venv_dir});

    die "cmd: $ansible_cmd ret: $ret" if ($ret && !$args{failok});
    return $ret;
}

=head3 qesap_ansible_script_output_file

    Use Ansible to run a command remotely and get the stdout.
    Command could be executed with elevated privileges

    qesap_ansible_script_output_file(cmd => 'crm status', provider => 'aws', host => 'vmhana01', root => 1);

    It uses playbook data/sles4sap/script_output.yaml

    1. ansible-playbook runs the playbook
    2. the playbook executes the command remotely and redirects the output to file, both remotely
    3. qesap_ansible_fetch_file downloads the file locally
    4. the file is read and stored to be returned to the caller

    Return is the local full path of the file containing the output of the
    remotely executed command.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<CMD> - command to run remotely

=item B<HOST> - filter hosts in the inventory

=item B<FILE> - result file name

=item B<REMOTE_PATH> - Path to save file in the remote (without file name)

=item B<OUT_PATH> - path to save result file locally (without file name)

=item B<USER> - user on remote host, default to 'cloudadmin'

=item B<ROOT> - 1 to enable remote execution with elevated user, default to 0

=item B<FAILOK> - if not set, Ansible failure result in die

=item B<VERBOSE> - 1 result in ansible-playbook to be called with '-vv', default is 0.

=item B<TIMEOUT> - max expected execution time, default 180sec.
    Same timeout is used both for the execution of script_output.yaml and for the fetch_file.
    Timeout of the same amount is started two times.

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths() and qesap_ansible_fetch_file().

=back
=cut

sub qesap_ansible_script_output_file {
    my (%args) = @_;
    foreach (qw(provider cmd host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{user} //= 'cloudadmin';
    $args{root} //= 0;
    $args{failok} //= 0;
    $args{timeout} //= bmwqemu::scale_timeout(180);
    $args{verbose} //= 0;
    my $verbose = $args{verbose} ? '-vv' : '';
    $args{remote_path} //= '/tmp/';
    $args{out_path} //= '/tmp/ansible_script_output/';
    $args{file} //= 'testout.txt';

    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    my $inventory = qesap_get_inventory(provider => $args{provider}, qesap_release => $args{qesap_release});
    my $playbook = 'script_output.yaml';
    _qesap_ansible_get_playbook(playbook => $playbook);

    my @ansible_cmd = ('ansible-playbook', $verbose, $playbook);
    push @ansible_cmd, ('-l', $args{host}, '-i', $inventory, '-u', $args{user});
    push @ansible_cmd, ('-b', '--become-user', 'root') if ($args{root});
    push @ansible_cmd, ('-e', qq("cmd='$args{cmd}'"),
        '-e', "out_file='$args{file}'", '-e', "remote_path='$args{remote_path}'");
    push @ansible_cmd, ('-e', "failok=yes") if ($args{failok});

    my $ret = _qesap_venv_cmd_exec(cmd => join(' ', @ansible_cmd),
        timeout => $args{timeout},
        venv => $paths{venv_dir});
    die "ret: $ret" if ($ret && !$args{failok});

    # Grab the file from the remote
    return qesap_ansible_fetch_file(provider => $args{provider},
        host => $args{host},
        failok => $args{failok},
        user => $args{user},
        root => $args{root},
        remote_path => $args{remote_path},
        out_path => $args{out_path},
        file => $args{file},
        timeout => $args{timeout},
        verbose => $args{verbose},
        qesap_release => $args{qesap_release});
}

=head3 qesap_ansible_script_output

    Return the output of a command executed on the remote machine via Ansible.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<CMD> - command to run remotely

=item B<HOST> - filter hosts in the inventory

=item B<USER> - user on remote host, default to 'cloudadmin'

=item B<ROOT> - 1 to enable remote execution with elevated user, default to 0

=item B<FAILOK> - if not set, Ansible failure result in die

=item B<TIMEOUT> - max expected execution time

=item B<FILE> - result file name

=item B<OUT_PATH> - path to save result file locally (without file name)

=item B<REMOTE_PATH> - Path to save file in the remote (without file name)

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to qesap_ansible_script_output_file().

=back
=cut

sub qesap_ansible_script_output {
    my (%args) = @_;
    foreach (qw(provider cmd host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{user} //= 'cloudadmin';
    $args{root} //= 0;
    $args{failok} //= 0;
    $args{remote_path} //= '/tmp/';
    $args{out_path} //= '/tmp/ansible_script_output/';
    $args{file} //= 'testout.txt';

    # Grab command output as file
    my $local_tmp = qesap_ansible_script_output_file(cmd => $args{cmd},
        provider => $args{provider},
        host => $args{host},
        failok => $args{failok},
        user => $args{user},
        root => $args{root},
        remote_path => $args{remote_path},
        out_path => $args{out_path},
        file => $args{file},
        timeout => $args{timeout},
        qesap_release => $args{qesap_release});
    # Print output and delete output file
    my $output = script_output("cat $local_tmp");
    enter_cmd("rm $local_tmp || echo 'Nothing to delete'");
    return $output;
}

=head3 _qesap_ansible_collect_logs

  Run a log collection playbook on all the hosts of a pattern: the playbook
  collects the log outputs into a tarball created on each remote system,
  which is then downloaded with Ansible.

    _qesap_ansible_collect_logs(provider => 'AZURE', host => 'hana',
        playbook => 'collect_logs.yaml', bundle => 'qesap_logs',
        logs => [ _qesap_cluster_log_cmds(provider => 'AZURE') ]);

  Playbooks with hardcoded commands (for example collect_hana_logs.yaml)
  need no C<logs> variable, pass C<logs => []>.

  The ansible-playbook invocation is typed on the SUT serial console, so the
  -e payload must stay short: a ~2.4 KB payload overflows the console screen
  buffer.

  1. ansible-playbook runs the playbook
  2. the playbook collects every command output in a work directory on each
     remote host and creates a tarball there
  3. _qesap_fetch_and_upload downloads the tarballs locally and uploads them

  Collecting the logs on the remote hosts keeps them out of the Ansible
  control node memory.

  Return the local paths of the downloaded tarballs.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<HOST> - filter hosts in the inventory, it can match more than one host

=item B<PLAYBOOK> - playbook file name in data/sles4sap/

=item B<BUNDLE> - tarball base name without .tar.gz. The tarball name
also has the inventory name of the host.

=item B<LOGS> - arrayref of {cmd, file} pairs for the C<logs> extra variable,
for example the return of C<_qesap_cluster_log_cmds>. Pass an empty arrayref
for playbooks with hardcoded commands.

=back
=cut

sub _qesap_ansible_collect_logs {
    my (%args) = @_;
    foreach (qw(provider host playbook bundle logs)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $inventory = qesap_get_inventory(provider => $args{provider});
    _qesap_ansible_get_playbook(playbook => $args{playbook});
    my %paths = _qesap_get_paths();

    my $file = ANSIBLE_HOSTNAME . "-$args{bundle}.tar.gz";
    my %vars = (bundle => "/tmp/$file");
    $vars{logs} = $args{logs} if @{$args{logs}};
    my $variables = encode_json(\%vars);

    my @ansible_cmd = ('ansible-playbook', $args{playbook}, '-l', $args{host}, '-i', $inventory,
        '-u', 'cloudadmin', '-b', '--become-user', 'root', '-e', "'$variables'");

    # Log collection is best effort: never die, the caller decides what to do
    _qesap_venv_cmd_exec(cmd => join(' ', @ansible_cmd), timeout => bmwqemu::scale_timeout(1200),
        venv => $paths{venv_dir});

    return _qesap_fetch_and_upload(
        provider => $args{provider},
        host => $args{host},
        failok => 1,
        remote_path => '/tmp/',
        file => $file);
}

=head3 _qesap_fetch_and_upload

  Download a file from each host that matches the host pattern,
  then upload the downloaded files to openQA.
  It takes the same arguments as qesap_ansible_fetch_file.

  Return the local paths of the downloaded files.

=over

=item B<FILE> - remote file name. It has the inventory name of the host in it,
as C<ANSIBLE_HOSTNAME>, so each host has a different file.

=back
=cut

sub _qesap_fetch_and_upload {
    my (%args) = @_;
    croak 'Missing mandatory file argument' unless $args{file};
    my $out_path = '/tmp/ansible_script_output/';
    my $hostname = ANSIBLE_HOSTNAME;
    (my $local_files = $out_path . $args{file}) =~ s/\Q$hostname\E/*/;

    # Remove the files of a previous collection
    script_run("rm -f $local_files");
    qesap_ansible_fetch_file(%args, root => 1, out_path => $out_path);
    # On the serial terminal, ls can put more than one file in a line
    my @files = split(' ', script_output("ls $local_files 2>/dev/null", proceed_on_failure => 1));
    upload_logs($_, failok => 1) foreach @files;
    return @files;
}

=head3 qesap_ansible_fetch_file

    Use Ansible to fetch a file from remote.
    Command could be executed with elevated privileges

    qesap_ansible_fetch_file(provider => 'aws', host => 'vmhana01', root => 1);

    It uses playbook data/sles4sap/fetch_file.yaml

    1. ansible-playbook run the playbook
    3. the playbook download the file locally
    4. the file is read and stored to be returned to the caller

    Return the local path of the downloaded file.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<HOST> - filter hosts in the inventory

=item B<REMOTE_PATH> - path to find file in the remote (without file name)

=item B<USER> - user on remote host, default to 'cloudadmin'

=item B<ROOT> - 1 to enable remote execution with elevated user, default to 0

=item B<FAILOK> - if not set, Ansible failure result in die

=item B<TIMEOUT> - max expected execution time, default 180sec

=item B<FILE> - file name of the local copy of the file

=item B<OUT_PATH> - path to save file locally (without file name)

=item B<VERBOSE> - 1 result in ansible-playbook to be called with '-vv', default is 0.

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths().

=back
=cut

sub qesap_ansible_fetch_file {
    my (%args) = @_;
    foreach (qw(provider host remote_path)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{user} //= 'cloudadmin';
    $args{root} //= 0;
    $args{failok} //= 0;
    $args{timeout} //= bmwqemu::scale_timeout(180);
    $args{out_path} //= '/tmp/ansible_script_output/';
    $args{file} //= 'testout.txt';
    $args{verbose} //= 0;
    my $verbose = $args{verbose} ? '-vv' : '';

    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    my $inventory = qesap_get_inventory(provider => $args{provider}, qesap_release => $args{qesap_release});
    my $fetch_playbook = 'fetch_file.yaml';

    _qesap_ansible_get_playbook(playbook => $fetch_playbook);

    my @ansible_fetch_cmd = ('ansible-playbook', $verbose, $fetch_playbook);
    push @ansible_fetch_cmd, ('-l', $args{host}, '-i', $inventory);
    push @ansible_fetch_cmd, ('-u', $args{user});
    push @ansible_fetch_cmd, ('-b', '--become-user', 'root') if ($args{root});
    push @ansible_fetch_cmd, ('-e', "local_path='$args{out_path}'",
        '-e', "remote_path='$args{remote_path}'",
        '-e', "file='$args{file}'");
    push @ansible_fetch_cmd, ('-e', "failok=yes") if ($args{failok});

    my $ret = _qesap_venv_cmd_exec(
        cmd => join(' ', @ansible_fetch_cmd),
        timeout => $args{timeout},
        venv => $paths{venv_dir});
    die "ret: $ret" if ($ret && !$args{failok});

    # reflect the same logic implement in the playbook
    return $args{out_path} . $args{file};
}

=head3 qesap_ansible_reg_module

    Compose the ansible-playbook argument for the registration.yaml playbook,
    about an additional module registration

    -e sles_modules='[{"key":"SLES-LTSS-Extended-Security/12.5/x86_64","value":"*******"}]'

    Known limitation is that registration.yaml supports multiple modules to be registered,
    this code only supports one.

=over
=item B<reg> - name and reg_code for the additional extension to register.
                This argument is a two element comma separated list string.
                Like: 'SLES-LTSS-Extended-Security/12.5/x86_64,123456789'
                First string before the comma has to be a valid SCC extension name, later used by Ansible
                as argument for SUSEConnect or registercloudguest argument.
                Second string has to be valid registration code for the particular extension.

=back
=cut

sub qesap_ansible_reg_module {
    my (%args) = @_;
    croak 'Missing mandatory "reg" argument' unless $args{reg};
    my @reg_args = split(/,/, $args{reg});
    die "Missing reg_code for '$reg_args[0]'" if (@reg_args != 2);
    return "-e sles_modules='[{" .
      "\"key\":\"$reg_args[0]\"," .
      "\"value\":\"$reg_args[1]\"}]'";
}

=head3 qesap_remote_hana_public_ips

    Return a list of the public IP addresses of the systems
    deployed by qe-sap-deployment, as reported by C<terraform output>.
    Needs to run after C<qesap_execute(cmd => 'terraform');> call.

=cut

sub qesap_remote_hana_public_ips {
    my $tfdir = qesap_get_terraform_dir(provider => get_required_var('PUBLIC_CLOUD_PROVIDER'));
    my $data = decode_json(script_output "terraform -chdir=$tfdir output -json");
    return @{$data->{hana_public_ip}->{value}};
}

=head3 qesap_wait_for_ssh

  Probe specified port on the remote host each 5sec till response.
  Return -1 in case of timeout
  Return total time of retry loop in case of pass.

=over

=item B<HOST> - IP of the host to probe

=item B<TIMEOUT> - time to wait before to give up, default is 10mins

=item B<PORT> - port to probe, default is 22

=back
=cut

sub qesap_wait_for_ssh {
    my (%args) = @_;
    croak 'Missing mandatory host argument' unless $args{host};
    $args{timeout} //= bmwqemu::scale_timeout(600);
    $args{port} //= 22;

    my $start_time = time();
    my $check_port = 1;

    # Looping until reaching timeout or passing two conditions :
    # - SSH port 22 is reachable
    # - journalctl got message about reaching one of certain targets
    my $cmd = join(' ', 'nc', '-vz', '-w', '1', $args{host}, $args{port});
    while ((my $duration = time() - $start_time) < $args{timeout}) {
        return $duration if (script_run($cmd, quiet => 1) == 0);
        sleep 5;
    }

    return -1;
}

=head3 qesap_upload_crm_report

    Run crm report on a host and upload the resulting tarball to openqa

    Stale artifacts left by previous collections are removed before and after
    the run, so an uploaded tarball always comes from the current collection.
    When no fresh artifact is produced (for example the host is unreachable)
    nothing is uploaded and the miss is only recorded: log collection is best
    effort and never fails the test.

=over

=item B<HOST> - hosts to get the report from, as an Ansible host pattern

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<FAILOK> - if not set, Ansible failure result in die

=back
=cut

sub qesap_upload_crm_report {
    my (%args) = @_;
    foreach (qw(provider host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{failok} //= 0;

    my $log_filename = ANSIBLE_HOSTNAME . '-crm_report';
    my $crm_log = "/var/log/$log_filename";
    my $crm_log_postfix = is_sle('15+') ? 'tar.gz' : 'tar.bz2';
    my $crm_log_file = "$log_filename.$crm_log_postfix";
    my $report_opt = !is_sle('12-sp4+') ? '-f0' : '';
    # Remove any stale artifact first: crm report refuses to overwrite an
    # existing tarball, and a leftover would otherwise be fetched and uploaded.
    qesap_ansible_cmd(cmd => "rm -f /var/log/$crm_log_file",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        failok => $args{failok});
    qesap_ansible_cmd(cmd => "crm report $report_opt -E /var/log/ha-cluster-bootstrap.log $crm_log",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        verbose => 1,
        timeout => bmwqemu::scale_timeout(180),
        failok => $args{failok});
    my @files = _qesap_fetch_and_upload(provider => $args{provider},
        host => $args{host},
        failok => $args{failok},
        remote_path => '/var/log/',
        file => $crm_log_file,
        verbose => 1);
    # Best effort: log the miss, never fail the test over log collection
    record_info('crm report', "$args{host}: collection failed, no artifact uploaded") unless @files;
    # Clean up after ourselves so the next collection point starts from a clean slate
    qesap_ansible_cmd(cmd => "rm -f /var/log/$crm_log_file",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        failok => $args{failok});
}

=head3 _qesap_upload_supportconfig_logs

    Generate supportconfig log on a host and upload the resulting tarball to openqa

=over

=item B<HOST> - hosts to get the report from, as an Ansible host pattern

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<FAILOK> - if not set, Ansible failure result in die

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to the qesap_ansible_* helpers.

=back
=cut

sub _qesap_upload_supportconfig_logs {
    my (%args) = @_;
    foreach (qw(provider host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{failok} //= 0;

    my $log_filename = ANSIBLE_HOSTNAME . '-supportconfig_log';

    qesap_ansible_cmd(cmd => "sudo supportconfig -R /var/tmp -B $log_filename -x AUDIT",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        verbose => 1,
        timeout => bmwqemu::scale_timeout(1200),
        failok => $args{failok},
        qesap_release => $args{qesap_release});
    qesap_ansible_cmd(cmd => "sudo chmod 755 /var/tmp/scc_$log_filename.txz",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        verbose => 1,
        timeout => bmwqemu::scale_timeout(60),
        failok => $args{failok},
        qesap_release => $args{qesap_release});
    _qesap_fetch_and_upload(provider => $args{provider},
        host => $args{host},
        failok => $args{failok},
        remote_path => '/var/tmp/',
        file => "scc_$log_filename.txz",
        verbose => 1,
        qesap_release => $args{qesap_release});
}

=head3 _qesap_cluster_log_cmds

  List of commands to collect logs from a deployed cluster.
  HANA runtime diagnostics (trace logs, replication state, process list)
  are collected separately by the collect_hana_logs.yaml playbook, see
  C<_qesap_ansible_collect_logs>.

  Return a list of hashrefs with C<cmd> and C<file> keys, ready to be
  passed as the C<logs> argument of C<_qesap_ansible_collect_logs>.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=back
=cut

sub _qesap_cluster_log_cmds {
    my (%args) = @_;
    croak "Missing mandatory 'provider' argument" unless $args{provider};
    # Many logs does not need to be in this list as collected with `crm report` as:
    # `crm status`, `crm configure show`, `journalctl -b`,
    # `systemctl status sbd`, `corosync.conf` and `csync2`
    # `lsblk`, `lsscsi` and `/var/log/cloudregister` are not collected here
    # as already part of the supportconfig tarball.
    my @log_list = (
        {
            cmd => 'cat /var/tmp/hdbinst.log',
            file => 'hdbinst.log.txt',
        },
        {
            cmd => '(cd /var/tmp ; tar -zcf - hdb_* *.trc)',
            file => 'hdb_hdblcm_install.tar.gz',
        },
        {
            cmd => 'cat /var/tmp/hdblcm.log',
            file => 'hdblcm.log.txt',
        },
        {
            cmd => 'cat /var/log/zypper.log',
            file => 'zypper.log.txt',
        },
        {
            cmd => 'cat /var/log/zypp/history',
            file => 'zypp.history.txt',
        },
        {
            cmd => 'rpm -qa',
            file => 'rpm-qa.txt',
        },
        {
            cmd => 'cat /tmp/hdblcm_before_jinja.cfg',
            file => 'hdblcm_before_jinja.cfg.txt'
        },
        {
            cmd => 'cat /tmp/hdblcm_template.j2',
            file => 'hdblcm_template.j2.txt'
        },
        {
            cmd => 'cat /tmp/hdblcm_processed_configfile.cfg',
            file => 'hdblcm_processed_configfile.cfg.txt'
        }
    );
    if ($args{provider} eq 'EC2') {
        push @log_list, {
            cmd => 'cat ~/.aws/config',
            file => 'aws_config.txt',
        };
    }
    elsif ($args{provider} eq 'AZURE') {
        push @log_list, {
            cmd => 'cat /var/log/cloud-init.log',
            file => 'azure_cloud_init_log.txt',
        };
    }
    return @log_list;
}

=head3 qesap_cluster_logs

  Collect logs from a deployed cluster.
  This is about logs generated remotely on the HANA nodes of the inventory,
  each step runs on all of them in the same Ansible call.
  `crm report` collection is part of this function,
  it is skipped if the HANA hosts have no cluster configuration,
  see C<_qesap_cluster_configured>.

  Every host produces two tarballs, both created on the remote host and
  downloaded with Ansible, see C<_qesap_ansible_collect_logs>:
  <host>-qesap_logs.tar.gz with the install-time/cluster logs and
  <host>-hana_logs.tar.gz with the HANA runtime diagnostics.

=cut

sub qesap_cluster_logs {
    my $provider = get_required_var('PUBLIC_CLOUD_PROVIDER');
    my $inventory = qesap_get_inventory(provider => $provider);

    # return != 0 means no inventory
    return if (script_run("test -e $inventory", 60));
    # One check for all the HANA hosts, before the collection
    my $cluster_configured = _qesap_cluster_configured(provider => $provider, host => 'hana');
    record_info('Unreachable', 'Not all the HANA hosts are reachable, no cluster logs from them', result => 'fail')
      unless _qesap_host_is_reachable(provider => $provider, host => 'hana');

    _qesap_ansible_collect_logs(provider => $provider, host => 'hana',
        playbook => 'collect_logs.yaml', bundle => 'qesap_logs',
        logs => [_qesap_cluster_log_cmds(provider => $provider)]);

    # HANA runtime diagnostics: dedicated playbook with hardcoded commands,
    # so its ansible-playbook invocation stays short enough for the serial
    # console (see _qesap_ansible_collect_logs).
    _qesap_ansible_collect_logs(provider => $provider, host => 'hana',
        playbook => 'collect_hana_logs.yaml', bundle => 'hana_logs', logs => []);

    # Upload crm report
    qesap_upload_crm_report(host => 'hana', provider => $provider, failok => 1) if $cluster_configured;

    # Collect logs in iscsi service node if there is.
    qesap_save_y2logs(provider => $provider, host => 'iscsi[0]', failok => 1)
      if (script_run("grep -q 'iscsi' $inventory") == 0);

    if ($provider eq 'AZURE') {
        my @diagnostic_logs = qesap_az_diagnostic_log();
        push(@log_files, $_) foreach (@diagnostic_logs);
        qesap_upload_logs();
    }
}

=head3 qesap_failure_log_collection

    Shared body for the post_fail_hook of the non-fatal test_* modules.
    It does not call SUPER::post_fail_hook: for PUBLIC_CLOUD_SLES4SAP that
    would destroy the deployment, and the following test_ modules would
    fail because there are no VMs left. It only collects the logs;
    the destroy test module (always_run) destroys the deployment.

    1. stops a command that can still run on the serial terminal
    2. collects the cluster logs
    3. uploads the local logs

=cut

sub qesap_failure_log_collection {
    # Stop a command that can still run on the serial terminal.
    type_string('', terminate_with => 'ETX');
    qesap_cluster_logs();
    qesap_upload_logs();
}

=head3 _qesap_cluster_configured

    _qesap_cluster_configured(provider => 'AZURE', host => 'hana');

  Check on the hosts if they have a cluster configuration.
  The check uses the hosts, not the job settings: a deployment can fail
  before the cluster setup.

  Ansible exit code of the check:
    0: all the hosts have a cluster configuration.
    2: one or more reachable hosts have no cluster configuration.
    4: one or more hosts are unreachable. Ansible gives 4 also if a reachable
       host has no cluster configuration, so the result is not certain.
       Return 1: the reachable cluster nodes can have a report,
       for example after a fence.
    other values: an Ansible error, for example no host in the pattern.

  Return 1 for exit code 0 or 4, 0 for all other exit codes.

=over

=item B<PROVIDER> - Cloud provider name, used to find the inventory

=item B<HOST> - hosts to check, as an Ansible host pattern

=back
=cut

sub _qesap_cluster_configured {
    my (%args) = @_;
    foreach (qw(provider host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    my $ret = qesap_ansible_cmd(cmd => 'test -e /etc/corosync/corosync.conf',
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        failok => 1);
    return ($ret == 0 || $ret == 4) ? 1 : 0;
}

=head3 qesap_save_y2logs

  Collect y2logs from nodes of a deployed cluster

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=item B<HOST> - node of a deployed cluster

=back
=cut

sub qesap_save_y2logs {
    my (%args) = @_;
    foreach (qw(provider host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{failok} //= 0;

    my $log_filename = "$args{host}-y2logs.tar.gz";

    $log_filename =~ s/[\[\]"]//g;

    qesap_ansible_cmd(cmd => "sudo save_y2logs /tmp/$log_filename",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        verbose => 1,
        timeout => bmwqemu::scale_timeout(7200),
        failok => $args{failok});
    qesap_ansible_cmd(cmd => "sudo chmod 755 /tmp/$log_filename",
        provider => $args{provider},
        filter => "\"$args{host}\"",
        host_keys_check => 1,
        verbose => 1,
        timeout => bmwqemu::scale_timeout(7200),
        failok => $args{failok});
    my $local_path = qesap_ansible_fetch_file(provider => $args{provider},
        host => $args{host},
        failok => $args{failok},
        root => 1,
        remote_path => '/tmp/',
        out_path => '/tmp/ansible_script_output/',
        file => "$log_filename",
        verbose => 1);
    upload_logs($local_path, failok => 1);
}

=head3 _qesap_host_is_reachable

    _qesap_host_is_reachable(provider => 'aws', host => 'hana[0]');

Quick reachability probe for the inventory hosts of a pattern via Ansible ping.

Dies if mandatory arguments are missing.
Returns 1 if all the hosts answer Ansible ping within timeout, 0 otherwise.

=over

=item B<provider> - cloud provider, same format as PUBLIC_CLOUD_PROVIDER

=item B<host> - host in the inventory

=item B<user> - user on remote host, default to 'cloudadmin'

=item B<inventory> - optional, ansible inventory file path

=item B<venv> - optional, Python virtualenv path. When not given, the default one
for the deployment folder is used.

=item B<qesap_release> - optional resolved qe-sap-deployment release, forwarded to
_qesap_get_paths() when the paths have to be computed.

=item B<timeout> - optional, default 60s (scaled)

=item B<retry> - optional, default 2

=back
=cut

sub _qesap_host_is_reachable {
    my (%args) = @_;
    foreach (qw(provider host)) { croak "Missing mandatory $_ argument" unless $args{$_}; }
    $args{user} //= 'cloudadmin';
    my %paths;
    unless ($args{inventory} && $args{venv}) {
        %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    }
    $args{inventory} //= qesap_get_inventory(provider => $args{provider}, qesap_release => $args{qesap_release});
    $args{venv} //= $paths{venv_dir};
    $args{timeout} //= bmwqemu::scale_timeout(60);
    $args{retry} //= 2;

    my $ansible_cmd = join(' ',
        'ansible', qq("$args{host}"),
        '-i', $args{inventory},
        '-u', $args{user},
        '-m', 'ping');

    my $ret = _qesap_venv_cmd_exec(cmd => $ansible_cmd, timeout => $args{timeout}, retry => $args{retry}, venv => $args{venv});
    record_info('Reachability', "Host $args{host} " . ($ret ? 'unreachable' : 'reachable'));
    return $ret == 0 ? 1 : 0;
}

=head3 qesap_supportconfig_logs

  Collect supportconfig logs from all HANA nodes of a deployed cluster

=over

=item B<PROVIDER> - Cloud provider name using same format of PUBLIC_CLOUD_PROVIDER setting

=item B<INVENTORY> - Ansible inventory if available

=item B<QESAP_RELEASE> - optional resolved qe-sap-deployment release (e.g. 2.6.15), or undef to skip the
cache lookup entirely. Forwarded to _qesap_get_paths() and _qesap_upload_supportconfig_logs().

=back
=cut

sub qesap_supportconfig_logs {
    my (%args) = @_;
    croak "Missing mandatory argument 'provider'" unless $args{provider};
    my %paths = _qesap_get_paths(qesap_release => $args{qesap_release});
    $args{inventory} //= qesap_get_inventory(provider => $args{provider}, qesap_release => $args{qesap_release});

    # return != 0 means no inventory
    return if (script_run("test -e $args{inventory}", 60));
    record_info('Unreachable', 'Not all the HANA hosts are reachable, no supportconfig logs from them', result => 'fail')
      unless _qesap_host_is_reachable(provider => $args{provider}, host => 'hana',
        inventory => $args{inventory}, venv => $paths{venv_dir});
    _qesap_upload_supportconfig_logs(host => 'hana', provider => $args{provider},
        failok => 1, qesap_release => $args{qesap_release});
}

=head3 qesap_calculate_deployment_name

Compose the deployment name. It always has the JobId

=over

=item B<PREFIX> - optional substring prepend in front of the job id

=back
=cut

sub qesap_calculate_deployment_name {
    my ($prefix) = @_;
    my $id = get_current_job_id();
    croak "Failed to retrieve current job ID from OpenQA API (mmapi whoami call failed). "
      unless defined $id;
    return $prefix ? $prefix . $id : $id;
}

=head3 qesap_aws_filter_query

    Generic function to compose a aws cli command with:
      - `aws ec2` something
      - use both `filter` and `query`
      - has text output

=cut

sub qesap_aws_filter_query {
    my (%args) = @_;
    foreach (qw(cmd filter query)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $cmd = join(' ', 'aws ec2', $args{cmd},
        '--filters', $args{filter},
        '--query', $args{query},
        '--output text');
    return script_output($cmd);
}

=head3 qesap_add_server_to_hosts

    Adds a 'ip -> name' pair in the end of /etc/hosts in the hosts

=over

=item B<IP> - ip of server to add to hosts

=item B<NAME> - name of server to add to hosts

=back
=cut

sub qesap_add_server_to_hosts {
    my (%args) = @_;
    foreach (qw(ip name)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $provider = get_required_var('PUBLIC_CLOUD_PROVIDER');
    qesap_ansible_cmd(cmd => "sed -i '\\\$a $args{ip} $args{name}' /etc/hosts",
        provider => $provider,
        host_keys_check => 1,
        verbose => 1);
    qesap_ansible_cmd(cmd => "cat /etc/hosts",
        provider => $provider,
        verbose => 1);
}

=head3 qesap_import_instances

    Downloads assets required for re-using infrastructure from previously exported test.
    qesap_import_instances(<$test_id>)

=over

=item B<$test_id> - OpenQA test ID from a test previously run with "QESAP_DEPLOYMENT_IMPORT=1" and
                    infrastructure still being up and running

=back
=cut

sub qesap_import_instances {
    my ($test_id) = @_;
    die("OpenQA test ID must be a number. Parameter 'QESAP_DEPLOYMENT_IMPORT' must contain ID of previously exported test")
      unless looks_like_number($test_id);

    my $inventory_file = qesap_get_inventory(provider => get_required_var('PUBLIC_CLOUD_PROVIDER'));
    my %files = ('id_rsa' => '/root/.ssh/',
        'id_rsa.pub' => '/root/.ssh/',
        basename($inventory_file) => dirname($inventory_file) . '/');
    my $test_url = join('', 'http://', get_required_var('OPENQA_URL'), '/tests/', $test_id);

    assert_script_run('mkdir -m700 /root/.ssh');
    assert_script_run('mkdir -p ' . dirname($inventory_file));

    foreach my $key (keys %files) {
        assert_script_run(join(' ', 'curl -v -fL', $test_url . '/file/' . $key, '-o', $files{$key} . $key),
            fail_message => "Failed to download file log data '$key' from test '$test_url'");
        record_info('IMPORT', "File '$key' imported from test '$test_url'");
    }
    assert_script_run('chmod -R 600 /root/.ssh/');
}

=head3 qesap_export_instances

    Downloads assets required for re-using infrastructure from previously exported test.
    qesap_export_instances()

=cut

sub qesap_export_instances {
    my @upload_files = (
        qesap_get_inventory(provider => get_required_var('PUBLIC_CLOUD_PROVIDER')),
        '/root/.ssh/id_rsa',
        '/root/.ssh/id_rsa.pub');

    upload_logs($_, log_name => basename($_)) for @upload_files;
    record_info('EXPORT',
        "SSH keys and instances data uploaded to test results:\n" . join("\n", @upload_files));
}

=head3 qesap_aws_delete_leftover_tgw_attachments

    Delete leftover peering resources for AWS jobs that finished without cleaning up.
    This only works for resources created by jobs that run on the same openqa server
    that the current job is running on.

=over

=item B<MIRROR_TAG> - tag of the IBS Mirror

=back
=cut

sub qesap_aws_delete_leftover_tgw_attachments {
    my (%args) = @_;
    return 0 unless $args{mirror_tag};

    my $available_attachments = qesap_aws_get_tgw_attachments(%args);

    return 1 unless ref($available_attachments) eq 'ARRAY' && @$available_attachments;
    record_info('AWS PEERING CLEANUP', 'Starting leftover peering cleanup (AWS)');

    foreach my $att (@$available_attachments) {
        # The name is set by Terraform during the attachment creation
        # The name includes the id of the openqa job that created the resources.
        my $name = $att->{Name} // '';
        # This is the tgw-attachment id
        my $id = $att->{Id} // next;

        # Here the openqa job id is extracted from the name
        next unless $name =~ /(\d+)-tgw-attach$/;
        my $job_id = $1;
        # If the job is finished, the resources are leftovers and must be purged.
        next unless qesap_is_job_finished(job_id => $job_id);

        record_info('LEFTOVER TGW ATTACHMENT', "Attachment " . $name . "'s job has finished, deleting");

        qesap_aws_delete_transit_gateway_vpc_attachment(
            id => $id,
            wait => 0
        );
    }
    return 1;
}

=head3 qesap_terraform_ansible_deploy_retry

    qesap_terraform_ansible_deploy_retry( error_log=>$error_log )
        error_log - ansible error log file name

    Retry to deploy terraform + ansible. This function is only expected to be called if a previous `qesap.py`
    execution returns a non zero exit code. If this function is called after a successful execution,
    the _qesap_ansible_error_detection will not find anything wrong in the log, wrongly concluding that
    an unknown error is in the log and skipping the retry and this function will return 1..
    Return 0: this function manage the failure properly, perform a retry and retry was a successful deployment
    Return 1: something went wrong or this function does not know what to do with the failure

=over

=item B<ERROR_LOG> - error log filename

=item B<PROVIDER> - cloud provider name as from PUBLIC_CLOUD_PROVIDER setting

=back
=cut

sub qesap_terraform_ansible_deploy_retry {
    my (%args) = @_;
    foreach (qw(error_log provider)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $detected_error = _qesap_ansible_error_detection(error_log => $args{error_log});
    record_info('qesap_terraform_ansible_deploy_retry', "detected error:$detected_error");
    my @ret;
    # 3: no sudo password
    if ($detected_error eq 3) {
        @ret = qesap_execute(cmd => 'ansible',
            logname => 'qesap_ansible_retry.log.txt',
            timeout => 3600);
        die "'qesap.py ansible' return: $ret[0]" if ($ret[0]);
        record_info('ANSIBLE RETRY PASS');
        $detected_error = 0;
    }
    # 2: reboot timeout
    elsif ($detected_error eq 2) {
        if ($args{provider} eq 'AZURE') {
            my @diagnostic_logs = qesap_az_diagnostic_log();
            foreach (@diagnostic_logs) {
                push(@log_files, $_);
                qesap_upload_logs();
            }
        }

        # Do cleanup before redeploy: perform terraform destroy, catch and ignore any error.
        # This is useful when doing cleanup before retry in case of
        # Ansible failed on 'Timed out waiting for last boot time check'
        # Do not attempt a 'ansible' cleanup after a 'Timed out waiting for last boot time check':
        # the SSH will be disconnected. For example, ansible SSH reports '"msg": "Timeout (12s) waiting for privilege escalation prompt: "'.
        # Terraform destroy can be executed in any case
        @ret = qesap_execute(
            cmd => 'terraform',
            cmd_options => '-d',
            timeout => 1200,
            logname => 'qesap_terraform_destroy_retry.log.txt');
        if ($ret[0] == 0) {
            diag("Terraform cleanup attempt #  PASSED.");
            record_info("Clean Terraform", 'Terraform cleanup PASSED.');
        }
        else {
            diag("Terraform cleanup attempt #  FAILED.");
            record_info('Cleanup FAILED', "Cleanup terraform FAILED", result => 'fail');
        }

        # Re-deploy from scratch
        @ret = qesap_execute(
            cmd => 'terraform',
            verbose => 1,
            logname => 'qesap_terraform_retry.log.txt',
            timeout => 1800
        );
        die "'qesap.py terraform' return: $ret[0]" if ($ret[0]);
        @ret = qesap_execute(
            cmd => 'ansible',
            verbose => 1,
            logname => 'qesap_ansible_retry.log.txt',
            timeout => 3600
        );
        if ($ret[0]) {
            die "'qesap.py ansible' return: $ret[0]";
        }
        record_info('ANSIBLE RETRY PASS');
        $detected_error = 0;
    }
    else {
        # _qesap_ansible_error_detection return:
        # - 0 (unknown error),
        # - 1 (generic fatal, not something we can solve by retry) or something else...
        # Mark both as a failure in the retry, allowing error to be propagated.
        $detected_error = 1;
    }
    return $detected_error;
}

=head3 _qesap_ansible_error_detection

    _qesap_ansible_error_detection( error_log=>$error_log )

    Inspect the provided Ansible log and search for known issue in the log
    Also provide a nice record_info to summarize the error
    Return:
     - 0: unable to detect errors
     - 1: generic fatal error
     - 2: reboot timeout
     - 3: no sudo password

=over

=item B<ERROR_LOG> - error log filename

=back
=cut

sub _qesap_ansible_error_detection {
    my (%args) = @_;
    croak 'Missing mandatory error_log argument' unless $args{error_log};
    my $error_message = '';
    my $ret_code = 0;

    if (_qesap_file_find_strings(file => $args{error_log},
            search_strings => ['Missing sudo password'])) {
        $error_message = 'MISSING SUDO PASSWORD';
        $ret_code = 3;
    }
    elsif (_qesap_file_find_strings(file => $args{error_log},
            search_strings => ['Timed out waiting for last boot time check'])) {
        $error_message = 'REBOOT TIMEOUT';
        $ret_code = 2;
    }
    else {
        my $ansible_fatal = script_output("grep -A30 'fatal:' $args{error_log} | cut -c-200",
            proceed_on_failure => 1);
        my $ansible_failed = script_output("grep -A30 'failed: \\[' $args{error_log} | cut -c-200",
            proceed_on_failure => 1);
        $error_message .= "Ansible fatal: $ansible_fatal\n" unless ($ansible_fatal eq "");
        $error_message .= "Ansible failed: $ansible_failed\n" unless ($ansible_failed eq "");
        $ret_code = 1 unless ($error_message eq "");
    }
    record_info('ANSIBLE ISSUE', $error_message) unless $ret_code eq 0;
    return $ret_code;
}

=head3 qesap_create_cidr_from_ip

    qesap_create_cidr_from_ip( proceed_on_failure )

    Takes an IP as argument and returns the CIDR string that
    denotes this specific ip (adds /32 mask for ipv4, /128 for ipv6).
    Return:
     - CIDR notation for the provided IP
     - undef if IP can't be validated and proceed_on_failure is true

=over

=item B<IP> - The ip to convert to CIDR

=back
=cut

sub qesap_create_cidr_from_ip {
    my (%args) = @_;
    my $ip = $args{ip} // '';
    $ip =~ s/^\s+|\s+$//g;
    $ip =~ s{/\d+\s*$}{};

    # NetAddr objects add the appropriate v4 or v6 mask automatically
    my $ret = NetAddr::IP->new($ip);

    return $ret->cidr if ($ret);
    return undef if $args{proceed_on_failure};
    die "The provided IP could not be validated: $ip";
}

=head3 qesap_ssh_intrusion_detection

  Search and report relevant messages from the journal.

=over

=item B<PROVIDER> - cloud provider name as from PUBLIC_CLOUD_PROVIDER setting

=back
=cut

sub qesap_ssh_intrusion_detection {
    my (%args) = @_;
    croak "Missing mandatory 'provider' argument" unless $args{provider};
    my $inventory = qesap_get_inventory(provider => $args{provider});
    my %report;
    my $log_filename;

    # return != 0 means no inventory
    return if (script_run("test -e $inventory", 60));
    foreach my $host ('hana[0]', 'hana[1]') {
        $log_filename = "$host-intrusion-log.txt";
        $log_filename =~ s/[\[\]"]//g;
        my $out_file = qesap_ansible_script_output_file(
            # quotation mark escaping needed here as this command is executed via inline ansibleplaybook command
            cmd => 'journalctl -u sshd | grep \"Connection closed by\"',
            provider => $args{provider},
            host => $host,
            failok => 1,
            root => 1,
            verbose => 1,
            remote_path => '/tmp/',
            out_path => '/tmp/ansible_script_output/',
            file => $log_filename);
        unless (script_run("test -e $out_file")) {
            upload_logs($out_file, failok => 1);
            my $output = script_output("cat $out_file");
            my $attempts = 0;
            my %users = ();
            my %ips = ();

            foreach my $line (split /\n/, $output) {
                # Regular expression to capture user and IP for both 'authenticating user' and 'invalid user'
                if ($line =~ /Connection closed by (?:authenticating|invalid) user (\S+) (\S+)/) {
                    my ($user, $ip) = ($1, $2);
                    $users{$user}++;
                    $ips{$ip}++;
                    $attempts++;
                }
            }

            next if $attempts == 0;

            $report{$host}{attempts} = $attempts;
            $report{$host}{users} = [keys %users];
            $report{$host}{ips} = [keys %ips];
            record_info("SSHD Log Analysis for $host",
                "Found $report{$host}{attempts} login attempts. Users: @{$report{$host}{users}}. IPs: @{$report{$host}{ips}}");
        }
    }
}

=head3 _qesap_gcp_get_ncc_spokes

    _qesap_gcp_get_ncc_spokes( [hub => $hub], [name => $name] )

    Queries GCP for Network Connectivity Center (NCC) spokes matching the given
    hub or spoke name.
    Return:
     - Array ref of spoke HASH references
     - Empty array ref on failure or if no spokes are found

=over

=item B<hub> - Optional NCC hub name to filter spokes by

=item B<name> - Optional spoke name to filter by

=back
=cut

sub _qesap_gcp_get_ncc_spokes {
    my (%args) = @_;
    my $filter = '';
    if ($args{name}) {
        $filter = "--filter='name:$args{name}'";
    }
    elsif ($args{hub}) {
        $filter = "--filter='hub:$args{hub}'";
    }

    my $cmd = join(' ', 'gcloud network-connectivity spokes list',
        '--global',
        $filter,
        '--format=json');

    my $output = script_output($cmd, proceed_on_failure => 1);
    return [] unless $output;

    my $spokes = eval { decode_json($output) };
    return ref($spokes) eq 'ARRAY' ? $spokes : [];
}


=head3 _qesap_gcp_delete_ncc_spoke

    _qesap_gcp_delete_ncc_spoke( name => $name, [wait => 1], [timeout => 300] )

    Deletes a GCP NCC spoke by name and optionally waits until deletion completes.
    Return:
     - 1 if deletion succeeded or wait flag is 0
     - 0 if wait timed out before deletion completed

=over

=item B<name> - Mandatory spoke name to delete

=item B<wait> - Optional boolean flag to wait for deletion completion (default: 1)

=item B<timeout> - Optional max seconds to wait in seconds (default: 300)

=back
=cut

sub _qesap_gcp_delete_ncc_spoke {
    my (%args) = @_;
    croak 'Must provide spoke name' unless $args{name};
    $args{timeout} //= bmwqemu::scale_timeout(300);
    $args{wait} = $args{wait} // 1;

    my $cmd = join(' ', 'gcloud network-connectivity spokes delete', $args{name}, '--global', '--quiet');
    script_run($cmd);

    return 1 unless $args{wait};

    my $duration;
    my $start_time = time();
    my $res;
    while (($duration = time() - $start_time) < $args{timeout}) {
        sleep 5;
        $res = _qesap_gcp_get_ncc_spokes(name => $args{name});
        last unless ref($res) eq 'ARRAY' && @$res;
    }
    return $duration < $args{timeout} ? 1 : 0;
}


=head3 qesap_gcp_delete_leftover_ncc_spokes

    qesap_gcp_delete_leftover_ncc_spokes( hub => $hub )

    Scans GCP NCC spokes attached to the given hub, identifies edge spokes left over
    from finished openQA jobs, and initiates deletion. Ignores the center spoke.
    Return:
     - 0 if mandatory arguments are missing
     - 1 on successful scan and cleanup execution

=over

=item B<hub> - Mandatory NCC hub name to inspect

=back
=cut

sub qesap_gcp_delete_leftover_ncc_spokes {
    my (%args) = @_;
    return 0 unless $args{hub};

    my $available_spokes = _qesap_gcp_get_ncc_spokes(hub => $args{hub});

    return 1 unless ref($available_spokes) eq 'ARRAY' && @$available_spokes;
    record_info('GCP PEERING CLEANUP', 'Starting leftover NCC spoke cleanup (GCP)');

    foreach my $spoke (@$available_spokes) {
        my $spoke_name = $spoke->{name} // next;
        $spoke_name =~ s{.*/}{};

        # Ignore non-edge spokes and the permanent center spoke
        next if $spoke_name eq 'ibsm-center-spoke' || ($spoke->{group} // '') eq 'center';

        # Extract job ID appended at the end of the spoke name (e.g. edge-hanasr24276142)
        next unless $spoke_name =~ /(\d+)$/;
        my $job_id = $1;

        # Delete spoke if the associated job is finished
        next unless qesap_is_job_finished(job_id => $job_id);

        record_info('LEFTOVER GCP SPOKE', "Spoke ${spoke_name}'s job $job_id has finished, deleting");

        _qesap_gcp_delete_ncc_spoke(
            name => $spoke_name,
            wait => 0
        );
    }
    return 1;
}

=head3 _qesap_http_get

    Return the content of a URL: the worker downloads it. Dies if the download fails.
=cut

sub _qesap_http_get {
    my ($url) = @_;
    my $res = Mojo::UserAgent->new(max_redirects => 3, request_timeout => 120)->get($url)->result;
    die "Download of $url failed: " . $res->code . " " . ($res->message // "") . "\n" unless $res->is_success;
    return $res->body;
}

=head3 _qesap_repo_packages

    Return the binary packages of a zypper repository as a hash: name => 'VERSION-RELEASE'.
    The jumphost downloads the metadata and installs the zstd package if the metadata is .zst.
    Dies if the metadata is not available.
=cut

sub _qesap_repo_packages {
    my ($repo) = @_;
    $repo =~ s{/+$}{};
    my $curl = 'set -o pipefail ; curl -sSfL';
    my $repomd = script_output(qq{$curl '$repo/repodata/repomd.xml' | grep -oE 'href="[^"]*primary\\.xml[^"]*"'});
    die "No primary metadata in $repo/repodata/repomd.xml\n" unless $repomd =~ /href="([^"]+)"/;
    my $primary = $1;
    my $unpack = $primary =~ /\.zst$/ ? 'zstd -dc' : $primary =~ /\.gz$/ ? 'gzip -dc' : 'cat';
    zypper_call('in zstd') if ($unpack eq 'zstd -dc' && script_run('rpm -q zstd'));

    my (%packages, $name, $arch);
    my $lines = script_output(qq{$curl '$repo/$primary' | $unpack | grep -oE '<(name|arch)>[^<]+|<version [^>]+'}, timeout => 300);
    foreach my $line (split(/\n/, $lines)) {
        $name = $1 if ($line =~ /^<name>(.+)/);
        $arch = $1 if ($line =~ /^<arch>(.+)/);
        next unless ($line =~ /^<version / && defined $name && defined $arch);
        $packages{$name} = join('-', map { $line =~ /\b$_="([^"]*)"/ ? $1 : '' } qw(ver rel)) unless $arch =~ /^(?:no)?src$/;
        ($name, $arch) = (undef, undef);
    }
    die "No binary package in the metadata of $repo\n" unless %packages;
    return %packages;
}

=head3 _qesap_image_packages

    _qesap_image_packages($framework, $image)

    Return the RPM packages of a SUSE public cloud image from its SBOM as a hash reference:
    name => [versions]. The framework is amazon, google or microsoft.
    For an Azure URN or an AMI ID, pint gives the folder of the image.
    The URN version 'latest' selects the newest active image. Dies if the data is not available.
=cut

sub _qesap_image_packages {
    my ($framework, $image) = @_;
    my $url = join('/', QESAP_IMAGE_INFO_URL, $framework, $image);
    my @urn = split(/:/, lc($image));
    if ($framework eq 'microsoft' && @urn == 4) {
        my $latest = ($urn[3] eq 'latest');
        my $pint = decode_json(_qesap_http_get(QESAP_PINT_URL . '/microsoft' . ($latest ? '/images/active.json' : '/images.json')));
        my %folder = map { lc($_->{urn}) => $_->{changeinfo} } grep { $_->{urn} && $_->{changeinfo} } @{$pint->{images}};
        my $prefix = join(':', @urn[0 .. 2], '');
        # The version has the format YYYY.MM.DD: the last one in string order is the newest
        my @found = sort grep { $latest ? index($_, $prefix) == 0 : $_ eq $prefix . $urn[3] } keys %folder;
        die "No image with the URN $image in pint\n" unless @found;
        $url = $folder{$found[-1]} =~ s{/+$}{}r;
    }
    elsif ($framework eq 'amazon' && $image =~ /^ami-/) {
        my $pint = decode_json(_qesap_http_get(QESAP_PINT_URL . '/amazon/images.json'));
        my ($found) = grep { ($_->{id} // '') eq $image && $_->{changeinfo} } @{$pint->{images}};
        die "No image with the ID $image in pint\n" unless $found;
        $url = $found->{changeinfo} =~ s{/+$}{}r;
    }
    my %packages;
    foreach my $component (@{decode_json(_qesap_http_get("$url/cdx.json"))->{components}}) {
        next if ($component->{purl} && $component->{purl} !~ m{^pkg:rpm/});
        push @{$packages{$component->{name}}}, $component->{version} // '';
    }
    die "No package in $url/cdx.json\n" unless %packages;
    return \%packages;
}

=head3 qesap_incident_packages_in_image

    qesap_incident_packages_in_image( image => $image, repos => $repos )

    Find the packages of the incident repositories that are also in the public cloud image
    of the provider in the setting PUBLIC_CLOUD_PROVIDER (EC2, AZURE or GCE).
    The comparison uses the exact package name. No cloud instance is necessary: the worker
    downloads the image data, the jumphost reads the repositories and can install zstd.
    The function records each problem with record_info and dies only for a missing argument.
    Return:
     - a hash reference: package name => {image_version, update_version}. Many image versions
       are separated by comma. It is empty if no package is in the image
     - 0 if the package data is not available

=over

=item B<image> - folder name of the image on https://publiccloudimagechangeinfo.suse.com,
Azure URN or AMI ID

=item B<repos> - repository addresses, separated by comma

=back
=cut

sub qesap_incident_packages_in_image {
    my (%args) = @_;
    foreach (qw(image repos)) { croak "Missing mandatory $_ argument" unless $args{$_}; }

    my $provider = get_var('PUBLIC_CLOUD_PROVIDER', '');
    my %frameworks = (EC2 => 'amazon', AZURE => 'microsoft', GCE => 'google');
    my @repos = grep { /\S/ } split(/\s*,\s*/, $args{repos} =~ s/^\s+|\s+$//gr);
    # The package data must be complete: a problem with one repository stops the check
    my ($updates, $image) = eval {
        die "The provider '$provider' is not supported\n" unless $frameworks{uc($provider)};
        my %updates = map { _qesap_repo_packages($_) } @repos;
        die "No package found in the incident repositories\n" unless %updates;
        (\%updates, _qesap_image_packages($frameworks{uc($provider)}, $args{image}));
    };
    unless ($image) {
        record_info('INCIDENT PKG', "No package check for the image $args{image}: $@");
        return 0;
    }

    my %found = map { $_ => {image_version => join(',', @{$image->{$_}}), update_version => $updates->{$_}} }
      grep { $image->{$_} } keys %$updates;
    record_info('INCIDENT PKG', join("\n", "Image: $args{image}",
            'Incident packages: ' . join(' ', sort keys %$updates),
            'Incident packages in the image:',
            (map { "  $_ image:$found{$_}{image_version} update:$found{$_}{update_version}" } sort keys %found),
            (%found ? () : '  none')));
    return \%found;
}

1;
