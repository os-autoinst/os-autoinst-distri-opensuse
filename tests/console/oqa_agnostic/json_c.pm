# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the json-c installed tests
# Package: json-c-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in json-c-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('json-c-tests', trup_apply => 1);
    # Glob instead of the soname package libjson-c5, which changes on bumps.
    record_info('packages', script_output("rpm -qa 'json-c*' 'libjson-c*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testJsonC',
            domain => 'console',
            run_timeout => 120,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
