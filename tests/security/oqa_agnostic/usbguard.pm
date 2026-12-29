# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: usbguard usbguard-tools
# Summary: Verify the usbguard USB-access-control engine on any SUT
# - Install usbguard with install_package (portable across zypper/dnf/apt)
# - Run the usbguard pytest suite from
#   data/security/openqa_agnostic/python/testUsbguard via agnosticTestRunner
#
# New, portable counterpart to tests/security/usbguard/usbguard.pm. It keeps the
# portable core (daemon active + device-policy flip + audit-log record) and skips
# device-specific or environment-specific checks instead of failing on
# minimal/VM images.
#
# Maintainer: QE Security <none@suse.de>
# Tags: poo#210159

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use version_utils 'is_bootloader_sdboot';
use agnosticTestRunner;

my %runner_args = (
    language => 'python',
    name => 'testUsbguard',
    domain => 'security',
    run_timeout => 900,
);

sub run {
    my ($self) = @_;
    select_serial_terminal;
    # install_package handles plain zypper (classic SLE) and transactional-update
    # (SLE Micro). On transactional systems the install lands in a new snapshot;
    # apply it to the running system without rebooting so the suite can use the
    # binaries now. With systemd-boot, apply shadows the ESP mounted at /boot, so
    # the runner's python3-pytest snapshot would get no boot entry and never boot
    # (bsc#1297676): reboot into the new snapshot instead.
    my %trup = is_bootloader_sdboot() ? (trup_reboot => 1) : (trup_apply => 1);
    install_package('usbguard usbguard-tools', trup_continue => 1, %trup);

    my $runner = agnosticTestRunner->new(\%runner_args);
    $runner->setup()->run_test()->parse_results()->cleanup();
}

1;
