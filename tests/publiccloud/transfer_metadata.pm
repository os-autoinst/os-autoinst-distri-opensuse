# SUSE's openQA tests
#
# Copyright 2019-2025 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: rsync
# Summary: Transfer test repository metadata to the public cloud instance
#
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'publiccloud::basetest';
use registration;
use testapi;
use utils;
use publiccloud::ssh_interactive "select_host_console";
use maintenance_smelt qw(is_embargo_update);
use version_utils qw(is_sle_micro is_sle);
use publiccloud::utils qw(additional_repos);
use publiccloud::testrepos qw(prepare_metadata repo_path);
use publiccloud::zypper qw(pc_zypper_call);

use constant REPODIR => '/opt/repos/';
use constant RSYNC_TIMEOUT => 2400;

sub run {
    my ($self, $args) = @_;
    select_host_console();    # select console on the host, not the PC instance

    my $instance = $args->{my_instance};
    $instance->retry_ssh_command(cmd => "which rsync || sudo zypper -n in rsync", timeout => 420, retry => 6, delay => 60);

    my @repo_paths = _prepare_repositories($instance, _test_repo_urls());
    return unless @repo_paths;

    _transfer_metadata($instance, @repo_paths);
    _register_repositories($instance, @repo_paths);
}

# Test repositories from the job settings, without the embargoed ones
sub _test_repo_urls {
    # In Incidents there is INCIDENT_REPO instead of MAINT_TEST_REPO
    set_var('MAINT_TEST_REPO', get_var('INCIDENT_REPO')) unless get_var('MAINT_TEST_REPO');

    my @repos = grep { !_is_excluded($_) } split /,/, get_var('MAINT_TEST_REPO');
    @repos = grep { !_is_embargoed($_) } @repos unless is_sle_micro('>=6.0');
    push @repos, additional_repos();

    return @repos;
}

sub _is_excluded {
    my ($repo) = @_;
    my @excluded = split /,/, get_var('EXCLUDED_TEST_REPO', '');
    return scalar grep { $repo =~ /$_/ } @excluded;
}

sub _is_embargoed {
    my ($repo) = @_;
    my ($type, $incident) = $repo =~ /\/(PTF|Maintenance):\/(\d+)/;
    return 0 unless defined $incident;
    return is_embargo_update($incident, $type);
}

# Only the metadata is transferred here; patch_and_reboot fetches the packages zypper resolves
sub _prepare_repositories {
    my ($instance, @urls) = @_;

    prepare_metadata(@urls);

    my @repo_paths;
    for my $url (@urls) {
        my $path = repo_path($url);
        push @repo_paths, $path if script_run("test -d ~/repos/$path") == 0;
    }
    record_info('No test repositories', 'All test repositories were filtered out or unreachable') unless @repo_paths;

    return @repo_paths;
}

sub _transfer_metadata {
    my ($instance, @repo_paths) = @_;

    # Create list of directories for rsync
    for my $repo_path (@repo_paths) {
        assert_script_run("echo $repo_path | tee -a /tmp/transfer_repos.txt");
    }
    # VM repos.dir support preparation
    $instance->ssh_assert_script_run("sudo mkdir " . REPODIR . ";sudo chmod 777 " . REPODIR);
    # Mitigate occasional CSP network problems (especially one CSP is prone to those issues!)
    # Delay of 2 minutes between the tries to give their network some time to recover after a failure
    # For rsync the ~/repos/./ means that the --relative will take efect after.
    # * The --relative (-R) option is implied when --files-from is specified.
    # * The --archive (-a) option's behavior does not imply --recursive (-r) when --files-from is specified.
    my $options = '--timeout=' . RSYNC_TIMEOUT . ' --partial --stats --recursive --update --archive --human-readable --dirs';
    my $remote = $instance->username . '@' . $instance->public_ip;
    script_retry("rsync $options --rsh=ssh --files-from /tmp/transfer_repos.txt ~/repos/./ '$remote:" . REPODIR . "'",
        timeout => RSYNC_TIMEOUT + 10, retry => 3, delay => 120);

    my $total_size = $instance->ssh_script_output(cmd => 'du -hs ' . REPODIR);
    record_info('Repo size', "Total repositories size: $total_size");
}

sub _register_repositories {
    my ($instance, @repo_paths) = @_;

    if (is_sle_micro('>=6.0') || is_sle('16+')) {
        my $counter = 0;
        for my $repo_path (@repo_paths) {
            pc_zypper_call($instance, 'ar -p10 ' . REPODIR . $repo_path . " ToTest_$counter");
            $counter++;
        }
    }
    else {
        $instance->ssh_assert_script_run("sudo find " . REPODIR . " -name *.repo -exec sed -i 's,http://download.suse.de/ibs/," . REPODIR . ",g' '{}' \\;");
        # QA:/Head repos have an untrusted GPG key; disable gpgcheck in the .repo file before adding
        $instance->ssh_assert_script_run("sudo grep -rl 'QA:/Head' " . REPODIR . " | grep '\\.repo\$' | xargs -r sudo sed -i 's/^gpgcheck=.*/gpgcheck=0/'");
        $instance->ssh_assert_script_run("sudo find " . REPODIR . " -name *.repo -exec zypper ar -p10 '{}' \\;");
        $instance->ssh_assert_script_run("sudo find " . REPODIR . " -name *.repo -exec echo '{}' \\;");
    }

    record_info('zypper repos', $instance->ssh_script_output('zypper lr -P'));
}

sub test_flags {
    return {fatal => 1};
}

1;
