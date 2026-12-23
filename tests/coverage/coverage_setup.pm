# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Summary: setup coverage tooling
# Maintainer: Andrea Manzini <andrea.manzini@suse.com>

# test_data in the YAML schedule must contain:
#   coverage_targets: hash of package_name -> binary (scalar) or [list of binaries]
#   helper_packages:  (optional) packages needed to make tests work, but NOT instrumented
#
# Example:
#   test_data:
#     helper_packages:
#       - wget
#     coverage_targets:
#       curl: /usr/bin/curl
#       net-snmp:
#         - /usr/bin/snmpget
#         - /usr/bin/snmpset
#
# BINARY_COVERAGE_GITREF: if set, build funkoverage from source on the SUT instead
# of installing the packaged coverage-tools RPM. Value must be a full git clone URL
# (any fork/branch works, e.g. a URL with a #branch suffix), not just a branch name.
# Upstream reference: https://github.com/ilmanzo/BinaryCoverage
# Example: BINARY_COVERAGE_GITREF=https://github.com/ilmanzo/BinaryCoverage#main
# The branch must provide "funkoverage install --strict" (BinaryCoverage >= 0.8.8,
# which also fails on missing debuginfo);
# this module always passes --strict and fails on an older branch without it.

use Mojo::Base 'opensusebasetest';
use testapi;
use utils;
use version_utils qw (is_sle has_selinux is_tumbleweed);
use serial_terminal 'select_serial_terminal';
use scheduler 'get_test_suite_data';
use repo_tools 'add_qa_head_repo';

# postgres's initdb bootstrap makes tens of thousands of instrumented
# function calls; under full eBPF tracing that consistently costs ~90s of
# CPU time even though postgresql.service itself starts up fine, which on
# slower/shared CI hardware exceeds systemd's default TimeoutStartSec and
# fails the unit before postgres ever gets a chance to finish.
# See https://github.com/ilmanzo/BinaryCoverage/issues/152
#
# Returns true on success, false (without dying) on failure, so this
# best-effort enhancement can't abort the rest of coverage setup.
sub raise_postgres_start_timeout {
    return 0 if script_run('mkdir -p /etc/systemd/system/postgresql.service.d') != 0;
    write_sut_file('/etc/systemd/system/postgresql.service.d/coverage_timeout.conf', "[Service]\nTimeoutStartSec=150\n");
    # systemctl is instrumented at this point and can take well over the
    # default 30s to start (BinaryCoverage#163); a timeout must not abort setup.
    my $ret = eval { script_run('systemctl daemon-reload', timeout => 180) };
    return defined($ret) && $ret == 0;
}

# The shim carries cap_bpf,cap_perfmon,cap_dac_read_search,cap_sys_resource+ep.
# The kernel refuses execve with EPERM when an effective file capability is
# outside the bounding set, so snapperd.service (which restricts it) fails
# with 203/EXEC. CapabilityBoundingSet= entries add up, so this extends the
# upstream list.
sub allow_shim_caps_for_snapperd {
    return 0 if script_run('mkdir -p /etc/systemd/system/snapperd.service.d') != 0;
    write_sut_file('/etc/systemd/system/snapperd.service.d/coverage_caps.conf',
        "[Service]\nCapabilityBoundingSet=CAP_BPF CAP_PERFMON CAP_DAC_READ_SEARCH CAP_SYS_RESOURCE\n");
    my $ret = eval { script_run('systemctl daemon-reload', timeout => 180) };
    return defined($ret) && $ret == 0;
}

