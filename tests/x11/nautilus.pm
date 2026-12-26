# SUSE's openQA tests
#
# Copyright Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: nautilus
# Summary: Test initial startup of nautilus
# - Start nautilus
# - Check if nautilus was launched
# - Close nautilus
# Maintainer: QE Core <qe-core@suse.de>

use Mojo::Base 'x11test';
use testapi;

sub run {
    x11_start_program('nautilus');
    send_key "alt-f4";
}

1;
