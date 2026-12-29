# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the gc installed tests
# Package: gc-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in gc-tests needs a reboot (only test binaries); trup_apply
    # makes the new snapshot's /usr visible.
    install_package('gc-tests', trup_apply => 1);
    # Globs so a soname or version bump does not break the lookup; the
    # pattern skips the unrelated libgcc runtime.
    record_info('packages', script_output("rpm -qa 'gc-tests*' 'libgc[0-9]*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testGc',
            domain => 'console',
            # The runner caps each case at 900 s; the slowest verification
            # run was under a minute, and the clean-VM probe of the runner
            # was 8 s. One hung case plus the remaining cases fits in 1000 s,
            # so the runner's own FAIL and summary are seen. The install
            # runs before run_timeout starts.
            run_timeout => 1000,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
