# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: syft
# Summary: Upstream syft CLI tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest';
use testapi;
use serial_terminal qw(select_serial_terminal);
use containers::bats;

my $syft_version;

sub setup {
    my $self = shift;
    $self->setup_pkgs(qw(docker git-core go1.27 syft));
    install_gotestsum;

    record_info "syft package info", script_output("rpm -qi syft");
    record_info "syft go version", script_output("go version -m /usr/bin/syft");
    record_info "syft version", script_output("syft version");

    configure_docker(selinux => 1);

    $syft_version = script_output "rpm -q --queryformat '%{VERSION}' syft";
    patch_sources "syft", "v$syft_version", "test/cli";
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;
    select_serial_terminal;

    my %env = (
        SYFT_BINARY_LOCATION => "/usr/bin/syft",
        SYFT_CHECK_FOR_APP_UPDATE => "false",
    );
    my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;

    # It runs the host binary inside an Alpine container, where the glibc build can't run
    my $skip = "TestDirectoryScanCompletesWithinTimeout";
    my $xml = "syft.xml";

    run_timeout_command "$env gotestsum --junitfile $xml --format standard-verbose -- ./test/cli/... -skip '$skip' &> syft.txt", no_assert => 1, timeout => 1800;
    upload_logs "syft.txt", failok => 1;
    die "Testsuite failed" if script_run("test -s $xml");

    # The SPDX validator runs out of Java heap memory on the large Debian SBOM
    my $suite = "github.com/anchore/syft/test/cli";
    my $spdx = "TestSpdxValidationTooling";
    my $debian = "debian:stable\@sha256:729c2433e196207749a86f1d86e0106822041bb280b4200cf7a4db97608f6d3a";
    my @xfails = (
        "${suite}::$spdx",
        "${suite}::$spdx/spdx_3.0_validation_tooling_json_$debian",
    );

    patch_junit "syft", $syft_version, $xml, @xfails;
    parse_extra_log(XUnit => $xml, timeout => 180);
}

sub cleanup {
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
