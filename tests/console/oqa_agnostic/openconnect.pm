# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Run the openconnect installed command line tests
# Package: openconnect-tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

sub run {
    select_serial_terminal;
    # openconnect-tests pulls glibc-locale, and auth-nonascii sets
    # LC_ALL=cs_CZ.ISO8859-2. The minimal MicroOS image has no ISO-8859-2
    # gconv module, so setlocale and the iconv password conversion also need
    # glibc-gconv-modules-extra. Both are system libraries, which
    # transactional.pm says must not be applied without a reboot, so the
    # transactional install reboots.
    install_package('openconnect-tests glibc-gconv-modules-extra', trup_reboot => 1);
    # openconnect-tests drives the installed openconnect binary and
    # libopenconnect against the ocserv server it requires.
    record_info('packages', script_output("rpm -qa 'openconnect*' 'libopenconnect*' 'ocserv*' 'glibc-locale*' 'glibc-gconv*'", proceed_on_failure => 1));
    # auth-nonascii depends on this locale and fails cryptically without it.
    assert_script_run 'test "$(LC_ALL=cs_CZ.ISO8859-2 locale charmap)" = ISO-8859-2';

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testOpenconnect',
            domain => 'console',
            # The suite runs 15 programs in about 85 s in runtime-test and the
            # runner caps each program at 300 s, so one hung program still fits
            # the bound. The install runs before run_timeout starts.
            run_timeout => 600,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
