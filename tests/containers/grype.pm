# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: grype
# Summary: Upstream grype CLI tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest';
use testapi;
use serial_terminal qw(select_serial_terminal);
use containers::bats;

my $grype_version;

sub setup {
    my $self = shift;
    $self->setup_pkgs(qw(docker git-core go1.27 grype));
    install_gotestsum;

    record_info "grype package info", script_output("rpm -qi grype");
    record_info "grype go version", script_output("go version -m /usr/bin/grype");
    record_info "grype version", script_output("grype version");

    configure_docker(selinux => 1);

    $grype_version = script_output "rpm -q --queryformat '%{VERSION}' grype";
    patch_sources "grype", "v$grype_version", "test/cli";

    # The tests look for the binary in the goreleaser snapshot directory and build it from source otherwise
    my %suffix = (x86_64 => "_v1", aarch64 => "_v8.0", ppc64le => "_power8", s390x => "");
    my $arch = get_required_var("ARCH");
    my $snapshot = "snapshot/linux-build_linux_" . go_arch($arch) . ($suffix{$arch} // "");
    run_command "mkdir -p $snapshot";
    run_command "cp /usr/bin/grype $snapshot/";
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;
    select_serial_terminal;

    my %env = (
        GRYPE_BINARY_LOCATION => "/usr/bin/grype",
        GRYPE_CHECK_FOR_APP_UPDATE => "false",
    );
    my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;
    my $xml = "grype.xml";

    # Most tests download the vulnerability DB (a few GB when unpacked)
    run_timeout_command "$env gotestsum --junitfile $xml --format standard-verbose -- ./test/cli/... &> grype.txt", no_assert => 1, timeout => 1800;
    upload_logs "grype.txt", failok => 1;
    die "Testsuite failed" if script_run("test -s $xml");

    my $suite = "github.com/anchore/grype/test/cli";
    my $subprocess = "TestSubprocessStdin";
    my @xfails = (
        # It runs the host binary inside node and java containers, where the glibc build can't run
        "${suite}::$subprocess",
        "${suite}::$subprocess/ensure_can_be_used_by_java_subprocess_(without_hanging)",
        "${suite}::$subprocess/ensure_can_be_used_by_node_subprocess_(without_hanging)",
    );

    patch_junit "grype", $grype_version, $xml, @xfails;
    parse_extra_log(XUnit => $xml, timeout => 180);
}

sub cleanup {
    cleanup_docker;
}

sub post_run_hook {
    bats_post_hook;
    cleanup;
}

sub post_fail_hook {
    bats_post_hook;
    cleanup;
}

1;
