# SUSE's openQA tests
#
# Copyright 2025 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Validate bootloader timeout value.
# Maintainer: QE Installation and Migration (QE Iam) <none@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use scheduler 'get_test_suite_data';
use version_utils 'is_sle';
use utils 'is_systemd_boot';
use Test::Assert 'assert_equals';

sub run {
    select_console 'root-console';

    my $grub_timeout = get_test_suite_data()->{bootloader_timeout};
    if (is_systemd_boot) {
        my $actual_timeout = script_output("sdbootutil get-timeout");
        assert_equals(
            $grub_timeout,
            $actual_timeout,
            "Unexpected timeout value. Expected: $grub_timeout, actual: $actual_timeout"
        );
    } else {
        assert_script_run("cat /etc/default/grub");
        assert_script_run("grep -- GRUB_TIMEOUT=$grub_timeout /etc/default/grub");
    }
}

1;
