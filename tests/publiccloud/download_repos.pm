# SUSE's openQA tests
#
# Copyright 2019-2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Download repositores from the internal server
#
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'consoletest';
use registration;
use testapi;
use utils;
use version_utils 'is_sle_micro';
use publiccloud::ssh_interactive "select_host_console";
use publiccloud::utils qw(additional_repos classify_repo submissions_table);
use Utils::Logging "upload_submissions";


# Get the status of the update repos
# 0 = no repo, 1 = repos already downloaded, 2 = repos downloading
sub get_repo_status {
    return 0 if (script_run("stat ~/repos/qem_download_status.txt") != 0);
    return 1 if (script_run("grep 'Download completed' ~/repos/qem_download_status.txt") == 0);
    return 2;
}

sub run {
    my ($self, $args) = @_;
    select_host_console();    # select console on the host, not the PC instance


    # Remove the ~/repos so they can be redownloaded
    if (get_var('PUBLIC_CLOUD_REDOWNLOAD_MU')) {
        script_run("rm -rf ~/repos");
    }
    # Skip if we already downloaded the repos
    if (get_repo_status() == 1) {
        record_info("Downloaded", "Skipping download because the repositories have been already downloaded");
        return;
    }

    assert_script_run("mkdir ~/repos");
    assert_script_run("cd ~/repos");
    # Note: Clear previous qem_download_status.txt file here
    assert_script_run("echo 'Starting download' > ~/repos/qem_download_status.txt");

    # In Incidents there is INCIDENT_REPO instead of MAINT_TEST_REPO
    # Those two variables contain list of repositories separated by comma
    set_var('MAINT_TEST_REPO', get_var('INCIDENT_REPO')) unless get_var('MAINT_TEST_REPO');
    my @repos = split(/,/, get_var('MAINT_TEST_REPO'));
    assert_script_run('touch /tmp/repos.list.txt');

    # Failsafe: Fail if there are no test repositories, otherwise we have the wrong template link
    my $count = scalar @repos;
    my $check_empty_repos = get_var('PUBLIC_CLOUD_IGNORE_EMPTY_REPO', 0) == 0;
    die "No test repositories" if ($check_empty_repos && $count == 0);
    my $ret = 0;
    my $reject = "'robots.txt,*.ico,*.png,*.gif,*.css,*.js,*.htm*,*.mirrorlist'";
    # If running on x86_64, also ignore aarch64 and viceversa
    my $other = check_var("ARCH", "x86_64") ? "aarch64" : "x86_64";
    my $regex = "'s390x\\/|ppc64le\\/|$other\\/|kernel*debuginfo*.rpm|src\\/'";

    set_var("PUBLIC_CLOUD_EMBARGOED_UPDATES_DETECTED", 0);

    push @repos, additional_repos();

    my @submissions;
    for my $maintrepo (@repos) {
        my $repo = classify_repo($maintrepo);
        push @submissions, $repo if $repo->{incident};
        unless ($repo->{ok}) {
            set_var("PUBLIC_CLOUD_EMBARGOED_UPDATES_DETECTED", 1);
            next;
        }

        script_run("echo 'Downloading $maintrepo ...' >> ~/repos/qem_download_status.txt");
        my ($parent) = $maintrepo =~ 'https?://(.*)$';
        my ($domain) = $parent =~ '^([a-zA-Z.]*)';
        my ($realpath) = $parent =~ m|ibs/(.*)|;

        $ret = script_run("wget -nH --cut-dirs=1 --no-clobber -r --reject $reject --reject-regex=$regex --domains $domain --no-parent $maintrepo/", timeout => 3600);
        if ($ret !~ /0|8/) {
            # softfailure, if repo doesn't exist (anymore). This is required for cloning jobs, because the original test repos could be empty already
            record_info('Softfail', "Download /failed (rc=$ret):\n$maintrepo", result => 'softfail');
            script_run("echo 'Download failed for $maintrepo ...' >> ~/repos/qem_download_status.txt");
        } else {
            assert_script_run("echo -en '\\n" . ('#' x 80) . "\\n# $maintrepo:\\n' >> /tmp/repos.list.txt");
            assert_script_run("echo 'Downloaded $maintrepo:' \$(du -hs $realpath | cut -f1) >> ~/repos/qem_download_status.txt");
            if (script_run("ls $realpath/*.repo") == 0) {
                assert_script_run(sprintf(q(sed -i '1 s/]/_%s]/' %s/*.repo), random_string(4), $realpath));
                assert_script_run("find $realpath >> /tmp/repos.list.txt");
            } elsif (is_sle_micro(">=6.0")) {
                assert_script_run("find $realpath >> /tmp/repos.list.txt");
            }
        }

        assert_script_run("echo 'Download completed' >> ~/repos/qem_download_status.txt");
    }

    my @submission_lines = submissions_table(@submissions);
    upload_submissions(@submission_lines) if @submission_lines;

    # Upload the progress files once, after all repositories have been handled.
    upload_logs('/tmp/repos.list.txt');
    upload_logs('qem_download_status.txt');

    my $total_size = script_output("du -hs ~/repos");
    record_info("Repo size", "Total repositories size: $total_size");
    assert_script_run("find ./ -name '*.rpm' -exec du -h '{}' + | sort -h > /root/rpm_list.txt", timeout => 60);

    # Failsafe 2: Ensure the repos are not empty (i.e. size >= 50 kB)
    my $size = script_output(q(du -s ~/repos | awk '{print $1}'));
    # we will not die if repos are empty due to embargoed updates filtering
    die "Empty test repositories" if (!get_var("PUBLIC_CLOUD_EMBARGOED_UPDATES_DETECTED") && $check_empty_repos && $size < 50);

    upload_logs("/root/rpm_list.txt");
    assert_script_run("cd");
}

sub post_fail_hook {
    # Do not use `script_run` or `script_output` as the disk might be full
    ## cat > /tmp/scriptH69A2.sh << 'EOT_H69A2'; echo H69A2-$?-
    #> du -s ~/repos
    #> EOT_H69A2
    #bash: cannot create temp file for here-document: No space left on device
    #H69A2-1-
    assert_script_run("du -hs ~/repos || true");
    assert_script_run("find ~/repos/ -name '*.rpm' -exec du -h '{}' + | sort -h || true");
    assert_script_run("df -h");
}

sub test_flags {
    return {
        fatal => 1,
        milestone => 1
    };
}

1;
