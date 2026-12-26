# SUSE's openQA tests
#
# Copyright Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Check if kdump is disabled by default
# Maintainer: QE Core <qe-core@suse.de>

use Mojo::Base 'consoletest';
use testapi;

sub run {
    assert_script_run("grep ^0 /sys/kernel/kexec_crash_loaded", fail_message => 'kdump should be disabled');
}

1;
