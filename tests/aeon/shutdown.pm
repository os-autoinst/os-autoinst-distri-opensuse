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
    send_key_until_needlematch('gnome-shell-overview', 'super');

    # Initiate shutdown
    type_string 'shutdown';
    assert_screen 'gnome-shell-search-poweroff';
    send_key 'ret';
    assert_and_click 'gnome-shell-confirm-poweroff';
    assert_shutdown;
}

1;

