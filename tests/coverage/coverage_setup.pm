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

# Parse "NAME VERSION-RELEASE" lines from rpm --qf output. rpm prints
# "package X is not installed" for missing packages; that line has more than
# two fields and is not matched.
sub rpm_versions {
    my ($output) = @_;
    my %evr;
    %evr = $output =~ /^(\S+) (\S+)$/mg;
    return \%evr;
}

# Pin each target's -debuginfo to the exact version of the package that is
# installed, so the symbol data belongs to the same build.
sub debuginfo_specs {
    my ($targets, $evr) = @_;
    return map { "$_-debuginfo=$evr->{$_}" } sort keys %$targets;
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
    while (my ($name, $url) = each(%repositories)) {
        # Priority 1: some HDD images already have a same-purpose debug repo (e.g. an
        # openQA asset-mirror one) baked in at a lower priority (higher number) that
        # only carries a curated package subset; ours must win so debuginfo actually
        # resolves against a repo that has it, not just one that was registered first.
        assert_script_run "zypper ar -e -f -p 1 $url $name";
    }

    # Install the target packages here and pin their -debuginfo afterwards, so
    # the debuginfo always belongs to the build that ends up installed.
    my (@packages, @binaries);
    while (my ($pkg, $targets) = each(%{$test_data->{coverage_targets}})) {
        push @packages, $pkg;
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
    push @packages, 'coverage-tools' unless $gitref;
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

    # Install the -debuginfo that belongs to the exact package build that is
    # installed. Asking for a bare "<pkg>-debuginfo" lets the solver pick any
    # version (for example a newer one from devel:tools), and funkoverage then
    # keeps only the exported symbols, silently reporting near-zero coverage.
    # Pin the installed VERSION-RELEASE instead; if the exact build is not
    # available the build-id check below fails the run rather than recording
    # wrong data.
    my %evr;
    my @todo = sort keys %{$test_data->{coverage_targets}};
    while (my @chunk = splice(@todo, 0, 20)) {
        my $out = script_output(q{rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n'} . ' ' . join(' ', @chunk), proceed_on_failure => 1);
        my $parsed = rpm_versions($out);
        %evr = (%evr, %$parsed);
    }
    my @unresolved = grep { !$evr{$_} } sort keys %{$test_data->{coverage_targets}};
    die "rpm query returned no version for: @unresolved" if @unresolved;

    my @specs = debuginfo_specs($test_data->{coverage_targets}, \%evr);
    while (my @chunk = splice(@specs, 0, 20)) {
        my $ret = zypper_call('--gpg-auto-import-keys in --allow-downgrade ' . join(' ', @chunk), exitcode => [0, 104], timeout => 1800);
        next if $ret == 0;
        # One unavailable exact version cancels the whole batch; install the
        # rest one by one so the build-id check below names only the real gaps.
        zypper_call("--gpg-auto-import-keys in --allow-downgrade $_", exitcode => [0, 104], timeout => 900) for @chunk;
    }

    # funkoverage maps functions through the debuginfo, so the build-id is the
    # real check, not the version string: a debug file from another build makes
    # it fall back to the exported symbols only. Fail instead of writing a
    # partial report that looks like a coverage regression.
    my $check = "missing=0\nfor b in @all_binaries; do\n";
    $check .= q{  id=$(eu-readelf -n "$b" 2>/dev/null | sed -n 's/.*Build ID: //p')};
    $check .= q{; [ -n "$id" ] && [ -e "/usr/lib/debug/.build-id/${id:0:2}/${id:2}.debug" ] || { echo "$b"; missing=1; }; };
    $check .= "\ndone\nexit \$missing\n";
    write_sut_file('/tmp/coverage_build_id_check.sh', $check);
    my @no_debug = grep { length } split /\n/, script_output('bash /tmp/coverage_build_id_check.sh', proceed_on_failure => 1);
    if (@no_debug) {
        upload_logs('/var/log/zypper.log', failok => 1);
        die "no matching debug file (build-id) for: @no_debug\nThe -debuginfo repository is behind the image; refusing to record coverage from mismatched symbols.";
    }

    # devel:tools is only needed for coverage-tools and perf. Remove it so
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
    # A binary that cannot be shimmed would silently contribute no data, so
    # fail and upload the log instead of writing an incomplete report.
    my @bin_chunks;
    while (@binaries) { push @bin_chunks, [splice(@binaries, 0, 15)] }
    my @shim_failed;
    for my $chunk (@bin_chunks) {
        my $cmd = 'funkoverage install ' . join(' ', @{$chunk}) . ' 2>&1 >> /tmp/fv_install.log';
        push @shim_failed, @$chunk if script_run($cmd, timeout => 300) != 0;
    }
    if (@shim_failed) {
        upload_logs('/tmp/fv_install.log', failok => 1);
        die "funkoverage install failed for: @shim_failed\nSee the uploaded fv_install.log; refusing to record incomplete coverage.";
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
