# SUSE's openQA tests
#
# Copyright SUSE LLC and contributors
# SPDX-License-Identifier: FSFAP

# Summary: Test Aeon shutdown

# Maintainer: Jan-Willem Harmannij <jwharmannij at gmail com>

use Mojo::Base 'basetest';
use testapi;
use utils;

sub run {
    # Open GNOME Shell overview
    send_key 'super' unless (check_screen 'gnome-shell-overview');
    assert_screen 'gnome-shell-overview';

    # Initiate shutdown
    type_string 'shutdown';
    send_key 'ret';
    assert_and_click 'gnome-shell-confirm-poweroff';
    assert_shutdown;
}

1;

