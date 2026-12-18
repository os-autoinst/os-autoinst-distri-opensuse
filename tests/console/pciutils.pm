#SUSE"s openQA tests
#
# Copyright 2024 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: pciutils
# Summary: PED-8229, Introduce smoke tests for PCI Utils
# Maintainer: QE-Core <qe-core@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils;
use version_utils 'is_sle';
use package_utils 'install_package';
use registration 'add_suseconnect_product';

sub run {
    select_serial_terminal;

    add_suseconnect_product('sle-module-development-tools') if (is_sle('>=15') && is_sle('<16'));
    install_package('cpupower powertop pciutils', trup_reboot => 1);
    record_info('pciutis version:', script_output('rpm -q pciutils'));

    # Run basic lspci and setpci tests on the first PCI device
    assert_script_run('lspci -nn');
    my ($dev, $vendor) = script_output('lspci -n | head -n1') =~ /^(\S+) [0-9a-f]{4}: ([0-9a-f]{4}):/ or die('No PCI device found by lspci');
    assert_script_run("lspci -vvv -s $dev");
    validate_script_output("setpci -s $dev VENDOR_ID.w", sub { m/^$vendor$/ });

    # Run basic powertop, sysinfo and cpupower tests
    assert_script_run('powertop --time=2 --html=/tmp/powertop_report');
    assert_script_run('test -s /tmp/powertop_report');
    assert_script_run('cpupower frequency-info');
}

1;
