# SUSE's openQA tests
#
# Copyright 2018-2023 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: python3-img-proof
# Summary: Use img-proof framework to test public cloud SUSE images
#
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'publiccloud::basetest';
use testapi;
use Path::Tiny;
use Mojo::JSON;
use publiccloud::utils qw(is_hardened is_ondemand);
use publiccloud::ssh_interactive 'select_host_console';
use publiccloud::img_proof qw(patch_csp_cli_failures);
use File::Basename 'basename';
use version_utils "is_sle";
use utils;

sub patch_json {
    my ($file) = @_;
    my $data = Mojo::JSON::decode_json(script_output("cat $file"));

    foreach my $i (0 .. $#{$data->{tests}}) {
        # Change "failed" to "passed"
        if ($data->{tests}[$i]{nodeid} =~ /^test_sles_hardened/ && $data->{tests}[$i]{outcome} eq 'failed') {
            $data->{tests}[$i]{outcome} = 'passed';
            record_soft_failure(get_var('PUBLIC_CLOUD_SOFTFAIL_SCAP', "bsc#1220269 - scap-security-guide fails"));
            my $json = Mojo::JSON::encode_json($data);
            write_sut_file($file, $json);
            return;
        }
    }
}

sub softfail_guestregister {
    my ($file) = @_;
    my $data = Mojo::JSON::decode_json(script_output("cat $file"));
    my $patched = 0;

    # When guestregister.service gets stuck re-registering after img-proof's internal
    # hard-reboot, it cascades into these three unrelated-looking failures. Soft-fail
    # them as a group instead of failing the whole job on a known registration hiccup.
    # See https://bugzilla.suse.com/show_bug.cgi?id=1264275
    my @REGISTRATION_TIMEOUT_TESTS = qw(test_sles_wait_on_registration test_sles_smt_reg test_sles_repos);

    foreach my $t (@{$data->{tests}}) {
        next unless ($t->{outcome} && $t->{outcome} eq 'failed');
        my ($name) = $t->{nodeid} =~ /::([a-z_0-9]+)\[/;
        next unless (defined($name) && grep { $_ eq $name } @REGISTRATION_TIMEOUT_TESTS);
        $t->{outcome} = 'passed';
        $patched++;
    }
    return 0 unless ($patched);

    record_soft_failure('bsc#1264275 - guestregister.service fails to register the instance against the update infrastructure');
    my $json = Mojo::JSON::encode_json($data);
    write_sut_file($file, $json);
    return $patched;
}

sub softfail_csp_cli {
    my ($file) = @_;
    my $data = Mojo::JSON::decode_json(script_output("cat $file"));
    my $patched = patch_csp_cli_failures($data);
    return 0 unless ($patched);
    record_soft_failure('bsc#1293403 - aws/az CLI fail on missing /usr/share/bwrap');
    write_sut_file($file, Mojo::JSON::encode_json($data));
    return $patched;
}

sub analyze_results {
    my ($log, $output, $extra_test_results) = @_;
    my @runs;

    # parse the img-proof log by each test
    my $runs_count = 0;
    for my $line (split(/\n/, $log)) {
        last if ($line =~ /systemd\-analyze/);
        $runs_count = $runs_count + 1 if ($line =~ /session starts/);
        $line =~ s/={5,}/=====/g;
        $line =~ s/-{5,}/-----/g;
        $runs[$runs_count]{log} .= $line . "\n";
        if ($line =~ /([a-z_]+)\.py::([a-z_]+)\[paramiko:\/[0-9.]*-*([a-zA-Z-_]*)\] [a-zA-Z]+/) {
            $runs[$runs_count]->{name} = $1;
            $runs[$runs_count]->{test} .= $2 . "\n";
            $runs[$runs_count]->{param} .= $3 . "\n";
        }
    }

    # parse the output from img-proof by each test
    $runs_count = 0;
    for my $line (split(/\n/, $output)) {
        last if ($line =~ /Collecting basic info about VM/);
        next if ($line =~ /Testing soft reboot|Testing hard reboot|Testing refresh/);
        $runs_count = $runs_count + 1 if ($line =~ /Running test/);
        $runs[$runs_count]{output} .= $line . "\n";
    }

    # Alter the extra_test_results log files with output and log from img-proof
    for my $t (@{$extra_test_results}) {
        my $filename = 'result-' . $t->{name} . '.json';
        my $file = path(bmwqemu::result_dir(), $filename);
        my $json = Mojo::JSON::decode_json($file->slurp);
        my $logfile = path(bmwqemu::result_dir(), $json->{details}[0]->{text});
        for my $run (@runs) {
            if ($run->{name} && index($t->{name}, $run->{name}) != -1) {
                $logfile->append("\n\nimg-proof output:\n" . $run->{output});
                $logfile->append("\n\nimg-proof log:\n" . $run->{log});
            }
        }
    }
}

sub enable_pilot_debug_for_flakes {
    # Diagnostic-only helper (poo#205053): forces PILOT_DEBUG=1 for the
    # given flake-pilot registered binaries (e.g. az, aws) on the SUT by
    # replacing their /usr/bin symlink with a wrapper that re-execs
    # podman-pilot with PILOT_DEBUG set. This surfaces the otherwise
    # hidden stdout/stderr of the "systemfiles" host-dependency generator
    # script directly in the pytest/testinfra failure output.
    my ($instance, @apps) = @_;
    for my $app (@apps) {
        next if ($instance->ssh_script_run("test -L /usr/bin/$app") != 0);
        my $wrapper_file = "pilot_debug_$app.sh";
        save_tmp_file($wrapper_file, "#!/bin/bash\nexport PILOT_DEBUG=1\nexec -a $app /usr/bin/podman-pilot \"\$\@\"\n");
        # autoinst_url is only reachable from the local tooling instance, not
        # from the actual cloud SUT, so download locally first, then scp it over.
        assert_script_run('curl -O ' . autoinst_url . "/files/$wrapper_file");
        $instance->scp($wrapper_file, "remote:$wrapper_file");
        $instance->ssh_assert_script_run("sudo install -m 755 $wrapper_file /usr/bin/$app");
        record_info('PILOT_DEBUG', "Enabled PILOT_DEBUG=1 wrapper for flake app '$app' (poo#205053 diagnostics)");
    }
}

sub run {
    my ($self, $args) = @_;

    my $tests = get_var('PUBLIC_CLOUD_IMG_PROOF_TESTS', 'test-sles');
    my $provider;
    my $instance;

    select_host_console();

    $instance = $args->{my_instance};
    $provider = $args->{my_provider};

    if (my $debug_apps = get_var('PUBLIC_CLOUD_IMG_PROOF_PILOT_DEBUG')) {
        enable_pilot_debug_for_flakes($instance, split(/,/, $debug_apps));
    }

    # SLES 16 doesn't have AppArmor and stores ssh configuration in /usr/etc
    if (is_hardened && is_sle("<16")) {
        # Fix permissions for /etc/ssh/sshd_config
        # https://bugzilla.suse.com/show_bug.cgi?id=1219100
        $instance->ssh_assert_script_run('sudo chmod 600 /etc/ssh/sshd_config');
        # Avoid "pam_apparmor(sudo:session): Unknown error occurred changing to root hat: Operation not permitted"
        $instance->ssh_assert_script_run('sudo sed -i /pam_apparmor.so/d /etc/pam.d/*');
    }

    if ($tests eq "default") {
        record_info("Deprecated setting", "PUBLIC_CLOUD_IMG_PROOF_TESTS should not use 'default' anymore. Please use 'test_sles' instead.", result => 'softfail');
        $tests = "test_sles";
    }

    if (my $repo = get_var('IMG_PROOF_GIT_REPO')) {
        my $branch = get_required_var('IMG_PROOF_GIT_BRANCH');

        zypper_call("rm python3-img-proof python3-img-proof-tests", exitcode => [0, 104]);
        assert_script_run "git clone --depth 1 -q --branch $branch $repo";
        assert_script_run "cd img-proof";
        assert_script_run "python3.11 setup.py install", 300;
        assert_script_run "cp -r usr/* /usr";
    }

    my $img_proof = $provider->img_proof(
        instance => $instance,
        tests => $tests,
        results_dir => 'img_proof_results',
        exclude => get_var("PUBLIC_CLOUD_IMG_PROOF_EXCLUDE", ''),
        beta => get_var("BETA", 0)
    );

    # Because the IP address of instance might change during img_proof due to the hard-reboot, we need to re-add the ssh public keys
    my $ssh_dir = "~/.ssh";
    assert_script_run("mkdir -m 700 -p $ssh_dir");
    assert_script_run("touch $ssh_dir/known_hosts");

    assert_script_run(sprintf('ssh-keyscan %s >> %s/known_hosts', $instance->public_ip, $ssh_dir));

    if (is_hardened() && !check_var('SCAP_REPORT', 'skip')) {
        # Add soft-failure for https://bugzilla.suse.com/show_bug.cgi?id=1220269
        patch_json $img_proof->{results} if (get_var('PUBLIC_CLOUD_SOFTFAIL_SCAP'));
    }

    if ($img_proof->{fail} > 0 && is_ondemand()) {
        $img_proof->{fail} -= softfail_guestregister($img_proof->{results});
    }

    if ($img_proof->{fail} > 0 && is_sle(">=16.0")) {
        $img_proof->{fail} -= softfail_csp_cli($img_proof->{results});
    }

    my $log_prefix = 'img_proof_log';
    upload_logs($img_proof->{logfile}, log_name => sprintf('%s-%s.%s', $log_prefix, basename($img_proof->{logfile}), 'txt'));
    upload_logs($img_proof->{results}, log_name => sprintf('%s-%s.%s', $log_prefix, basename($img_proof->{results}), 'json'));
    parse_extra_log(IPA => $img_proof->{results});

    if (is_hardened() && !check_var('SCAP_REPORT', 'skip')) {
        $instance->ssh_script_run(cmd => 'sudo chmod a+r /var/tmp/report.html || true');
        $instance->upload_log('/var/tmp/report.html', failok => 1);
    }

    my $log = script_output('cat ' . $img_proof->{logfile});
    eval { analyze_results($log, $img_proof->{output}, $self->{extra_test_results}) };

    assert_script_run('rm -rf img_proof_results');

    # fail, if at least one test failed
    if ($img_proof->{fail} > 0) {
        my $rpm_list = '/tmp/rpm_qa.txt';
        $instance->ssh_assert_script_run(cmd => "rpm -qa > $rpm_list");
        $instance->upload_log($rpm_list, failok => 1, log_name => 'rpm_qa.txt');

        my $journal = '/tmp/journalctl_b.txt';
        $instance->ssh_assert_script_run(cmd => "sudo journalctl -b > $journal");
        $instance->upload_log($journal, failok => 1, log_name => 'journal_log.txt');
        die('img_proof failed');
    }
}

sub cleanup {
    my ($self) = @_;
    select_host_console();
    # upload logs on unexpected failure
    my $ret = script_run('test -d img_proof_results');
    if (defined($ret) && $ret == 0) {
        assert_script_run('tar -zcvf img_proof_results.tar.gz img_proof_results');
        upload_logs('img_proof_results.tar.gz', failok => 1);
    }
    return 1;
}

1;

=head1 Discussion

This module use img-proof tool to test public cloud SLE images.
Logs are uploaded at the end.

When running img-proof from SLES, it must have a valid SCC registration to enable
public cloud module.

The variables DISTRI, VERSION and ARCH must correspond to the system where
img-proof get installed in and not to the public cloud image.
