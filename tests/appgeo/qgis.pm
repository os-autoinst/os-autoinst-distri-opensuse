# SUSE's openQA tests
#
# Copyright 2016-2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Install qgis and perform a smoke test
# Maintainer: Guillaume <guillaume@opensuse.org>

use Mojo::Base 'x11test';
use testapi;

sub run {
    my ($self) = @_;

    ensure_installed('qgis');

    my @tags = qw(qgis qgis-welcome authentication-required new-keyring);
    x11_start_program('qgis', target_match => \@tags);

    # QGIS accesses the GNOME keyring on startup. Depending on whether a
    # default keyring already exists, GNOME shows one of two dialogs:
    #  - "Authentication required": unlock the existing keyring (one password)
    #  - "Choose password for new keyring": create one (password + confirm)
    if (match_has_tag('new-keyring')) {
        type_password;
        send_key 'tab';
        type_password;
        send_key 'ret';
        assert_screen(\@tags);
    }
    elsif (match_has_tag('authentication-required')) {
        type_password;
        send_key 'ret';
        assert_screen(\@tags);
    }

    if (check_screen('qgis-welcome')) {
        # Close tip of day
        wait_screen_change { send_key 'esc'; };
    }

    # Check we have the qgis main window
    assert_screen('qgis');

    # Close QGIS
    send_key 'ctrl-q';

}

1;
