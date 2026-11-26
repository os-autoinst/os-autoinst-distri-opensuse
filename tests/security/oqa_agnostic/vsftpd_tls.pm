# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: vsftpd lftp curl openssl iproute2 util-linux shadow
# Summary: vsftpd with TLS enabled, tested with curl and lftp
# - Create a self-signed certificate, an ftp user and a served file
# - Download and upload with curl using automatic TLS selection, TLS 1.2,
#   TLS 1.3, a specific cipher and passive mode
# - Run lftp failure cases and a batch script, download and upload with lftp
# - Compare the transferred files by SHA-256
#
# The functional part runs from data/security/openqa_agnostic/python/testVsftpdTLS.
# It replaces tests/security/vsftpd/{vsftpd_setup,vsftpd,lftp}.pm.
#
# Maintainer: QE Security <none@suse.de>
# Tags: poo#108614, tc#1769978, poo#209403

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use version_utils 'is_sle';
use agnosticTestRunner;

sub run {
    select_serial_terminal;

    # Every binary the artifact calls: the runner installs only pytest
    install_package('vsftpd lftp curl openssl iproute2 util-linux shadow', trup_continue => 1);

    my $test = agnosticTestRunner->new({
            language => 'python',
            name => 'testVsftpdTLS',
            domain => 'security',
            run_timeout => 600,
        }
    );
    $test->setup();
    # Exported after setup because installing pytest may reboot transactional
    # systems. Like the replaced Perl module, disable require_ssl_reuse on
    # SLE 16 and later.
    assert_script_run('export VSFTPD_REQUIRE_SSL_REUSE_NO=1') if is_sle('>=16.0');
    $test->run_test()->parse_results()->cleanup();
}

sub post_fail_hook {
    my ($self) = @_;
    $self->SUPER::post_fail_hook;
    # The artifact restores its changes itself, this covers a killed pytest
    script_run('journalctl -u vsftpd --no-pager > /tmp/vsftpd.journal 2>&1');
    upload_logs('/tmp/testVsftpdTLS_output.log', failok => 1);
    upload_logs('/tmp/vsftpd.journal', failok => 1);
    script_run('systemctl stop vsftpd');
    script_run('id ftpuser && userdel ftpuser; rm -rf /srv/ftp/users/ftpuser ~/testVsftpdTLS');
}

sub test_flags {
    my ($self) = @_;
    return {%{$self->SUPER::test_flags()}, fatal => 0};
}

1;
