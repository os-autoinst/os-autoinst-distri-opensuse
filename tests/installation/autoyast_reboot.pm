# SUSE's openQA tests
#
# Copyright Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Reboot after autoyast installation
# Maintainer: Ludwig Nussel <ludwig.nussel@suse.de>

use Mojo::Base 'y2_installbase';
use testapi;

sub run {
    assert_screen("grub2", get_var('AUTOUPGRADE') ? 5900 : 900);
}

1;
