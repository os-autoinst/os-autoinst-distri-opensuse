# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Import user(s) from previous installation
#
# Maintainer: QE Installation and Migration (QE Iam) <none@suse.de>

use Mojo::Base 'y2_installbase';

sub run {
    $testapi::distri->get_local_user()->import_existing_users();
}

1;
