# SUSE's openQA tests
#
# Copyright 2009-2013 Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: khelpcenter
# Summary: Ensure KDE help center starts up properly
# Maintainer: Oliver Kurz <okurz@suse.de>

use Mojo::Base 'x11test';
use testapi;

sub run {
    x11_start_program('khelpcenter');
    send_key 'alt-f4';
}

1;
