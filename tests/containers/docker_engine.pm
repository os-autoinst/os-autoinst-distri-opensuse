# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: docker
# Summary: Upstream moby e2e tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal;
use version_utils;
use version;
use utils;
use Utils::Architectures;
use containers::bats;

my $version;
my @test_dirs;

sub setup {
    my $self = shift;
    my @pkgs = qw(containerd-ctr distribution-registry docker docker-buildx docker-rootless-extras glibc-devel go1.27 nftables-devel openssl rootlesskit selinux-tools skopeo);
    # To test cross-platform builds
    push @pkgs, "qemu-linux-user" unless is_sle("<16");
    $self->setup_pkgs(@pkgs);

    record_info "dockerd go version", script_output("go version -m \$(command -v dockerd)");

    configure_docker(selinux => 1, tls => 0, insecure_registries => ["127.0.0.1:5000"]);

    # The docker package ships docker-af-vsock-deny.cil but doesn't load it.
    # Apply workaround from https://bugzilla.opensuse.org/show_bug.cgi?id=1278193#c10
    my $vsock_cil = "/usr/share/docker/selinux/docker-af-vsock-deny.cil";
    run_command "semodule -i $vsock_cil" if (!is_sle("<16") && script_run("test -f $vsock_cil") == 0);

    # https://docs.docker.com/build/building/multi-platform/
    run_command "docker run --privileged --rm tonistiigi/binfmt --install all" unless is_sle("<16");

    # Tests use "ctr"
    run_command "cp /usr/sbin/containerd-ctr /usr/local/bin/ctr";

    $version = script_output "docker version --format '{{.Client.Version}}' 2>/dev/null", proceed_on_failure => 1;
    $version =~ s/-ce$//;
    $version = "docker-v$version";
    record_info "docker version", $version;

    # Used by skopeo in containers/download-frozen-image.sh
    configure_podman_mirror;
    run_command "ln -s /var/tmp/docker-frozen-images /";

    configure_rootless_docker if get_var("ROOTLESS");

    install_gotestsum;

    patch_sources "moby", $version, "integration";

    # "unprivilegeduser" is hard-coded in the tests
    run_command qq(find -name '*.go' -exec sed -i 's/"unprivilegeduser"/"$testapi::username"/g' {} +) if get_var("ROOTLESS");

    # Build test helpers
    run_command "cp -f vendor.mod go.mod || true";
    run_command "cp -f vendor.sum go.sum || true";
    run_command '(cd testutil/fixtures/plugin/basic && go mod init docker-basic-plugin && go build -o $GOPATH/bin/docker-basic-plugin) || true';

    if (my $test_dirs = get_var("RUN_TESTS", "")) {
        @test_dirs = split(/,/, $test_dirs);
    } else {
        # Ignore the tests in these directories in integration/
        # as they fail in the current openQA setup
        my @ignore_dirs = (
            "network.*",
            "plugin.*",
        );
        my $ignore_dirs = join "|", map { "integration/$_" } @ignore_dirs;
        # Adapted from https://build.opensuse.org/projects/openSUSE:Factory/packages/docker/files/docker-integration.sh
        @test_dirs = split(/\n/, script_output(qq(go list -test -f '{{- if ne .ForTest "" -}}{{- .Dir -}}{{- end -}}' ./integration/... | sed "s,^\$(pwd)/,," | grep -vxE '($ignore_dirs)')));
    }
    record_info("test_dirs", join(" ", @test_dirs));

    run_command "mkdir ~/.docker || true";
    run_command "echo {} > ~/.docker/config.json";

    # Preload Docker images used for testing
    my $frozen_images = script_output q(grep -oE '[[:alnum:]./_-]+:[[:alnum:]._-]+@sha256:[0-9a-f]{64}' Dockerfile | xargs echo);
    assert_script_run "curl -o contrib/download-frozen-image-v2.sh " . data_url("containers/download-frozen-image.sh");
    run_command "contrib/download-frozen-image-v2.sh /var/tmp/docker-frozen-images $frozen_images", timeout => 300;
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;

    my $firewall_backend = get_var("FIREWALL_BACKEND", script_output "docker info -f '{{ .FirewallBackend.Driver }}' | awk -F+ '{ print \$1 }'");
    record_info "firewall backend", $firewall_backend;
    my $test_no_firewalld = ($firewall_backend eq "iptables") ? "true" : "";

    my $docker_dest = "/var/tmp/moby/bundles/tmp";
    run_command "mkdir -p $docker_dest";

    my %env = (
        DOCKER_INTEGRATION_DAEMON_DEST => $docker_dest,
        DOCKER_FIREWALL_BACKEND => $firewall_backend,
        DOCKER_TEST_NO_FIREWALLD => $test_no_firewalld,
        DOCKER_ROOTLESS => get_var("ROOTLESS", ""),
        TZ => "UTC",
    );
    # Workaround for bsc#1294130 - rootless docker v29.9.x doesn't work with rootlesskit v1.1.1
    $env{DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS} = "false" if (is_sle("<16") && get_var("ROOTLESS"));

    my @xfails = (
        # We don't yet support CDI
        "github.com/moby/moby/v2/integration/container::TestEtcCDI",
        # Flaky tests:
        "github.com/moby/moby/v2/integration/container::TestContainerRestartWithCancelledRequest",
        "github.com/moby/moby/v2/integration/container::TestHealthKillContainer",
        "github.com/moby/moby/v2/integration/container::TestNetworkLocalhostTCPNat",
        "github.com/moby/moby/v2/integration/container::TestStopContainerWithTimeout",
        "github.com/moby/moby/v2/integration/container::TestStopContainerWithTimeout/too_small_timeout:_expect_forceful_container_kill",
        "github.com/moby/moby/v2/integration/container::TestStopContainerWithTimeout/unlimited_timeout:_expect_graceful_container_stop",
        "github.com/moby/moby/v2/integration/container::TestStopContainerWithTimeoutCancel",
        "github.com/moby/moby/v2/integration/container::TestWaitRestartedContainer",
        "github.com/moby/moby/v2/integration/container::TestWaitRestartedContainer/next-exit",
        "github.com/moby/moby/v2/integration/service::TestRestoreEncryptedOverlayRulesOnFirewalldReload",
        "github.com/moby/moby/v2/integration/service::TestRestoreIngressRulesOnFirewalldReload",
    );
    # Cross-platform builds only work on 15-SP6+
    push @xfails, (
        "github.com/moby/moby/v2/integration/image::TestAPIImageHistoryCrossPlatform",
    ) if (is_sle("<16"));
    # These tests fail on Docker v29.9.2 because they need --detach-netns (rootlesskit v2+) to reach the host's loopback
    push @xfails, (
        "github.com/moby/moby/v2/integration/container::TestLinksEtcHostsContentMatch",
        "github.com/moby/moby/v2/integration/container::TestNetworkLoopbackNat",
        "github.com/moby/moby/v2/integration/image::TestImageImportBadSrc",
        "github.com/moby/moby/v2/integration/image::TestImageImportBadSrc/encoded_path_via_trimmed_URL",
        "github.com/moby/moby/v2/integration/image::TestImageImportBadSrc/missing_file_via_full_URL",
        "github.com/moby/moby/v2/integration/image::TestImageImportBadSrc/missing_file_via_trimmed_URL",
        "github.com/moby/moby/v2/integration/image::TestImagePullStoredDigestForOtherRepo",
        "github.com/moby/moby/v2/integration/image::TestImagePullWithExistingSnapshot",
    ) if (is_sle("<16") && get_var("ROOTLESS"));
    # Fails with "assertion failed: error is not nil: fork/exec /lib64/ld-linux-x86-64.so.2: no such file or directory"
    push @xfails, (
        "github.com/moby/moby/v2/integration/container::TestStatsNetworkStats",
    ) if (get_var("ROOTLESS"));
    push @xfails, (
        # These fail due to https://bugzilla.suse.com/show_bug.cgi?id=1278193
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied",
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied/AF_ALG",
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied/AF_VSOCK",
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied/socketcall_int80",
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied/socketcall_int80/AF_ALG",
        "github.com/moby/moby/v2/integration/container::TestExecSocketDenied/socketcall_int80/AF_INET",
    ) if (is_sle(">=16") || get_var("DOCKER_SELINUX"));
    # NRI is New Relic infrastructure which we don't support.
    # This is fixed in Docker v29.7 on Tumbleweed so likely a test issue.
    push @xfails, (
        "github.com/moby/moby/v2/integration/daemon/nri::TestNRIReload",
    ) if (is_sle);

    my $tags = "apparmor selinux seccomp pkcs11";

    foreach my $dir (@test_dirs) {
        my $report = $dir =~ s|/|-|gr;
        my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;
        run_command "pushd $dir";
        run_timeout_command "$env gotestsum --junitfile $report.xml --format standard-verbose ./... -- -tags '$tags' |& tee -a /var/tmp/report.txt", no_assert => 1, timeout => 900;
        patch_junit "docker", $version, "$report.xml", @xfails;
        parse_extra_log(XUnit => "$report.xml", timeout => 180);
        run_command "popd";
    }
    upload_logs "/var/tmp/report.txt", failok => 1;
}

sub cleanup {
    cleanup_rootless_docker if get_var("ROOTLESS");
    select_serial_terminal;
    script_run "rm -f /usr/local/bin/{ctr,docker,ping}";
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
