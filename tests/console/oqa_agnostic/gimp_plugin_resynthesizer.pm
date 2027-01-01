# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the gimp-plugin-resynthesizer installed tests
# Package: gimp-plugin-resynthesizer-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # Nothing in gimp-plugin-resynthesizer-tests needs a reboot (a GIMP
    # plugin and its reference images); trup_apply makes the new snapshot's
    # /usr visible.
    install_package('gimp-plugin-resynthesizer-tests', trup_apply => 1);
    # Record the GIMP application the suite runs inside, including the
    # python3 plugin that adds a second batch interpreter. Glob the
    # libraries instead of the soname packages libgimp-3_0-0 and
    # libgimpui-3_0-0, which change on bumps.
    record_info('packages', script_output("rpm -qa 'gimp*' 'libgimp*'", proceed_on_failure => 1));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testGimpPluginResynthesizer',
            domain => 'console',
            # The slowest measured verification run took 517 s on aarch64
            # for 37 image comparisons in GIMP and the runner has no
            # per-case cap; 1000 s is about twice that. The install runs
            # before run_timeout starts.
            run_timeout => 1000,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
