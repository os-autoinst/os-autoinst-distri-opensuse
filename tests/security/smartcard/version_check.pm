# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Summary: Update the whole smart card package chain in SLE-15-SP4
# Maintainer: QE Security <none@suse.de>
# Tags: poo#103751, tc#1769856

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils qw(zypper_call systemctl package_upgrade_check);
use registration qw(add_suseconnect_product is_phub_ready);
use version_utils qw(is_sle is_tumbleweed is_leap);

sub run {
    select_serial_terminal;

    # Version check
    my $pkg_list = {
        'pam_pkcs11' => '0.6.10',
        'pcsc-asekey' => '3.7',
        'pcsc-ccid' => '1.4.36',
        'pcsc-cyberjack' => '3.99.5final.SP14',
        'pcsc-gempc' => '1.0.8',
        opensc => '0.22.0',
        'pcsc-lite' => '1.9.4',
        'libp11-3' => '0.4.11',
        'pcsc-tools' => '1.5.8',
    };
    delete $pkg_list->{'pcsc-gempc'} if (is_tumbleweed || is_leap || is_sle('>=16'));

    if (is_sle && is_phub_ready()) {
        add_suseconnect_product('PackageHub', undef, undef, undef, 300, 1);
    }
    elsif (is_sle) {
        # PackageHub-only packages, not available when PackageHub is disabled
        delete $pkg_list->{'pcsc-asekey'};
        delete $pkg_list->{'pcsc-cyberjack'};
    }
    zypper_call("in " . join(' ', keys %$pkg_list));
    package_upgrade_check($pkg_list);

    # pcscd service check
    systemctl('enable pcscd');
    systemctl('start pcscd');
    systemctl('is-active pcscd');
}

1;
