# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: virt-manager
# Summary: Virtualization virtman installation setup
# Maintainer: aginies <aginies@suse.com>

use Mojo::Base 'x11test';
use testapi;


sub run {
    select_console 'x11';
    ensure_installed('virt-manager');
}

1;

