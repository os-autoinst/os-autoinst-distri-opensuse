# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: openssl-3 openssh-clients openssh-server gnutls mozilla-nss-tools stunnel postfix go curl libcurl4 crypto-policies-scripts
# Summary: Record the crypto surface and the default PQC key exchange per stack
# - Install the crypto tools the probes use. stunnel, postfix, go and
#   mozilla-nss-tools are optional: a missing one only skips its probes.
#   libcurl4 is not: libcurl-mini4 has no sftp, and the libssh probe fails
# - Run the testCryptoFingerprint pytest suite from
#   data/security/openqa_agnostic/python/testCryptoFingerprint. It stores
#   fingerprint.json and pqc_matrix.json in /var/lib/crypto-fingerprint/<mode>/
#   and, with FIPS on, diffs against the snapshot taken with FIPS off
# - Upload the JSON files and show the negotiation matrix and the diff
# - Report each known bug that the suite expects (an xfail) as a soft failure
#   with its bsc or poo reference, so that a job with a known gap is not green
# The module can be scheduled before and after fips/fips_setup in one job;
# each run uses its own result name. With FIPS_ENABLED, a run with FIPS on
# fails when there is no FIPS-off snapshot to diff against.
#
# Maintainer: QE Security <none@suse.de>
# Tags: poo#211221

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils 'zypper_call';
use agnosticTestRunner;
use Mojo::DOM;

my $state_dir = '/var/lib/crypto-fingerprint';
my %runner_args = (
    language => 'python',
    name => 'testCryptoFingerprint',
    domain => 'security',
    # The suite waits up to 300 s for collect.py, 900 s for the probe and 120 s for diff.py
    run_timeout => 1500,
);
my $label;
my %ran;

sub run {
    my ($self) = @_;
    # Not the label of an earlier run in this job: post_fail_hook would upload its results
    $label = undef;
    select_serial_terminal;
    zypper_call('in openssl-3 openssh-clients openssh-server gnutls curl libcurl4 crypto-policies-scripts');
    for my $pkg (qw(mozilla-nss-tools stunnel postfix go)) {
        # Only "not found" (104) is optional: a lock or a repository problem fails
        record_info('not installed', "$pkg is not available: its probes are skipped")
          if zypper_call("in --no-recommends $pkg", exitcode => [0, 104], timeout => 300) == 104;
    }
    my $setup = agnosticTestRunner->new({%runner_args})->setup();
    return if $setup->{skipped};
    # The suite stores its results under the same name, from the same function
    my $mode = script_output("cd $setup->{test_dir} && python3 -I collect.py --print-mode");
    die "Unexpected FIPS mode from collect.py: '$mode'" unless $mode =~ /\A(?:off|kernel|env)\z/;
    $label = "fips_$mode";
    # A second run with the same label would write the same result name and the same files
    die "crypto_fingerprint was scheduled twice with FIPS mode $mode" if $ran{$label}++;
    record_info('Environment', join("\n",
            script_output('rpm -q openssl-3 openssh gnutls mozilla-nss stunnel postfix go curl libcurl4 libssh4 crypto-policies', proceed_on_failure => 1),
            "FIPS: $label",
            'Crypto-policy: ' . script_output('update-crypto-policies --show', proceed_on_failure => 1)));
    # Without the FIPS-off snapshot, test_fips_diff skips and the job passes
    # with no diff: the image booted with FIPS on, or the first run failed
    # before it wrote its snapshot
    if ($label ne 'fips_off' && get_var('FIPS_ENABLED') && script_run("test -s $state_dir/fips_off/fingerprint.json") != 0) {
        record_info('No baseline', "FIPS is on ($label) but there is no FIPS-off snapshot to diff against. "
              . 'Boot an image without FIPS, and check the run before fips/fips_setup.', result => 'fail');
        $self->result('fail');
    }

    # The openQA XUnit parser identifies results by suite name: one per FIPS mode
    my $result_file = "/tmp/crypto_fingerprint_$label.xml";
    agnosticTestRunner->new({
            %runner_args,
            name => "testCryptoFingerprint_$label",
            test_dir => '~/testCryptoFingerprint',
            result_file => $result_file,
    })->run_test()->parse_results();
    record_known_bugs($result_file);
    $self->upload_results();
    $setup->cleanup();
}

# A known bug is a test that pytest reports as xfail. parse_results() shows it
# as a skipped test, and the job stays green, so report it as a soft failure
sub record_known_bugs {
    my ($result_file) = @_;
    my $dom = Mojo::DOM->new->xml(1)->parse(script_output("cat $result_file", quiet => 1));
    for my $testcase ($dom->find('testcase')->each) {
        my $skipped = $testcase->at('skipped') or next;
        next unless ($skipped->{type} // '') eq 'pytest.xfail';
        my $message = $skipped->{message} // '';
        # expected.json gives each known bug a reference; poo#211221 tracks this suite
        my ($reference) = $message =~ /\b((?:bsc|poo|jsc)#\d+)\b/;
        $reference //= 'poo#211221';
        record_soft_failure("$reference: $testcase->{name}: $message");
    }
}

sub upload_results {
    my ($self) = @_;
    # Once per test: post_fail_hook calls it again when cleanup failed after run()
    return if $self->{results_uploaded}++;
    my $dir = "$state_dir/$label";
    for my $file (qw(fingerprint.json pqc_matrix.json pqc_matrix.md fips_diff.txt known_gaps_fixed.txt)) {
        next if script_run("test -s $dir/$file") != 0;
        # Distinct names: the module runs once per FIPS mode in the same job
        assert_script_run("cp $dir/$file /tmp/${label}_$file");
        upload_logs("/tmp/${label}_$file", failok => 1);
    }
    record_info('PQC matrix', script_output("cat $dir/pqc_matrix.md", proceed_on_failure => 1));
    record_info('FIPS diff', script_output("cat $dir/fips_diff.txt", proceed_on_failure => 1))
      if script_run("test -s $dir/fips_diff.txt") == 0;
    # Pairs that negotiate PQC although expected.json lists a known gap
    record_info('Gap fixed', script_output("cat $dir/known_gaps_fixed.txt", proceed_on_failure => 1))
      if script_run("test -s $dir/known_gaps_fixed.txt") == 0;
}

sub test_flags {
    # A failure before fips_setup must not stop the run with FIPS on, and must
    # not roll back to the last milestone either: that would delete the
    # FIPS-off snapshot the second run diffs against
    return {fatal => 0, no_rollback => 1};
}

sub post_fail_hook {
    my ($self) = @_;
    eval {
        select_serial_terminal;
        upload_logs("/tmp/testCryptoFingerprint_${label}_output.log", failok => 1) if $label;
        $self->upload_results() if $label;
    };
    record_info('post_fail_hook', "Collecting the test logs failed: $@") if $@;
    $self->SUPER::post_fail_hook;
}

1;
