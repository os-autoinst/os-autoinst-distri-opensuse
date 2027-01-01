# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Login as user test https://progress.opensuse.org/issues/13306
# Maintainer: Jozef Pupava <jpupava@suse.com>

use Mojo::Base 'x11test';
use testapi;
use x11utils 'handle_relogin';

sub run {
    handle_relogin;
}

1;
