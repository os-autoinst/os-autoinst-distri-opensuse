# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: distribution-registry docker go
# Summary: Upstream distribution OCI conformance tests against the packaged registry binary
# Maintainer: QE-C team <qa-c@suse.de>
#
# NOTE: This module requires distribution-registry v3.1.4 or newer, because the
# upstream OCI conformance tests (tests/conformance) were added in that release.

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use containers::bats;

my $registry_bin = "/usr/bin/registry";
my $results = "/var/tmp/distribution-results";
# The storage drivers tested by tests/conformance
my @drivers = qw(inmemory filesystem);
my $version;

sub setup {
    my $self = shift;
    my @pkgs = qw(distribution-registry docker go1.27);
    $self->setup_pkgs(@pkgs);

    record_info "distribution-registry package info", script_output("rpm -qi distribution-registry");
    record_info "registry go version", script_output("go version -m $registry_bin");

    $version = script_output qq($registry_bin --version | awk '{ print \$3 }');
    $version =~ s/\+.*//;
    $version = "v$version" if ($version !~ /^v/);
    record_info "distribution version", $version;

    configure_docker;

    patch_sources "distribution", $version, "tests/conformance";

    # Skip the tests for sha512 digests, which are not supported yet:
    # https://github.com/distribution/distribution/issues/4420
    my $conf = "tests/conformance/assets/oci-conformance.yaml";
    run_command "sed -i 's/^  sha512: true\$/  sha512: false/' $conf";
    assert_script_run "grep -qx '  sha512: false' $conf";
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;
    select_serial_terminal;

    my %env = (
        OCI_CONFORMANCE_REGISTRY_BIN => $registry_bin,
        OCI_CONFORMANCE_RESULTS => $results,
    );
    my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;

    # The runner writes a JUnit file for each storage driver. We don't use gotestsum
    # because its JUnit file only has 3 tests.
    run_command "cd /var/tmp/distribution";
    run_command "rm -rf $results";
    run_timeout_command "$env go test -v -tags conformance -count=1 -run TestOCIConformance ./tests/conformance &> distribution.txt", no_assert => 1, timeout => 1800;
    upload_logs "distribution.txt", failok => 1;

    # The names are "<group>/<test>" and have an empty classname
    my @xfails = map { "::OCI Conformance Test/$_" } (
        # OCI 1.1 referrers API: https://github.com/distribution/distribution/pull/4828
        "artifacts-with-subject/push/manifest-by-digest",
        "artifacts-with-subject/push/manifest-by-tag",
        "artifacts-with-subject/referrers",
        "empty/referrers",
        "index-with-subject/push/manifest-by-digest",
        "index-with-subject/push/manifest-by-tag",
        "index-with-subject/referrers",
        "missing-subject/push/manifest-by-digest",
        "missing-subject/push/manifest-by-tag",
        "missing-subject/referrers",
        # No upstream issue found for these
        "non-distributable-layers/head/manifest-head-by-digest",
        "non-distributable-layers/head/manifest-head-by-tag",
        "non-distributable-layers/pull/manifest-by-digest",
        "non-distributable-layers/pull/manifest-by-tag",
        "non-distributable-layers/push/manifest-by-digest",
        "non-distributable-layers/push/manifest-by-tag",
        "non-distributable-layers/tag-list",
    );
    my %xfails = (
        inmemory => [@xfails],
        filesystem => [@xfails],
    );
    foreach my $driver (@drivers) {
        my $xml = "distribution-$driver.xml";
        run_command "cp $results/$driver/run-*/junit.xml $xml";
        patch_junit "distribution", $version, $xml, @{$xfails{$driver}};
        parse_extra_log(XUnit => $xml, timeout => 180);
    }
}

sub cleanup {
    script_run "pkill -x registry";
    cleanup_docker;
}

sub post_fail_hook {
    bats_post_hook;
    cleanup;
}

sub post_run_hook {
    bats_post_hook;
    cleanup;
}

1;
