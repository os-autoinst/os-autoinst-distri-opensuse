# SUSE's openQA tests
#
# Copyright 2009-2013 Bernhard M. Wiedemann
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Reconnect management-consoles after reboot
# Maintainer: Matthias Grießmeier <mgriessmeier@suse.de>

use Mojo::Base 'installbasetest';
use utils 'reconnect_mgmt_console';

sub run {
    reconnect_mgmt_console;
}

1;
