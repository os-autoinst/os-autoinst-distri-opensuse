# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: docker-compose
# Summary: Upstream docker-compose tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use version;
use utils;
use Utils::Architectures;
use containers::bats;

my $docker_compose = "/usr/lib/docker/cli-plugins/docker-compose";
my $version;

sub setup {
    my $self = shift;
    my @pkgs = qw(docker docker-buildx docker-compose go1.27 make openssl);
    $self->setup_pkgs(@pkgs);

    record_info "docker-compose package info", script_output("rpm -qi docker-compose");
    record_info "docker-compose go version", script_output("go version -m $docker_compose");

    $version = script_output qq($docker_compose version | awk '{ print \$4 }');
    $version = "v$version" if ($version !~ /^v/);
    record_info "docker-compose version", $version;

    # docker-compose tests needs to be patched upstream to support SELinux
    configure_docker(selinux => 0, tls => 1);

    # Some tests need this file
    run_command "mkdir /root/.docker || true";
    run_command "touch /root/.docker/config.json";

    patch_sources "compose", $version, "pkg/e2e";
}


sub test ($target) {
    my %env = (
        COMPOSE_E2E_BIN_PATH => $docker_compose,
        # This test fails on v2.39.2 at least
        EXCLUDE_E2E_TESTS => 'TestWatchMultiServices',
    );
    # Fails on non-x86_64 with: "exec /transform: exec format error"
    $env{EXCLUDE_E2E_TESTS} .= "|TestConvertAndTransformList" unless is_x86_64;
    my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;

    # Extract "v2" or "v5" from $version
    my $v = substr($version, 0, 2);
    my @xfails = ();
    push @xfails, (
        # These fail with Docker v29: https://github.com/docker/compose/issues/13565
        # and multi-arch may need the containerd image store as documented here:
        # https://docs.docker.com/build/building/multi-platform/
        "github.com/docker/compose/$v/pkg/e2e::TestBuildPlatformsStandardErrors",
        "github.com/docker/compose/$v/pkg/e2e::TestBuildPlatformsStandardErrors/builder_does_not_support_multi-arch",
        "github.com/docker/compose/$v/pkg/e2e::TestLocalComposeRun",
        "github.com/docker/compose/$v/pkg/e2e::TestLocalComposeRun/compose_run_-rm_with_stop_signal",
        # Flaky tests:
        "github.com/docker/compose/$v/pkg/e2e::TestBuildTLS",
        "github.com/docker/compose/$v/pkg/e2e::TestUpDependenciesNotStopped",
        "github.com/docker/compose/$v/pkg/e2e::TestUpStopWithLogsMixed",
        "github.com/docker/compose/$v/pkg/e2e::TestWatch",
        "github.com/docker/compose/$v/pkg/e2e::TestWatch/debian",
    ) unless (is_tumbleweed);
    push @xfails, (
        # The jobs extension probe doesn't offer ALPN h2, so it fails on the TLS daemon:
        # https://github.com/docker/cli/pull/7183
        # https://github.com/docker/compose/pull/14656
        "github.com/docker/compose/$v/internal/e2e::TestCreateRegistersScheduledJobs",
        "github.com/docker/compose/$v/internal/e2e::TestDownWithoutJobsExtension",
        "github.com/docker/compose/$v/internal/e2e::TestRunAlreadyRegisteredScheduledJob",
        "github.com/docker/compose/$v/internal/e2e::TestRunJobWithoutJobsExtension",
        "github.com/docker/compose/$v/internal/e2e::TestRunUnregisteredScheduledJob",
        "github.com/docker/compose/$v/internal/e2e::TestUpNoStartRegistersScheduledJobs",
        "github.com/docker/compose/$v/internal/e2e::TestUpRegistersScheduledJobs",
        "github.com/docker/compose/$v/internal/e2e::TestUpRejectsScheduledJobsWithExtensionOff",
        "github.com/docker/compose/$v/internal/e2e::TestUpWithOnlyJobsReturns",
    ) if (is_tumbleweed);

    run_timeout_command "$env make $target &> $target.txt", no_assert => 1, timeout => 3600;
    upload_logs "$target.txt", failok => 1;
    assert_script_run "mv /tmp/report/report.xml $target.xml";
    die "Testsuite failed" if script_run("test -s $target.xml");
    patch_junit "docker-compose", $version, "$target.xml", @xfails;
    parse_extra_log(XUnit => "$target.xml", timeout => 180);
}

sub run {
    my ($self, $args) = @_;

    select_serial_terminal;
    $self->setup;

    select_serial_terminal;
    run_command "cd /var/tmp/compose";
    run_command 'PATH=$PATH:/var/tmp/compose/bin/build';

    # We don't run the e2e-compose-standalone target as this is deprecated:
    # https://docs.docker.com/compose/install/standalone/
    my @targets = split(/\s+/, get_var("RUN_TESTS", "e2e-compose"));
    test $_ foreach (@targets);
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
