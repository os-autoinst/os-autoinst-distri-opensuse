# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package:  'rsyslog-module-ossl',rsyslog-module-dtls
# Summary: This would allow TLS support using OpenSSL (stable backend),
#          avoiding the unstable GnuTLS path and rsyslog-module-dtls adds
#          DTLS support for secure log transport over UDP
#
# When you install rsyslog-module-ossl, it gives rsyslog the ability to use the lmnsd_ossl driver.
# This allows you to:
# Encrypt log traffic: Securely stream logs from a client machine to a centralized log server using TLS.
# Authenticate endpoints: Use X.509 certificates to ensure that your log server only accepts logs from
# trusted clients, and clients only send logs to a verified server.
#
# Client configuration
# Purpose: Enables OpenSSL encryption (TLS) for outbound logs
#
#
# 1. Establishes a secure TLS handshake with the central log server.
# 2. Encrypts the local system logs before they leave the machine.
# 3. Prevents "eavesdropping" (packet sniffing) and tampering while logs
#    are in transit across the network.
#
# Maintainer: qe-core <qe-core@suse.com>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';
use lockapi;
use mmapi;
use utils;
use version_utils;
use package_utils 'install_package';

sub dtls_supported {
    return !script_run('ls /usr/lib*/rsyslog/imdtls.so /usr/lib*/rsyslog/omdtls.so');
}

sub run {
    select_serial_terminal;

    install_package('rsyslog-module-ossl openssl', trup_reboot => 1);
    eval { install_package("rsyslog-module-dtls", trup_reboot => 1) };
    if ($@) {
        record_info('DTLS', 'rsyslog-module-dtls not available on this product - continuing without DTLS');
    }
    my $dtls = dtls_supported();
    record_info('DTLS', $dtls ? 'imdtls/omdtls available' : 'imdtls/omdtls not shipped - DTLS phase skipped');

    mutex_wait 'server_is_ready';
    assert_script_run 'mkdir -p /etc/rsyslog-certs';
    assert_script_run 'curl -o /etc/rsyslog.d/10-tls-client.conf ' . data_url('rsyslog/10-tls-client.conf');
    if ($dtls) {
        assert_script_run 'curl -o /etc/rsyslog.d/20-dtls-client.conf ' . data_url('rsyslog/20-dtls-client.conf');
    }
    # TLS and DTLS both use mutual authentication, so the client always needs its certificate
    # intruder-*.pem: trusted CA but non-permitted name, used for the wrong-CN negative case
    for my $file (qw(ca.pem client-cert.pem client-key.pem intruder-cert.pem intruder-key.pem)) {
        exec_and_insert_password "scp -o StrictHostKeyChecking=no root\@server:/etc/rsyslog-certs/$file /etc/rsyslog-certs";
    }

    assert_script_run 'rsyslogd -N1';
    my $journald_cfg = '/etc/systemd/journald.conf /etc/systemd/journald.conf.d/ /usr/lib/systemd/journald.conf.d/';
    assert_script_run "grep -rq '^ForwardToSyslog=yes' $journald_cfg || "
      . "echo -e '[Journal]\\nForwardToSyslog=yes' > /etc/systemd/journald.conf.d/99-forward-to-syslog.conf";
    systemctl 'restart systemd-journald';
    assert_script_run '! journalctl -u rsyslog --since "-1min" --no-pager | grep -E "could not start|error creating disk queue"';
    systemctl 'restart rsyslog';
    assert_script_run '! journalctl -u rsyslog --no-pager --since "-1min" | grep "MITM is possible"';
    # TLS-OK case: rsyslog forwards these messages through the omfwd TLS action
    assert_script_run('for i in 1 2 3; do logger -t tls_test "TLS_TEST_OK"; sleep 2; done');

    # Negative case (wrong CA): a client certificate from an unknown CA must be rejected.
    assert_script_run 'openssl req -new -x509 -nodes -days 1 -subj "/CN=UntrustedCA" -keyout /tmp/untrusted-ca-key.pem -out /tmp/untrusted-ca.pem';
    assert_script_run 'openssl req -new -nodes -subj "/CN=client" -keyout /tmp/untrusted-key.pem -out /tmp/untrusted.csr';
    assert_script_run 'openssl x509 -req -in /tmp/untrusted.csr -CA /tmp/untrusted-ca.pem -CAkey /tmp/untrusted-ca-key.pem -CAcreateserial -days 1 -out /tmp/untrusted-cert.pem';
    # The server decides; with TLS 1.3 s_client may exit 0 even when rejected
    script_run 'echo "UNTRUSTED_TLS_MSG" | timeout 20 openssl s_client -connect server:6514 -servername server '
      . '-CAfile /etc/rsyslog-certs/ca.pem -cert /tmp/untrusted-cert.pem -key /tmp/untrusted-key.pem -quiet', timeout => 40;
    # Fail case (wrong CN): certificate from the trusted CA, but the name is not in PermittedPeer
    script_run 'echo "WRONG_CN_TLS_MSG" | timeout 20 openssl s_client -connect server:6514 -servername server '
      . '-CAfile /etc/rsyslog-certs/ca.pem -cert /etc/rsyslog-certs/intruder-cert.pem -key /etc/rsyslog-certs/intruder-key.pem -quiet', timeout => 40;

    if ($dtls) {
        assert_script_run('for i in 1 2 3; do logger -t dtls_test "DTLS_TEST_OK"; sleep 2; done');
    }
    barrier_wait 'rsyslog_setup';
    barrier_wait 'rsyslog_finished';
}
sub post_fail_hook {
    my ($self) = @_;
    select_serial_terminal;
    record_info('rsyslog journal', script_output('journalctl -u rsyslog --no-pager -n 100', proceed_on_failure => 1));
    $self->SUPER::post_fail_hook;
}

1;
