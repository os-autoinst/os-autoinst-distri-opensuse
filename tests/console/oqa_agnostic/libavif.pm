# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the libavif installed command line tests
# Package: libavif-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in libavif-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('libavif-tests', trup_apply => 1);
    # Glob instead of the soname package libavif16, which changes on bumps.
    record_info('packages', script_output("rpm -qa 'libavif*' 'avif-tools*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testLibavif',
            domain => 'console',
            # One case may block for the runner's 300 s cap, plus about 30 s
            # of normal runtime. The install runs before run_timeout starts.
            run_timeout => 600,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
