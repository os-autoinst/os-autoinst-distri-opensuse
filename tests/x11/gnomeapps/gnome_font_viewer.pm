# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: gnome-font-viewer
# Summary: GNOME Font viewer - Minimal Test
# Maintainer: Dominique Leuenberger <dimstar@suse.de>>

use Mojo::Base 'x11test';
use testapi;
use utils;

sub run {
    assert_gui_app('gnome-font-viewer');
}

1;
