# SUSE"s openQA tests
#
# Copyright 2019-2020 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: aaa_base
# Summary: test that uses some aaa_base binaries command line tools to regression test.
# - Creates directory /tmp/aaa_base_test
# - Changes to /tmp/aaa_base_test directory
# - Creates test-file.txt and test_dir
# - run command "old test-file.txt", after, ls -lah test-file*, check it moved
# - run rm on the moved file; then ls -lah
# - run rmdir /tmp/aaa_base_test/test_dir; then ls -lah
# - run get_kernel_version \$(ls /boot/vmlinu*-* | sort | tail -1)
# - run rpmlocate aaa_base
# - run /usr/sbin/sysconf_addword /etc/sysconfig/console CONSOLE_FONT
# eurlatgr.psfu, check the word is in CONSOLE_FONT
# - run /usr/sbin/sysconf_addword -r /etc/sysconfig/console CONSOLE_FONT
# eurlatgr.psfu, check the word is gone from CONSOLE_FONT
# - run service --status-all, checks for "loaded"
# - remove /tmp/aaa_base_test directory
# Maintainer: qe-core <qe-core@suse.com>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';

sub run {
    select_serial_terminal;

    #create work dir
    assert_script_run "mkdir /tmp/aaa_base_test && cd /tmp/aaa_base_test && touch test-file.txt && mkdir test_dir";

    #test basic aaa_base commands, and verify if works when need.
    assert_script_run "old test-file.txt && ls -lah test-file* && test ! -e test-file.txt";
    assert_script_run "rm /tmp/aaa_base_test/test-file.txt-* && ls -lah";
    assert_script_run "rmdir /tmp/aaa_base_test/test_dir && ls -lah";
    assert_script_run "rpmlocate aaa_base";
    assert_script_run "/usr/sbin/sysconf_addword /etc/sysconfig/console CONSOLE_FONT eurlatgr.psfu && grep 'CONSOLE_FONT=.*eurlatgr.psfu' /etc/sysconfig/console";
    assert_script_run "/usr/sbin/sysconf_addword -r /etc/sysconfig/console CONSOLE_FONT eurlatgr.psfu && ! grep 'CONSOLE_FONT=.*eurlatgr.psfu' /etc/sysconfig/console";
    validate_script_output "service --status-all", sub { /loaded/ };

    #Clean files used:
    assert_script_run "cd && rm -rf /tmp/aaa_base_test";
}

1;
