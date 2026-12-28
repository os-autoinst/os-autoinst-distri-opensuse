# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: crun
# Summary: Upstream crun tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use File::Basename;
use Utils::Architectures;
use containers::bats;

my $version;
my $tap_dir = "/var/tmp/crun-tap";

sub setup {
    my $self = shift;

    my @pkgs = qw(criu crun gcc glibc-devel-static libcriu2 libseccomp-devel python3);
    $self->setup_pkgs(@pkgs);
    install_tap2junit;
}

sub prepare_sources {
    # "crun --version" reports UNKNOWN as version on some builds
    $version = script_output q(rpm -q --qf '%{VERSION}' crun);
    record_info("crun version", $version);

    patch_sources "crun", $version, "tests";

    # The tests need a statically linked init. Build it without autotools.
    run_command "printf '#define HAVE_LINUX_IOPRIO_H 1\\n#define HAVE_ERROR_H 1\\n#define HAVE_SECCOMP 1\\n' > /var/tmp/config.h";
    run_command "gcc -O2 -I/var/tmp -I/usr/include/libseccomp -static -o tests/init tests/init.c";
}

sub run_tests ($user) {
    my %env = (
        OCI_RUNTIME => "/usr/bin/crun",
    );
    my $env = join " ", map { "$_=$env{$_}" } sort keys %env;

    my @xfails = (
        # The test parses the commit from "crun --version" with \w+, which stops at the dot in "1.31"
        "test_oci_features.py::1 - crun-features",
    );
    push @xfails, (
        # CRIU memory tracking needs soft-dirty pages, which are not supported on aarch64
        # These tests are skipped in the rootless run because CRIU requires root
        "test_checkpoint_restore.py::14 - checkpoint-restore-pre-dump",
        "test_checkpoint_restore.py::16 - checkpoint-restore-pre-dump-page-server",
    ) if (is_aarch64 && $user eq "root");
    push @xfails, (
        # The test masks /proc/acpi, which doesn't exist on ppc64le
        "test_paths.py::4 - masked-dir-nlink",
    ) if (is_ppc64le);

    my $tap = "$tap_dir/$user";
    my $xml = "/var/tmp/crun-$user.xml";

    assert_script_run "rm -rf $tap && mkdir -p $tap";
    # Get the list of tests from the Makefile
    my @tests = split /\s+/, script_output "sed -n '/^PYTHON_TESTS/,/^\$/p' Makefile.am | grep -o 'tests/test_[a-z_0-9]*\\.py'";
    foreach my $test (@tests) {
        my $name = basename($test);
        # The tests exit with 0 even when some of them fail, so we rely on the TAP output
        run_timeout_command "$env python3 $test > $tap/$name.tap", no_assert => 1, timeout => 900;
    }

    assert_script_run "tap2junit -o $xml $tap/*.tap";
    patch_junit "crun", $version, $xml, @xfails;
    parse_extra_log(XUnit => $xml, timeout => 180);
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;

    switch_to_user;
    prepare_sources;
    run_tests("user");

    switch_to_root;
    run_tests("root");
}

sub post_fail_hook {
    bats_post_hook;
}

sub post_run_hook {
    bats_post_hook;
}

1;
