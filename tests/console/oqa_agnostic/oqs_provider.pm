# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the oqs-provider installed command line tests
# Package: oqs-provider-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in oqs-provider-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('oqs-provider-tests', trup_apply => 1);
    # Glob instead of the soname package liboqs9, which changes on bumps.
    record_info('packages', script_output("rpm -qa 'oqs-provider*' 'liboqs*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testOqsProvider',
            domain => 'console',
            # One case may block for the runner's 300 s cap, plus under a
            # minute of normal runtime. The install runs before run_timeout starts.
            run_timeout => 600,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
