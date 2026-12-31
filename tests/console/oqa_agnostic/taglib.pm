# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the taglib installed tests
# Package: taglib-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in taglib-tests needs a reboot (no kernel, bootloader or
    # service); trup_apply makes the new snapshot's /usr visible.
    install_package('taglib-tests', trup_apply => 1);
    # Glob instead of the soname packages libtag2 and libtag_c2, which change
    # on a library bump.
    record_info('packages', script_output("rpm -qa 'taglib*' 'libtag*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testTaglib',
            domain => 'console',
            run_timeout => 120,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
