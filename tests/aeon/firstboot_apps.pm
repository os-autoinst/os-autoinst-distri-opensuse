# SUSE's openQA tests
#
# Copyright SUSE LLC and contributors
# SPDX-License-Identifier: FSFAP

# Summary: Test Aeon default app selection and installation during first boot

# Maintainer: Jan-Willem Harmannij <jwharmannij at gmail com>

use Mojo::Base 'basetest';
use testapi;
use utils;

sub run {
    # Wait until the overview with the Aeon Welcome message appears
    assert_screen 'aeon-firstboot-applications-1', 600;
    send_key 'esc';

    # Click Customize
    assert_and_click 'aeon-firstboot-applications-2';

    # Click OK to start installing the default applications
    assert_and_click 'aeon-firstboot-applications-3';

    # Installing the default applications takes a while.
    # Press 'ctrl' every 60 seconds for 30 minutes to avoid the screen lock.
    send_key_until_needlematch 'aeon-firstboot-done', 'ctrl', 30, 60;
}

1;
