# SUSE's openQA tests
#
# Copyright SUSE LLC and contributors
# SPDX-License-Identifier: FSFAP

# Summary: Test Aeon reboot and login

# Maintainer: Jan-Willem Harmannij <jwharmannij at gmail com>

use Mojo::Base 'basetest';
use testapi;
use utils;

sub run {
    my $encryption_mode = get_var('AEON_ENCRYPTION_MODE', 'low');

    # Open GNOME Shell overview
    unless (check_screen 'gnome-shell-overview') {
        send_key 'super';
        assert_screen 'gnome-shell-overview';
    }

    # Initiate reboot
    type_string 'reboot';
    assert_screen 'gnome-shell-confirm-reboot-1';
    send_key 'ret';
    assert_and_click('gnome-shell-confirm-reboot-2', timeout => 60);

    if ($encryption_mode eq 'medium') {
        # Input the encryption passphrase
        assert_screen 'aeon-boot-enter-passphrase', 600;
        type_string $testapi::password;
        send_key 'ret';

        unless (check_screen 'login-1') {
            # Input the encryption passphrase again
            assert_screen 'aeon-boot-enter-passphrase', 600;
            type_string $testapi::password;
            send_key 'ret';
        }
    }

    # Aeon will boot and show the login screen
    assert_screen 'login-1', 600;
    assert_and_click 'login-1';
    assert_screen 'login-2';
    type_string $testapi::password;
    send_key 'ret';

    # Wait until the GNOME Shell overview is visible again
    assert_screen 'gnome-shell-overview';
}

1;
