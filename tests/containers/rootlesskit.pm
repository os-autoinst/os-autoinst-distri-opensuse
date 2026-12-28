# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: rootlesskit
# Summary: Upstream rootlesskit tests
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

    my @pkgs = qw(bind-utils busybox docker docker-rootless-extras go1.27 iproute2 iptables jq netcat-openbsd nftables passt rootlesskit slirp4netns uuidd);
    $self->setup_pkgs(@pkgs);
    install_tap2junit;

    $version = script_output q(rpm -q --qf '%{VERSION}' rootlesskit);
    record_info("rootlesskit version", $version);
}

sub prepare_sources {
    patch_sources "rootlesskit", "v$version", "";

    run_command 'export PATH=$PATH:/usr/sbin:/sbin';
}

sub integration_tests {
    my %env = (
        DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER => "builtin",
    );
    my $env = join " ", map { "$_=$env{$_}" } sort keys %env;

    # Tests not run:
    # - integration-ipv6, integration-port, integration-port-source-ip: need busybox-httpd
    # - integration-propagation: needs a "/" without submounts
    # - vpnkit, lxc-user-nic and gvisor-tap-vsock network drivers: not packaged
    my @tests = (
        "integration-docker.sh",
        "integration-evacuate-cgroup2.sh",
        "integration-exit-code.sh",
        "integration-no-new-privs.sh",
        "integration-pdeathsig.sh",
        "integration-restart.sh",
        "integration-run-without-reap.sh",
        "integration-systemd-socket.sh",
        "integration-net.sh slirp4netns",
        "integration-net.sh slirp4netns --detach-netns",
        "integration-net.sh pasta",
        "integration-net.sh pasta --detach-netns",
    );

    my $tap = "/var/tmp/rootlesskit-integration.tap";
    my $xml = "/var/tmp/rootlesskit-integration.xml";

    run_command "cd hack";
    my @tap = ("TAP version 13", "1.." . scalar(@tests));
    my $i = 0;
    foreach my $test (@tests) {
        $i++;
        my $ret = run_timeout_command "$env ./$test", no_assert => 1, timeout => 600;
        push @tap, ($ret ? "not ok" : "ok") . " $i - $test";
    }
    run_command "cd ..";
    write_sut_file $tap, join("\n", @tap) . "\n";

    assert_script_run "tap2junit -o $xml $tap";
    my @xfails = (
        # https://bugs.passt.top/show_bug.cgi?id=243
        "rootlesskit-integration::11 - integration-net.sh pasta",
    );
    patch_junit "rootlesskit", $version, $xml, @xfails;
    parse_extra_log(XUnit => $xml, timeout => 180);
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;

    configure_rootless_docker;
    prepare_sources;
    integration_tests;
}

sub cleanup {
    cleanup_rootless_docker;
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
