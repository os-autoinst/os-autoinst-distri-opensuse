# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: distribution-registry
# Summary: Upstream distribution tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use containers::bats;

my $version;

sub setup {
    my $self = shift;
    my @pkgs = qw(distribution-registry go1.27);
    $self->setup_pkgs(@pkgs);
    install_gotestsum;

    record_info "distribution-registry package info", script_output("rpm -qi distribution-registry");
    record_info "registry go version", script_output("go version -m \$(command -v registry)");

    $version = script_output q(registry --version | awk '{ print $3 }');
    $version =~ s/\+.*//;
    $version = "v$version" if ($version !~ /^v/);
    record_info "distribution version", $version;

    patch_sources "distribution", $version, ".";
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;
    select_serial_terminal;

    # The storage driver tests for cloud providers are skipped without credentials.
    run_timeout_command "gotestsum --junitfile distribution.xml --format standard-verbose --packages='./...' -- -v -tags grpcnotrace -short &> distribution.txt", no_assert => 1, timeout => 1800;
    upload_logs "distribution.txt", failok => 1;
    die "Testsuite failed" if script_run("test -s distribution.xml");
    patch_junit "distribution", $version, "distribution.xml";
    parse_extra_log(XUnit => "distribution.xml", timeout => 180);
}

sub post_fail_hook {
    bats_post_hook;
}

sub post_run_hook {
    bats_post_hook;
}

1;
