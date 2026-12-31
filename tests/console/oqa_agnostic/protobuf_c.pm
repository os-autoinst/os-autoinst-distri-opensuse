# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the protobuf-c installed tests
# Package: protobuf-c-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in protobuf-c-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('protobuf-c-tests', trup_apply => 1);
    record_info('packages', script_output("rpm -qa 'protobuf-c*' 'libprotobuf-c*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testProtobufC',
            domain => 'console',
            # Measured runtime under 10 s (slowest 8 s), runner cap 120 s
            # per case; the install runs before run_timeout starts.
            run_timeout => 180,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
