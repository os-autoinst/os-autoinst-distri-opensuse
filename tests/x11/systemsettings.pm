# SUSE's openQA tests
#
# Copyright Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: systemsettings
# Summary: Show started systemsettings
# Maintainer: Oliver Kurz <okurz@suse.de>

use Mojo::Base 'x11test';
use testapi;

sub run {
    x11_start_program('systemsettings');
    send_key "alt-f4";
}

1;
