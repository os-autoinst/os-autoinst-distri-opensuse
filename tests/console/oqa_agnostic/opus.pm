# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the opus installed tests
# Package: opus-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in opus-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('opus-tests', trup_apply => 1);
    # Globs cover opus-tests and the libopus0 it links, whose soname package
    # name changes only with the ABI.
    record_info('packages', script_output("rpm -qa 'opus*' 'libopus*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testOpus',
            domain => 'console',
            run_timeout => 600,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
