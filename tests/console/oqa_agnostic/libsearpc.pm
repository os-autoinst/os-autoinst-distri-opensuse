# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the libsearpc installed tests
# Package: libsearpc-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in libsearpc-tests needs a reboot (only a test binary);
    # trup_apply makes the new snapshot's /usr visible.
    install_package('libsearpc-tests', trup_apply => 1);
    record_info('packages', script_output("rpm -qa 'libsearpc*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testLibsearpc',
            domain => 'console',
            # The runner has no per-case cap and finished in about 3 s in the
            # clean-VM probe, so 60 s bounds a hung run. The install runs
            # before run_timeout starts.
            run_timeout => 60,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
