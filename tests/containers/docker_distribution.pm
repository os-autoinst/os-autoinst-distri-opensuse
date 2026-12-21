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
my $version;

sub setup {
    my $self = shift;
    my @pkgs = qw(distribution-registry docker go1.27);
    $self->setup_pkgs(@pkgs);
    install_gotestsum;

    record_info "distribution-registry package info", script_output("rpm -qi distribution-registry");
    record_info "registry go version", script_output("go version -m $registry_bin");

    $version = script_output qq($registry_bin --version | awk '{ print \$3 }');
    $version =~ s/\+.*//;
    $version = "v$version" if ($version !~ /^v/);
    record_info "distribution version", $version;

    configure_docker;

    patch_sources "distribution", $version, "tests/conformance";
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

    run_command "cd /var/tmp/distribution";
    run_command "rm -rf $results";
    run_timeout_command "$env gotestsum --junitfile distribution.xml --format standard-verbose --packages='./tests/conformance' -- -v -tags conformance -count=1 -run TestOCIConformance &> distribution.txt", no_assert => 1, timeout => 1800;
    upload_logs "distribution.txt", failok => 1;
    # The conformance runner also writes its own reports
    script_run "tar czf distribution-results.tgz -C $results .";
    upload_logs "distribution-results.tgz", failok => 1;
    die "Testsuite failed" if script_run("test -s distribution.xml");
    patch_junit "distribution", $version, "distribution.xml";
    parse_extra_log(XUnit => "distribution.xml", timeout => 180);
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
