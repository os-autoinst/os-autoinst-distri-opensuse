# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
#
# Summary: Zypper / transactional-update plumbing for public cloud tests
# Maintainer: QE-C team <qa-c@suse.de>

package publiccloud::zypper;

=encoding UTF-8

=head1 NAME

publiccloud::zypper - Zypper / transactional-update plumbing for public cloud tests

=head1 SYNOPSIS

    use publiccloud::zypper qw(pc_pkg_call pc_refresh pc_add_repo);

    pc_refresh($instance);
    pc_add_repo($instance, 'my-repo', 'http://example.com/repo');
    pc_pkg_call($instance, 'in some-package');

=head1 DESCRIPTION

Centralises all package-management interactions with remote public cloud
instances (and a small helper for local installations). On transactional
systems, package-changing operations are transparently routed through
C<transactional-update>; refresh and repository management always go
through plain C<zypper>.

=head1 PUBLIC API

=over 4

=item L</pc_zypper_call>           - plain C<sudo zypper -n ...>

=item L</pc_transactional_call>    - plain C<sudo transactional-update -n ...>

=item L</pc_pkg_call>              - smart dispatch based on C<is_transactional()>

=item L</pc_refresh>               - C<zypper ref> (always plain; poo#195920)

=item L</pc_add_repo>              - add a GPG-checked repository

=item L</pc_wait_quit>             - wait for zypper/rpm/etc. to finish

=item L</pc_wait_quit_local>       - like C<pc_wait_quit>, but console-direct

=item L</pc_installed_packages>    - filter list to installed packages

=item L</pc_available_packages>    - filter list to available-but-not-installed

=item L</pc_install_packages_local> - local-SUT install helper

=back

See the per-function sections below for full signatures and options.

=cut

use strict;
use warnings;
use Exporter qw(import);

use testapi;
use utils ();
use transactional ();
use version_utils qw(is_transactional);

# Zypper and timeout exit codes (see man zypper, EXIT CODES section)
use constant {
    EXIT_OK => 0,
    EXIT_SOLVER => 4,    # generic solver problem
    EXIT_NO_REPOS => 6,    # ZYPPER_EXIT_NO_REPOS
    EXIT_LOCKED => 7,    # ZYPPER_EXIT_ZYPP_LOCKED
    EXIT_ERR_COMMIT => 8,    # ZYPPER_EXIT_ERR_COMMIT (commit error; can be caused by a lock held at transaction time)
    EXIT_REBOOT_NEEDED => 102,
    EXIT_REBOOT_SCHED => 103,
    EXIT_CAP_NOT_FOUND => 104,    # ZYPPER_EXIT_INF_CAP_NOT_FOUND
    EXIT_REPOS_SKIPPED => 106,    # ZYPPER_EXIT_INF_REPOS_SKIPPED
    EXIT_RPM_SCRIPT_FAIL => 107,    # ZYPPER_EXIT_INF_RPM_SCRIPT_FAILED
    EXIT_TIMEOUT => 124,    # exit code from the timeout utility, not zypper
    EXIT_TIMEOUT_KILLED => 137,    # as above, but SIGKILLed

    # Tunable defaults
    DEFAULT_TIMEOUT_ZYPPER => 700,
    DEFAULT_TIMEOUT_TRANSACTIONAL => 900,
    DEFAULT_RETRY => 1,
    DEFAULT_DELAY => 5,
    ZYPPER_LOG => '/var/log/zypper.log',
    TRANSACTIONAL_LOG => '/var/log/transactional-update.log',

    # Seconds libzypp waits for the system lock before giving up (poo#206763).
    ZYPP_LOCK_TIMEOUT => 300,

    # Bounded budget for actively waiting out an EXIT_LOCKED holder in
    # _retry_loop(), instead of blindly sleep()ing DEFAULT_DELAY and
    # retrying straight back into the same lock (~120s ceiling).
    LOCK_WAIT_TIMEOUT => 10,
    LOCK_WAIT_DELAY => 10,
    LOCK_WAIT_RETRY => 6,
};

# Process names pc_wait_quit()/pc_wait_quit_local() poll for (poo#204534).
# pgrep (without -f) truncates comm to 15 chars, so the 20-char
# "transactional-update" never matches as-is; substr() mirrors that
# truncation. -f would dodge it but self-matches the check's own argv.
use constant BUSY_PROCESS_PATTERN => join('|',
    qw(zypper packagekit purge-kernels rpm snapper),
    substr('transactional-update', 0, 15),
);

our @EXPORT_OK = qw(
  pc_zypper_call
  pc_transactional_call
  pc_pkg_call
  pc_refresh
  pc_add_repo
  pc_wait_quit
  pc_wait_quit_local
  pc_installed_packages
  pc_available_packages
  pc_install_packages_local
  EXIT_OK
  EXIT_SOLVER
  EXIT_NO_REPOS
  EXIT_LOCKED
  EXIT_ERR_COMMIT
  EXIT_REBOOT_NEEDED
  EXIT_REBOOT_SCHED
  EXIT_CAP_NOT_FOUND
  EXIT_REPOS_SKIPPED
  EXIT_RPM_SCRIPT_FAIL
  EXIT_TIMEOUT
  EXIT_TIMEOUT_KILLED
);

our %EXPORT_TAGS = (
    all => [@EXPORT_OK],
    codes => [grep { /^EXIT_/ } @EXPORT_OK],
);


# Strict allow-list of zypper verbs that transactional-update can wrap.
# See https://kubic.opensuse.org/documentation/man-pages/transactional-update.8.html
#
# Top-level transactional-update commands (no `pkg` prefix). Note `up`/`update`
# at the toplevel updates the whole system; `pkg update <pkgs>` updates a
# selection.
my %TOPLEVEL_VERB = (
    up => 'up',
    update => 'up',
    dup => 'dup',
    'dist-upgrade' => 'dup',
    patch => 'patch',
);

# Verbs that require the `pkg <verb>` wrapper.
my %PKG_VERB = (
    in => 'install',
    install => 'install',
    rm => 'remove',
    remove => 'remove',
);

# The *only* options transactional-update accepts in its global slot, i.e.
# before the general/package command (see OPTIONS in transactional-update.8).
# Any other dash-prefixed token is a zypper *command* option and must travel
# with the verb, never be hoisted here -- otherwise e.g. `zypper in -y curl`
# would become `transactional-update -y pkg install curl`, and `-y` is not a
# valid transactional-update global option.
my %TU_GLOBAL_OPT = map { $_ => 1 } qw(
  -i --interactive
  -n --non-interactive
  -c --continue
  -d --drop-if-no-change
  --quiet
  --no-selfupdate
  --no-allow-vendor-change
);

# Failure-classification table. Maps zypper exit codes to a label and a
# regex used to scrape the relevant lines from the last zypper session in
# /var/log/zypper.log.
my %FAILURE_CLASSIFIERS = (
    EXIT_CAP_NOT_FOUND() => {
        label => 'ZYPPER_EXIT_INF_CAP_NOT_FOUND',
        regex => '(SolverRequester.cc|THROW|CAUGHT)',
    },
    EXIT_RPM_SCRIPT_FAIL() => {
        label => 'ZYPPER_EXIT_INF_RPM_SCRIPT_FAILED',
        regex => 'RpmPostTransCollector\.cc\(executeScripts\):.* scriptlet failed, exit status',
    },
    EXIT_REPOS_SKIPPED() => {
        label => 'ZYPPER_EXIT_INF_REPOS_SKIPPED (poo#204057)',
        regex => '(MediaCurl\.cc|Login failed|Not ready to read within timeout)',
    },
);

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

=head2 pc_zypper_call

    pc_zypper_call($instance, $cmd, %opts);
    pc_zypper_call($instance, cmd => $cmd, %opts);

Runs C<sudo zypper -n $cmd> on a remote instance. Never wraps the command in
C<transactional-update>; use this for repo/refresh/info operations even on
transactional systems.

Options (all optional):

=over 4

=item B<timeout>           => seconds, default 700

=item B<retry>             => number of attempts, default 1

=item B<delay>             => seconds between retries, default 5

=item B<exitcode>          => arrayref of accepted exit codes, default [0]

=item B<proceed_on_failure> => if true, record the failure but don't die

=item B<wait_quit>          => if true (default), wait for any running
                                zypper-related processes to finish before
                                running the command

=item B<apply_graceful_timeout> => if true (default), wrap the remote
                                command in C<timeout> so an SSH-level
                                stall yields a retryable exit code
                                (EXIT_TIMEOUT/EXIT_TIMEOUT_KILLED) instead
                                of dying past the retry loop

=back

=cut

sub pc_zypper_call {
    my ($instance, $cmd, %opts) = _normalize_call_args(@_);
    _validate_args($cmd, \%opts);
    return _run($instance, _sudo_env("zypper -n $cmd"), %opts, _kind => 'zypper');
}

=head2 pc_transactional_call

    pc_transactional_call($instance, $cmd, %opts);

Runs C<sudo transactional-update -n $cmd> on a remote instance and triggers
a soft reboot on success (unless C<no_reboot => 1> is passed). The default
accepted exit codes are 0, 102, 103.

Also accepts the same C<apply_graceful_timeout> option as
L</pc_zypper_call>, since both are implemented on top of C<_run>.

=cut

sub pc_transactional_call {
    my ($instance, $cmd, %opts) = _normalize_call_args(@_);
    _validate_args($cmd, \%opts);

    $opts{timeout} //= DEFAULT_TIMEOUT_TRANSACTIONAL;
    $opts{exitcode} //= [EXIT_OK, EXIT_REBOOT_NEEDED, EXIT_REBOOT_SCHED];
    my $no_reboot = delete $opts{no_reboot};

    my $ret = _run($instance, _sudo_env("transactional-update -n $cmd"), %opts, _kind => 'transactional');

    if (!$no_reboot && grep { $_ == $ret } @{$opts{exitcode}}) {
        $instance->softreboot();
    }
    return $ret;
}

=head2 pc_pkg_call

    pc_pkg_call($instance, $cmd, %opts);

Smart dispatch: on transactional systems, translates C<$cmd> into the
equivalent C<transactional-update> invocation when possible (for install /
remove / update / dup / patch). Anything that C<transactional-update> does
not support (refresh, repo management, queries, ...) falls through to plain
C<pc_zypper_call>. On non-transactional systems this is identical to
C<pc_zypper_call>.

=cut

sub pc_pkg_call {
    my ($instance, $cmd, %opts) = _normalize_call_args(@_);

    return pc_transactional_call($instance, _zypper_to_transactional($cmd), %opts)
      if (is_transactional() && _is_translatable_to_transactional($cmd));

    return pc_zypper_call($instance, $cmd, %opts);
}

=head2 pc_refresh

    pc_refresh($instance, %opts);

Refreshes repositories on the remote instance. Always uses plain zypper,
even on transactional systems, because C<transactional-update> does not
support repo refresh actions (poo#195920).

=cut

sub pc_refresh {
    my ($instance, %opts) = @_;
    $opts{retry} //= 6;
    $opts{delay} //= 60;
    $opts{timeout} //= 90;
    return pc_zypper_call($instance, '--gpg-auto-import-keys ref', %opts);
}

=head2 pc_add_repo

    pc_add_repo($instance, $name, $url, [timeout => 600]);

Adds a GPG-checked repository to the remote instance. Uses
C<ssh_assert_script_run> directly (i.e. dies on non-zero exit) rather than
the full C<pc_zypper_call> retry pipeline, since adding a single repository is
a one-shot operation.

=cut

sub pc_add_repo {
    my ($instance, $name, $url, %opts) = @_;
    my $timeout = $opts{timeout} // 600;
    $instance->ssh_assert_script_run(
        cmd => _sudo_env("zypper -n addrepo -fG $url $name"),
        timeout => $timeout,
    );
}

=head2 pc_wait_quit

    pc_wait_quit($instance, [timeout => 20], [delay => 10], [retry => 120]);

Waits until no zypper / packagekit / purge-kernels / rpm / transactional-update
/ snapper processes are running on the remote instance, via SSH. Defaults
give a ~20 minute ceiling.

=cut

# Poll until no BUSY_PROCESS_PATTERN process is running, or time out.
#
# Shared implementation behind pc_wait_quit (remote/SSH) and pc_wait_quit_local
# (console-direct). The only thing that varies between the two is how the raw
# process list is obtained, so callers pass that in as C<fetch> (a code-ref
# returning the C<ps -eo comm> output); C<label> is used to tag record_info.
sub _wait_for_busy_processes {
    my (%args) = @_;
    my $fetch = $args{fetch};
    my $label = $args{label};
    my $delay = $args{delay};
    my $retry = $args{retry};

    my $pattern = BUSY_PROCESS_PATTERN;
    my $regex = qr/^(?:$pattern)$/;

    record_info($label, 'Waiting for system processes to finish...');

    for (my $try = 0; $try < $retry; $try++) {
        my $output = $fetch->() // '';
        my $found = 0;

        for my $proc (split(/\r?\n/, $output)) {
            $proc =~ s/^\s+|\s+$//g;
            if ($proc =~ $regex) {
                record_info('busy process', "Active busy process found: $proc (waiting $delay seconds)");
                $found = 1;
                last;
            }
        }

        if (!$found) {
            record_info($label, 'No busy processes found. Proceeding.');
            return;
        }

        sleep($delay);
    }

    die "Timed out waiting for busy processes (" . BUSY_PROCESS_PATTERN . ") to finish!";
}

sub pc_wait_quit {
    my ($instance, %opts) = @_;
    my $timeout = $opts{timeout} // 20;
    my $delay = $opts{delay} // 10;
    my $retry = $opts{retry} // 120;

    _wait_for_busy_processes(
        label => 'wait_quit',
        delay => $delay,
        retry => $retry,
        # Fetch remote processes using sudo ps -eo comm
        fetch => sub { eval { $instance->ssh_script_output(cmd => 'sudo ps -eo comm', proceed_on_failure => 1, quiet => 1) } },
    );
}

=head2 pc_wait_quit_local

    pc_wait_quit_local([timeout => 20], [delay => 10], [retry => 120]);

Console-direct counterpart to L</pc_wait_quit>: waits until no
zypper/packagekit/purge-kernels/rpm/transactional-update/snapper processes
are running, using the currently selected console (plain C<script_retry>)
instead of an SSH-wrapped remote command.

Use this when already directly attached to the target's console (e.g. an
interactive SSH session opened by C<publiccloud::ssh_interactive>, or a
local transactional system), where going through C<< $instance->ssh_* >>
would open a redundant nested SSH connection.

=cut

sub pc_wait_quit_local {
    my (%opts) = @_;
    my $timeout = $opts{timeout} // 20;
    my $delay = $opts{delay} // 10;
    my $retry = $opts{retry} // 120;

    _wait_for_busy_processes(
        label => 'wait_quit_local',
        delay => $delay,
        retry => $retry,
        # Fetch local processes using sudo ps -eo comm
        fetch => sub { eval { testapi::script_output('sudo ps -eo comm', proceed_on_failure => 1, quiet => 1) } },
    );
}

=head2 pc_installed_packages

    pc_installed_packages($instance, \@pkgs);

Returns an arrayref of those packages from C<\@pkgs> that are installed on
the remote instance, preserving the order from the input list.

=cut

sub pc_installed_packages {
    my ($instance, $pkgs_ref) = @_;
    die "Expected arrayref" unless ref($pkgs_ref) eq 'ARRAY';
    return [] unless @$pkgs_ref;

    my $pkg_list = join(' ', @$pkgs_ref);
    my $output = $instance->ssh_script_output(
        cmd => qq{rpm -q --qf '%{NAME}|' $pkg_list 2>/dev/null},
        proceed_on_failure => 1,
    );
    my @seen = grep { length && $_ !~ /is not installed/i } split(/\|/, $output);
    return \@seen;
}

=head2 pc_available_packages

    pc_available_packages($instance, \@pkgs);

Returns an arrayref of packages from C<\@pkgs> that are not yet installed
but are available for installation. Uses C<zypper -x info> to query
availability.

=cut

sub pc_available_packages {
    my ($instance, $pkgs_ref) = @_;
    die "Expected arrayref" unless ref($pkgs_ref) eq 'ARRAY';

    my %installed = map { $_ => 1 } @{pc_installed_packages($instance, $pkgs_ref)};
    my @missing = grep { !$installed{$_} } @$pkgs_ref;
    return [] unless @missing;

    my $output = $instance->ssh_script_output(
        cmd => 'zypper -x info ' . join(' ', @missing) . ' 2>/dev/null',
        proceed_on_failure => 1,
    );
    my @available = ($output =~ /^Name\s*:\s*(\S+)/mg);
    return \@available;
}

=head2 pc_install_packages_local

    pc_install_packages_local(\@pkgs, [timeout => $seconds]);

Installs packages on the local SUT. On transactional systems uses
C<trup_call("pkg install ...")> followed by C<reboot_on_changes>; otherwise
uses the standard C<utils::zypper_call("in ...")>.

=cut

sub pc_install_packages_local {
    my ($pkgs_ref, %opts) = @_;
    die "Expected arrayref" unless ref($pkgs_ref) eq 'ARRAY';
    return unless @$pkgs_ref;

    my $list = join(' ', @$pkgs_ref);
    if (is_transactional()) {
        transactional::trup_call("pkg install $list");
        transactional::reboot_on_changes();
        return;
    }
    utils::zypper_call("in $list", timeout => $opts{timeout} // $bmwqemu::default_timeout);    # avoid "package not found" errors due to stale cache
    return;
}

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# Prefix a sudo command with the ZYPP_LOCK_TIMEOUT env wait (poo#206763).
sub _sudo_env {
    my ($cmd) = @_;
    return 'sudo env ZYPP_LOCK_TIMEOUT=' . ZYPP_LOCK_TIMEOUT . " $cmd";
}

# Accept any of:
#   func($instance, "cmd", retry => 3)             positional cmd
#   func($instance, cmd => "cmd", retry => 3)      named cmd
#   $instance->func("cmd", retry => 3)             method-style positional
#   $instance->func(cmd => "cmd")                  method-style named
sub _normalize_call_args {
    my $instance = shift;
    my $cmd;
    if (@_ && @_ % 2 == 1) {
        # odd number of remaining args -> first must be the positional cmd
        $cmd = shift;
    } elsif (@_ && (@_ % 2 == 0)) {
        # even -> could be (cmd => "...", ...) or (key => val, key => val)
        # without a leading positional.
        my %tmp = @_;
        if (exists $tmp{cmd}) {
            $cmd = delete $tmp{cmd};
            @_ = %tmp;
        } else {
            # No cmd provided; let _validate_args complain.
            $cmd = undef;
        }
    }
    return ($instance, $cmd, @_);
}

sub _validate_args {
    my ($cmd, $opts) = @_;
    die "Empty 'cmd' argument in zypper call" unless defined $cmd && length $cmd;
    die "Invalid value 'timeout' = 0" if exists $opts->{timeout} && defined $opts->{timeout} && !$opts->{timeout};
    die "Exit code is from PIPESTATUS[0], not grep" if $cmd =~ /^((?!`).)*\| ?grep/;
}

# Orchestrator. Owns argument cleanup, transient-failure handling,
# log uploads and reporting.
sub _run {
    my ($instance, $full_cmd, %opts) = @_;

    # Copy and consume our own options; everything else is passed through
    # to ssh_script_run.
    my %args = %opts;
    my $kind = delete $args{_kind};
    my $exit_codes = delete $args{exitcode} // [EXIT_OK];
    my $retry = delete $args{retry} // DEFAULT_RETRY;
    my $delay = delete $args{delay} // DEFAULT_DELAY;
    my $proceed = delete $args{proceed_on_failure} // 0;
    my $wait_quit = delete $args{wait_quit} // 1;
    $args{timeout} //= ($kind eq 'transactional')
      ? DEFAULT_TIMEOUT_TRANSACTIONAL
      : DEFAULT_TIMEOUT_ZYPPER;
    $args{rc_only} = 1;
    $args{apply_graceful_timeout} //= 1;

    pc_wait_quit($instance) if $wait_quit;

    my $ret = _retry_loop($instance, $full_cmd, $retry, $delay, \%args, $kind);

    unless (grep { $_ == $ret } @$exit_codes) {
        _report_failure($instance, $full_cmd, $ret, $proceed, $kind);
    }
    record_info('zypper remote call', "Command: $full_cmd\nResult: $ret");
    return $ret;
}

sub _retry_loop {
    my ($instance, $cmd, $retry, $delay, $ssh_args, $kind) = @_;
    my $ret;
    for my $attempt (1 .. $retry) {
        $ret = $instance->ssh_script_run(cmd => $cmd, %$ssh_args);
        return $ret if $ret == EXIT_OK;

        if (defined $ret && $ret == EXIT_LOCKED) {
            # A previous attempt may have been orphaned (e.g. left running
            # server-side by a client-side SSH timeout) and still hold the
            # zypp lock. Actively wait it out instead of blindly retrying
            # straight back into the same lock; best-effort, so swallow a
            # timeout here and fall through to the normal retry/backoff.
            eval { pc_wait_quit($instance, timeout => LOCK_WAIT_TIMEOUT, delay => LOCK_WAIT_DELAY, retry => LOCK_WAIT_RETRY) };
        }
        else {
            sleep($delay) if defined $ret;
        }

        my $action = _handle_transient_failure($instance, $ret, $attempt, $retry, $kind);
        return $ret if $action eq 'stop';
        next if $action eq 'retry';
        last;    # 'fail'
    }
    return $ret;
}

# Returns 'retry' (try again), 'stop' (give up but don't drop into the
# generic failure path), or 'fail' (let _run handle it).
sub _handle_transient_failure {
    my ($instance, $ret, $attempt, $max, $kind) = @_;
    $kind //= 'zypper';

    # transactional-update has no dedicated lock exit code; it exits non-zero
    # and logs one of two messages, depending on which of its two independent
    # locks (CLI wrapper or tukit backend) was contended (poo#204534).
    if ($kind eq 'transactional') {
        if (_log_grep($instance, "Couldn't get lock|Another instance of tukit is already running", TRANSACTIONAL_LOG) == 0) {
            record_info("Retry $attempt/$max as a transactional-update background task is still running");
            return 'retry';
        }
        return 'fail';
    }

    if ($ret == EXIT_SOLVER) {
        # bsc#1070851 -- transient 502 from server; zypper should retry
        # internally. If we still see this, the bug-fix is missing.
        if (_log_grep($instance, 'Error code.*502') == 0) {
            die 'According to bsc#1070851 zypper should automatically retry internally. Bugfix missing for current product?';
        }
        if (_log_grep($instance, 'Solverrun finished with an ERROR') == 0) {
            my $awk = q{awk '/Solverrun finished with an ERROR/,/statistics/{ print group"|", $0; if ($0 ~ /statistics/ ){ print "EOL"; group++ } }' } . ZYPPER_LOG;
            my $conflicts = $instance->ssh_script_output("sudo $awk");
            record_info('Conflicts', $conflicts, result => 'fail');
            diag 'Package conflicts found, not retrying anymore' if $conflicts;
            return 'stop';
        }
        # bsc#1254982 -- SMT eventual-consistency lag right after registration.
        if (_is_smt_auth_lag($instance)) {
            record_info("Retry $attempt/$max: bsc#1254982 SMT auth propagation lag");
            return 'retry';
        }
        return 'retry';
    }
    if ($ret == EXIT_LOCKED) {
        record_info("Retry $attempt/$max as system management is locked");
        return 'retry';
    }
    # Retry on timeouts (typically indicates network issues).
    if ($ret == EXIT_TIMEOUT || $ret == EXIT_TIMEOUT_KILLED) {
        record_info("Retry $attempt/$max as the zypper command stalled (timeout)");
        return 'retry';
    }
    # poo#204057/bsc#1254982: zypper update reports the same auth lag as skipped repos.
    if ($ret == EXIT_REPOS_SKIPPED) {
        if (_is_smt_auth_lag($instance)) {
            record_info("Retry $attempt/$max: bsc#1254982 SMT auth propagation lag (repos skipped)");
            return 'retry';
        }
        return 'fail';
    }
    # EXIT_ERR_COMMIT (8) can be caused by the zypp lock being held at
    # transaction time (the lock is taken later than the PID check done by
    # pc_wait_quit, so pgrep passes while the lock file is still present).
    # Only retry when the log confirms the root cause is a lock; otherwise
    # treat it as a genuine commit failure.
    if ($ret == EXIT_ERR_COMMIT) {
        if (_log_grep($instance, 'System management is locked') == 0) {
            record_info("Retry $attempt/$max as commit failed due to zypp lock");
            return 'retry';
        }
        return 'fail';
    }
    return 'fail';
}

sub _report_failure {
    my ($instance, $cmd, $ret, $proceed, $kind) = @_;
    $kind //= 'zypper';
    my $log = $kind eq 'transactional' ? TRANSACTIONAL_LOG : ZYPPER_LOG;

    $instance->ssh_script_run("sudo chmod o+r $log");
    $instance->upload_log($log);

    my $info = _classify_failure($instance, $ret, $kind);
    my $msg = "$cmd failed with code: $ret";
    if (defined $info->{label}) {
        $msg .= " ($info->{label})";
    }
    $msg .= "\n\nRelated " . ($kind eq 'transactional' ? 'transactional-update' : 'zypper') . " logs:\n" . ($info->{excerpt} // '');

    die $msg unless $proceed;
    record_info('zypper error', $msg, result => 'fail');
}

sub _classify_failure {
    my ($instance, $ret, $kind) = @_;
    $kind //= 'zypper';
    if ($kind eq 'transactional') {
        # No session markers in transactional-update.log like zypper's
        # "Hi, me zypper"; just grab the tail around the failure.
        return {label => undef, excerpt => _log_tail($instance, TRANSACTIONAL_LOG)};
    }
    my $cls = $FAILURE_CLASSIFIERS{$ret} // {label => undef, regex => 'Exception\.cc'};
    my $excerpt = _last_zypper_session($instance, $cls->{regex});
    return {label => $cls->{label}, excerpt => $excerpt};
}

# Last $lines of $log, best-effort (never dies the test on its own).
sub _log_tail {
    my ($instance, $log, $lines) = @_;
    $lines //= 100;
    return $instance->ssh_script_output("sudo tail -n $lines $log", proceed_on_failure => 1);
}

# Extract the lines from the last "Hi, me zypper" session that match
# $regex. Replaces three near-identical inline pipelines.
sub _last_zypper_session {
    my ($instance, $regex) = @_;
    my $tmp = '/tmp/zlog_' . int(rand(1 << 31)) . '.txt';
    my $log = ZYPPER_LOG;
    $instance->ssh_script_run(
        sprintf(
            q{sudo tac %s | grep -F -m1 -B100000 "Hi, me zypper" | tac | grep -E %s > %s},
            $log, _shell_quote($regex), $tmp
        )
    );
    return $instance->ssh_script_output("cat $tmp");
}

# Last zypper session hit the SMT auth propagation lag (bsc#1254982).
sub _is_smt_auth_lag {
    my ($instance) = @_;
    return _last_zypper_session($instance, 'Login failed|media\.1/media.*not found|Credentials are invalid') =~ /\S/;
}

sub _log_grep {
    my ($instance, $pattern, $log) = @_;
    $log //= ZYPPER_LOG;
    # -E (extended regex) so callers can use plain '|' alternation without
    # needing the GNU BRE '\|' escape.
    return $instance->ssh_script_run(
        sprintf('sudo grep -E %s %s', _shell_quote($pattern), $log)
    );
}

sub _shell_quote {
    my ($s) = @_;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

# Returns true if $cmd's verb is something transactional-update can wrap.
# Only the verb decides translatability; option placement does not. Any zypper
# command option (whether before or after the verb) is carried with the verb by
# _zypper_to_transactional, so leading options never affect this check.
sub _is_translatable_to_transactional {
    my ($cmd) = @_;
    my $verb = _verb_of($cmd);
    return 0 unless defined $verb;
    return exists $TOPLEVEL_VERB{$verb} || exists $PKG_VERB{$verb};
}

# Translate a zypper-style $cmd into the equivalent transactional-update
# invocation. Dies if the verb is not supported.
#
# Token routing (per transactional-update.8):
#   - Only options in %TU_GLOBAL_OPT that appear *before* the verb are hoisted
#     into transactional-update's global slot (@globals).
#   - The verb and *everything from the verb onward* (its own flags and the
#     package arguments) stay together, verbatim and in order (@args). The man
#     page states `pkg <command> <arguments>` forwards any zypper option for
#     that command, so command flags must not be reordered or hoisted.
#   - A dash-prefixed token that precedes the verb but is *not* a recognised
#     global option is a zypper command flag in an unusual position; it is kept
#     with the verb's arguments (never silently dropped, never hoisted).
sub _zypper_to_transactional {
    my ($cmd) = @_;

    my @parts = grep { length } split(/\s+/, $cmd);
    my @globals;
    # Consume leading tokens until the verb. Recognised globals go to @globals;
    # any other leading flag is held back to be re-attached after the verb.
    my @pre_verb_flags;
    while (@parts && $parts[0] =~ /^-/) {
        my $tok = shift @parts;
        if ($TU_GLOBAL_OPT{$tok}) {
            push @globals, $tok;
        }
        else {
            push @pre_verb_flags, $tok;
        }
    }
    my $verb = shift @parts;
    # verb's arguments = any misplaced pre-verb command flags, then the rest.
    my @args = (@pre_verb_flags, @parts);

    die 'Cannot translate empty zypper command to transactional-update' unless defined $verb;

    if (exists $TOPLEVEL_VERB{$verb}) {
        # bare "up" / "dup" / "patch" -> top-level command
        return join(' ', @globals, $TOPLEVEL_VERB{$verb}) unless @args;

        # "up <pkgs>" -> "pkg update <pkgs>".  dup/patch don't accept package
        # arguments at the top level, so route them through `pkg` only when
        # supported (only `update` is, per the man page).
        if ($verb eq 'up' || $verb eq 'update') {
            return join(' ', @globals, 'pkg', 'update', @args);
        }
        die "transactional-update does not support '$verb' with package arguments";
    }
    if (exists $PKG_VERB{$verb}) {
        return join(' ', @globals, 'pkg', $PKG_VERB{$verb}, @args);
    }

    die "Cannot translate zypper command '$cmd' to transactional-update: "
      . "verb '$verb' is not supported by transactional-update. "
      . 'Use pc_zypper_call() explicitly if this command is intended to bypass '
      . 'transactional-update.';
}

sub _verb_of {
    my ($cmd) = @_;
    my @parts = split(/\s+/, $cmd);
    shift @parts while @parts && $parts[0] =~ /^-/;
    return $parts[0];
}

1;
