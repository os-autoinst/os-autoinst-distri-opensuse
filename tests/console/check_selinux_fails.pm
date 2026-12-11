# SUSE's openQA tests
#
# Copyright 2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: This test looks for selinux fails in audit log
# Maintainer: Ludwig Nussel <lnussel@suse.com>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_text_console';

sub run {
    select_text_console;

    script_run "ausearch -ts boot -m avc | tee /root/selinux_audit_logs.txt";

    upload_logs "/root/selinux_audit_logs.txt";

    assert_script_run "! grep -P 'type=AVC.*denied.*(?=permissive=0)' /root/selinux_audit_logs.txt", fail_message => "Unexpected SELinux denials found";
}

sub test_flags {
    return {fatal => 1};
}

1;
