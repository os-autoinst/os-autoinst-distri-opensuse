# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: baobab
# Summary: GNOME Disk Usage Analyzer - Minimal Test
# Maintainer: Dominique Leuenberger <dimstar@suse.de>>

use Mojo::Base 'x11test';
use testapi;
use utils;

sub run {
    assert_gui_app('baobab');
}

1;
