# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: bubblewrap
# Summary: Upstream bubblewrap tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use version;
use Utils::Architectures;
use containers::bats;

my $version;
my $src_dir = "/var/tmp/bubblewrap";
my $tap_dir = "/var/tmp/bubblewrap-tap";
my $fuse_dir = "/var/tmp/bubblewrap-fuse";

sub setup {
    my $self = shift;

    my @pkgs = qw(bubblewrap fuse-overlayfs gcc libcap-progs python3 python3-seccomp strace);
    push @pkgs, "python3-tap.py" unless is_sle;
    $self->setup_pkgs(@pkgs);
    install_tap2junit;

    switch_to_user;

    $version = script_output q(bwrap --version | awk '{ print $2 }');
    $version = "v$version";
    record_info("bubblewrap version", $version);

    patch_sources "bubblewrap", $version, "tests";

    run_command "gcc -o tests/try-syscall tests/try-syscall.c";

    run_command "mkdir -p $fuse_dir/lower $fuse_dir/upper $fuse_dir/work $fuse_dir/mnt";
    run_command "fuse-overlayfs -o lowerdir=$fuse_dir/lower,upperdir=$fuse_dir/upper,workdir=$fuse_dir/work $fuse_dir/mnt";
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;

    my %env = (
        # We do not use "meson test" because it sets BWRAP to the bwrap built from sources.
        BWRAP => "/usr/bin/bwrap",
        # Make the tests fail instead of skip if bwrap does not work at all
        BWRAP_MUST_WORK => 1,
    );
    my $env = join " ", map { "$_=$env{$_}" } sort keys %env;

    my @xfails = ();
    push @xfails, (
        # Architectures with the generic syscall table (aarch64, riscv64) have no chmod syscall
        # and the denylist in these tests blocks only chmod
        # https://github.com/containers/bubblewrap/pull/854
        "test-seccomp.py::3 - test_seccomp_denylist (__main__.Test.test_seccomp_denylist)",
        "test-seccomp.py::5 - test_seccomp_stacked (__main__.Test.test_seccomp_stacked)",
        "test-seccomp.py::6 - test_seccomp_stacked_allowlist_first (__main__.Test.test_seccomp_stacked_allowlist_first)",
    ) unless is_x86_64;

    my @tests = qw(test-run.sh test-seccomp.py);
    # test-sandbox.py was added in v0.12.0
    push @tests, "test-sandbox.py" if (version->parse(numeric_version($version)) >= version->parse("0.12.0"));

    run_command "rm -rf $tap_dir && mkdir -p $tap_dir";
    foreach my $test (@tests) {
        my $interpreter = ($test =~ /\.py$/) ? "python3" : "bash";
        my $ret = run_timeout_command "$env $interpreter $src_dir/tests/$test > $tap_dir/$test.tap 2> $tap_dir/$test.txt", no_assert => 1, timeout => 120;
        upload_logs "$tap_dir/$test.tap", log_name => "bubblewrap-$test.tap.txt", failok => 1;
        upload_logs "$tap_dir/$test.txt", log_name => "bubblewrap-$test.stderr.txt", failok => 1;
        record_info($test, "Exit code: $ret") if $ret;
    }

    run_command "tap2junit -o /var/tmp/bubblewrap.xml $tap_dir/*.tap";
    patch_junit "bubblewrap", $version, "/var/tmp/bubblewrap.xml", @xfails;
    parse_extra_log(XUnit => "/var/tmp/bubblewrap.xml", timeout => 180);

    script_run "fusermount3 -u $fuse_dir/mnt";
}

sub post_fail_hook {
    bats_post_hook;
}

sub post_run_hook {
    bats_post_hook;
}

1;