sub run {
    select_serial_terminal;
    # enable debug repos
    # on Tumbleweed does not have debuginfo in to-be-tested snapshots, except for selected package

    # TODO maybe not the best way, but it works
    my $test_data = get_test_suite_data();
    my $gitref = get_var('BINARY_COVERAGE_GITREF');

    my %repositories;    # an hash of repositories to add

    if (is_sle '>=15-SP4') {
        # TODO adapt the check for Leap and SLE, as the debug repos are not in the same place
        add_qa_head_repo;
        # enable debug repos
        assert_script_run q(zypper mr -e $(zypper lr | awk '/Debug/ {print $1}'));
        my $version = get_required_var('VERSION');
        my $baseurl = 'http://download.suse.de/ibs/SUSE/Products';
        my $debug_suffix = 'x86_64/product_debug/';
        %repositories = (
            basesystem_debug => "$baseurl/SLE-Module-Basesystem/$version/$debug_suffix",
            serverapp_debug => "$baseurl/SLE-Module-Server-Applications/$version/$debug_suffix",
            legacy_debug => "$baseurl/SLE-Module-Legacy/$version/$debug_suffix",
            scripting_debug => "$baseurl/SLE-Module-Web-Scripting/$version/$debug_suffix",
        );
    } else {
        # set SELinux to permissive, as it is not supported by coverage tools
        assert_script_run 'setenforce 0' if has_selinux;
        %repositories = (
            devtools => 'http://download.opensuse.org/repositories/devel:/tools/openSUSE_Tumbleweed',
            main => 'http://download.opensuse.org/tumbleweed/repo/oss/',
            update => 'http://download.opensuse.org/update/tumbleweed/',
            debug => 'http://download.opensuse.org/debug/tumbleweed/repo/oss/');
        if (is_tumbleweed) {
            # The image's snapshot repos mixed with the download.opensuse.org
            # ones cause file conflicts when a package split is only in one of
            # them, and every extra repo multiplies the cost of each
            # instrumented zypper call. non-oss is re-added from the same
            # source so all repos stay at the same point in time.
            zypper_call('mr -d --all');
            $repositories{non_oss} = 'http://download.opensuse.org/tumbleweed/repo/non-oss/';
        }
    }
    my $default_prio = 99;
    while (my ($name, $url) = each(%repositories)) {
        # Repos we add must outrank a same-purpose debug repo the HDD image may
        # already have registered at a lower priority (higher number). devel:tools
        # is the exception: it only needs to provide coverage-tools, so it stays
        # at zypper's default priority to keep its newer builds of distribution
        # packages (e.g. cpupower-debuginfo) from replacing the build that
        # matches the installed package.
        my $prio = $name eq 'devtools' ? $default_prio : 1;
        assert_script_run "zypper ar -e -f -p $prio $url $name";
    }

    # install coverage tools + debuginfo, and any helper packages
    my (@packages, @binaries);
    while (my ($pkg, $targets) = each(%{$test_data->{coverage_targets}})) {
        push @packages, $pkg, $pkg . '-debuginfo';
        my @pkg_bins = ref($targets) eq 'ARRAY' ? @$targets : ($targets);
        push @binaries, @pkg_bins;
    }
    # keep a copy before the destructive splice loop below empties @binaries
    my @all_binaries = @binaries;

    # Instrumented snapperd makes cleaning up zypper's pre/post snapshots too
    # slow in snapper_cleanup. No solvable matches, so the plugin creates none.
    # Write it before the package installation below, which is what creates
    # those snapshots.
    if (grep { m{/snapper$} } @all_binaries) {
        write_sut_file('/etc/snapper/zypp-plugin.conf',
            qq{<?xml version="1.0" encoding="utf-8"?>\n<snapper-zypp-plugin-conf>\n  <solvables/>\n</snapper-zypp-plugin-conf>\n});
    }

    for (@{$test_data->{helper_packages} // []}) {
        push @packages, $_;
    }
    push @packages, 'elfutils';
    # 0.8.8: "install --strict" refuses missing debuginfo and debuginfo from another build.
    push @packages, q{'coverage-tools>=0.8.8'} unless $gitref;
    # Split into batches of 20 to avoid serial console buffer overflow
    my @pkg_chunks;
    my @_pkgs = @packages;
    while (@_pkgs) { push @pkg_chunks, [splice(@_pkgs, 0, 20)] }
    for my $chunk (@pkg_chunks) {
        # The image can be ahead of the repositories; let the solver apply
        # the repository version instead of cancelling on a downgrade.
        my $cmd = '--gpg-auto-import-keys in --allow-downgrade ' . join(' ', @{$chunk});
        # A chunk can pull well over 1 GiB of debuginfo/debugsource. A slow
        # or mirror-hopping download exceeds the 700 s zypper default.
        my $ret = zypper_call($cmd, exitcode => [0, 8, 106], timeout => 1800);
        if ($ret != 0) {
            record_info('Retry', "zypper returned $ret, retrying after ref");
            zypper_call('--gpg-auto-import-keys ref', exitcode => [0, 106]);
            zypper_call($cmd, timeout => 1800);
        }
    }

    # --allow-downgrade does not downgrade a package named on the command line,
    # so a target newer in the image than in the repositories keeps its build
    # while its debuginfo comes from the repository, and "funkoverage install
    # --strict" refuses the binary. Install the build its debuginfo matches.
    my %evr = map { split / / } split /\n/, script_output(q{rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}\n'});
    my @realign = map { "$_-" . $evr{"$_-debuginfo"} }
      grep { $evr{$_} && $evr{"$_-debuginfo"} && $evr{$_} ne $evr{"$_-debuginfo"} }
      sort keys %{$test_data->{coverage_targets}};
    if (@realign) {
        record_info('debuginfo match', "Installing the builds the debuginfo matches:\n@realign");
        while (@realign) {
            my $chunk = join(' ', splice(@realign, 0, 20));
            zypper_call("in --oldpackage --allow-downgrade $chunk", timeout => 1800);
        }
    }

    # devel:tools is only needed for coverage-tools. Remove it so
    # YaST-based tests do not stop on its key import dialog.
    script_run('zypper rr devtools') if $repositories{devtools};
    # Every later instrumented zypper call loads the large debug repo, about
    # 17s each. Later modules do not need debuginfo.
    my @debug_repos = grep { /debug/i } keys %repositories;
    zypper_call("mr -d @debug_repos") if @debug_repos;

    # sets up the environment for coverage
    my $log_dir = '/var/coverage/data';

    assert_script_run "mkdir -m 0777 -p $log_dir";

    if (grep { m{/snapper$} } @all_binaries) {
        # Config and quota persist on disk, so prepare them without the
        # daemon. The default config ships QGROUP="", so check the value.
        my $config = script_run('test -f /etc/snapper/configs/root || snapper --no-dbus create-config /');
        my $quota = script_run(q{grep -q '^QGROUP="[^"]\+"' /etc/snapper/configs/root || snapper --no-dbus setup-quota}, timeout => 300);
        record_info('snapper setup', "config=$config quota=$quota", result => ($config || $quota) ? 'softfail' : 'ok');
    }

    if ($gitref) {
        # build funkoverage from source instead of using the packaged coverage-tools.
        # $gitref is a full git URL (any fork), optionally with a '#branch' suffix.
        zypper_call 'in go git libcap-progs elfutils';
        my ($repo_url, $branch) = split /#/, $gitref, 2;
        assert_script_run 'git clone --depth 1 ' . ($branch ? "--branch $branch " : '')
          . "'$repo_url' /opt/BinaryCoverage", timeout => 300;
        assert_script_run 'cd /opt/BinaryCoverage && ./build.sh', timeout => 600;
        # build.sh's output path isn't pinned by contract; locate then install it.
        # funkoverage-shim must sit alongside funkoverage: install runs 'funkoverage
        # install' which shims target binaries and looks up the shim next to itself.
        assert_script_run 'install -m 0755 '
          . '"$(find /opt/BinaryCoverage -maxdepth 2 -type f -name funkoverage | head -1)" '
          . '/usr/local/bin/funkoverage';
        assert_script_run 'install -m 0755 '
          . '"$(find /opt/BinaryCoverage -maxdepth 2 -type f -name funkoverage-shim | head -1)" '
          . '/usr/local/bin/funkoverage-shim';
    }

    # set capabilities to run eBPF programs without root privileges
    assert_script_run 'funkoverage setup';

    # Wrap the binaries that will be instrumented for coverage. Split into
    # batches to keep each command within the serial console input buffer.
    # --strict fails on a debug file from another build (a lagging debug repo,
    # an infrastructure problem) instead of tracing with wrong symbols, and,
    # since coverage-tools 0.8.8, on a binary with no debug file at all: list
    # every binary under the package that ships its debuginfo.
    # funkoverage keeps going after a failed target and logs each one, so a
    # non-zero batch still names the binaries that failed.
    my $install_log = '/tmp/fv_install.log';
    my @bin_chunks;
    while (@binaries) { push @bin_chunks, [splice(@binaries, 0, 15)] }
    my $batch_failed = 0;
    for my $chunk (@bin_chunks) {
        my $cmd = "funkoverage install --strict " . join(' ', @{$chunk}) . " >> $install_log 2>&1";
        $batch_failed++ if script_run($cmd, timeout => 300) != 0;
    }
    # forEachBinary logs every target it could not install and moves on, so the
    # log names the individual failures even though the batch exits with one status.
    my @shim_failed = grep { length } split /\n/, script_output("sed -n 's/^install error for //p' $install_log 2>/dev/null | cut -d: -f1");
    # "will run untraced" means a service unit's sandbox stops the eBPF probe,
    # so that service contributes no coverage. Surface it; --strict does not fail on it.
    my @untraced = grep { length } split /\n/, script_output("grep -F 'will run untraced' $install_log 2>/dev/null || true");
    record_info('untraced services', join("\n", @untraced)) if @untraced;
    # Upload the log either way: it holds the untraced warnings and, on failure,
    # funkoverage's errors.
    upload_logs($install_log, failok => 1);
    if ($batch_failed) {
        my $failed = @shim_failed ? "@shim_failed" : '(none named in the log; see the uploaded fv_install.log)';
        die "funkoverage install --strict failed for: $failed\n";
    }

    if (grep { /\/postgres$/ } @all_binaries) {
        if (raise_postgres_start_timeout()) {
            record_info('postgres timeout', 'Raised postgresql.service TimeoutStartSec to 150s to cover coverage instrumentation overhead (issue #152)');
        }
        else {
            record_info('postgres timeout', 'Failed to raise postgresql.service TimeoutStartSec', result => 'softfail');
        }
    }

    if (grep { m{/snapperd$} } @all_binaries) {
        my $ok = allow_shim_caps_for_snapperd();
        record_info('snapperd caps', $ok ? 'Added the shim capabilities to the snapperd.service bounding set' : 'Failed to add the snapperd.service drop-in',
            result => $ok ? 'ok' : 'softfail');
    }
    # coverage_report runs even after a fatal failure; tell it there is data.
    set_var('COVERAGE_SETUP_DONE', 1);
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;
