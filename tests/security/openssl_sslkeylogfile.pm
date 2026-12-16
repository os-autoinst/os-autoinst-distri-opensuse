# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: openssl
# Summary: Check the native SSLKEYLOGFILE support of libssl
# - openssl-3 in SLE 15-SP7 is built with enable-sslkeylog, so libssl itself
#   writes the TLS secrets to the file named in the SSLKEYLOGFILE variable
# - Only the environment variable is used. The "-keylogfile" option of
#   s_client/s_server, curl and python write the log with their own code, so
#   they would pass even without the backport
# - s_server and s_client both get the variable for the same handshake, with
#   TLS 1.3 and TLS 1.2. Each log must have the expected secrets and both logs
#   must be identical, so the secrets belong to that session
# - Variable not set: nothing is written in the current directory or in $HOME
#   (libssl has no default path, so this only covers a fallback file)
# - Unwritable path: the handshake still works
# - File mode with umask 000: expected 0600, as set by OpenSSL 3.5.1. SLE 15-SP7
#   has 3.5.0, which uses the umask, so this is reported as a soft failure
# Maintainer: QE Security <none@suse.de>
# Tags: poo#210231, jsc#PED-17079

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils 'script_retry';
use package_utils 'install_package';
use version_utils 'is_sle';

my $workdir = '/tmp/sslkeylogfile';
# The clients run in "scratch" with HOME set to it, "keylog" holds the logs under test
my $scratch = "$workdir/scratch";
my $keylog = "$workdir/keylog";
my @server_ports;

# Secrets logged for a TLS 1.3 session. TLS 1.2 logs only CLIENT_RANDOM.
my @tls13_labels = qw(
  CLIENT_HANDSHAKE_TRAFFIC_SECRET
  SERVER_HANDSHAKE_TRAFFIC_SECRET
  CLIENT_TRAFFIC_SECRET_0
  SERVER_TRAFFIC_SECRET_0
  EXPORTER_SECRET
);
my @tls12_labels = qw(CLIENT_RANDOM);

# Start s_server in the background with SSLKEYLOGFILE set and wait until it accepts connections
sub start_server {
    my (%args) = @_;
    my $log = "$workdir/server_$args{port}.log";
    my $serve = "openssl s_server -accept $args{port} -key $workdir/key.pem -cert $workdir/cert.pem -www";
    background_script_run("SSLKEYLOGFILE=$args{keylog} $serve < /dev/null > $log 2>&1");
    push @server_ports, $args{port};
    script_retry("grep -q ACCEPT $log", retry => 10, delay => 1);
}

sub stop_servers {
    script_run("pkill -f 's_server -accept $_ '") for splice(@server_ports);
}

# Do one handshake with s_client and return its exit code. SSLKEYLOGFILE is set
# to "keylog" or, if it is not given, removed from the environment. The umask
# is only changed if "umask" is given.
sub run_client {
    my (%args) = @_;
    # "-u" has to come before the assignments, env stops parsing options at the first one
    my $env = $args{keylog} ? "SSLKEYLOGFILE=$args{keylog}" : '-u SSLKEYLOGFILE';
    my $umask = defined $args{umask} ? "umask $args{umask} && " : '';
    my $connect = "openssl s_client -connect localhost:$args{port} -$args{tls} -brief";
    return script_run("($umask cd $scratch && echo | env $env HOME=$scratch $connect > $workdir/client.log 2>&1)");
}

# A failed handshake would make a missing log file meaningless, so it is an error
sub assert_client {
    my (%args) = @_;
    my $rc = run_client(%args);
    die "s_client failed (exit code " . ($rc // 'undef') . ") for $args{tls}, see client.log" unless defined $rc && $rc == 0;
}

# Every line of the log is "<LABEL> <client random: 64 hex digits> <secret in hex>"
sub check_keylog {
    my ($file, @labels) = @_;
    foreach my $label (@labels) {
        script_retry("grep -Eq '^$label [0-9a-f]{64} [0-9a-f]+\$' $file", retry => 10, delay => 1);
    }
}

# OpenSSL 3.5.0 opens the log with the umask, 3.5.1 and later force 0600
# (openssl/openssl#27890). SLE 15-SP7 has 3.5.0, so this is a soft failure until
# the backport is done. Once there is a bug, use record_soft_failure('bsc#...').
sub check_keylog_mode {
    my ($file) = @_;
    my $mode = script_output("stat -c %a $file");
    return record_info('Key log mode', "$file has mode 600") if $mode eq '600';
    record_info('Key log mode', "$file has mode $mode with umask 000, expected 600, the TLS secrets can be read by other users", result => 'softfail');
}

sub cleanup {
    stop_servers;
    script_run("rm -rf $workdir");
}

sub run {
    select_serial_terminal;

    if (is_sle('<15-SP7')) {
        record_info('SKIP', 'SSLKEYLOGFILE support in libssl is only available on SLE 15-SP7 and later');
        return;
    }

    install_package('openssl', trup_continue => 1);
    record_info('openssl version', script_output('rpm -q openssl; openssl version -a'));

    assert_script_run("mkdir -p $scratch $keylog");
    my $req = 'openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes';
    assert_script_run("$req -keyout $workdir/key.pem -out $workdir/cert.pem -days 1 -subj '/CN=localhost'");

    my $port = 14433;
    foreach my $test (['tls1_3', @tls13_labels], ['tls1_2', @tls12_labels]) {
        my ($tls, @labels) = @$test;
        my $client_log = "$keylog/client_$tls.keylog";
        my $server_log = "$keylog/server_$tls.keylog";
        start_server(port => ++$port, keylog => $server_log);

        # Both sides have the variable for the same handshake
        record_info("Handshake $tls", "SSLKEYLOGFILE set for s_server and s_client, expecting: @labels");
        assert_client(port => $port, tls => $tls, keylog => $client_log);
        check_keylog($_, @labels) for ($client_log, $server_log);
        assert_script_run("test \"\$(sort $client_log)\" = \"\$(sort $server_log)\"");

        # The other checks do not depend on the TLS version
        if ($tls eq 'tls1_3') {
            # No variable, nothing is written in the current directory or in $HOME
            assert_client(port => $port, tls => $tls);
            assert_script_run("test -z \"\$(ls -A $scratch)\"");
            record_info('Variable not set', 'No log file was written');

            # The path cannot be written, but the handshake must work
            assert_client(port => $port, tls => $tls, keylog => '/nonexistent/dir/keylog');
            record_info('Unwritable SSLKEYLOGFILE', 'The handshake works');

            my $mode_log = "$keylog/umask.keylog";
            assert_client(port => $port, tls => $tls, keylog => $mode_log, umask => '000');
            check_keylog_mode($mode_log);
        }
        stop_servers;
    }

    cleanup;
}

sub post_fail_hook {
    my ($self) = @_;
    $self->SUPER::post_fail_hook;
    script_run('tar czf /tmp/sslkeylogfile.tar.gz -C /tmp sslkeylogfile');
    upload_logs('/tmp/sslkeylogfile.tar.gz', failok => 1);
    cleanup;
}

1;
