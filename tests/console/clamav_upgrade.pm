# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Test ClamAV installation, upgrade and basic functionality bsc#1258072
# - Dynamically fetch the "old" version from zypper
# - Install and verify
# - Upgrade to the latest version
# Maintainer: qe-core <qe-core@suse.com>

use Mojo::Base 'consoletest';
use serial_terminal 'select_serial_terminal';
use testapi;
use utils;
use version_utils;
use package_utils 'install_package';

sub run {
    select_serial_terminal;

    # Get the oldest and the newest version of clamav: zypper lists the newest first
    my ($old_version, $newest) = split ' ', script_output("zypper se -s -x clamav | grep \"| package\" | awk -F '|' 'NR==1 {n=\$4} END {print \$4, n}'", timeout => 300);
    record_info("Version Found", "Targeting old version: $old_version");
    if ($old_version eq $newest) {
        record_info('Skipped', "Only clamav $old_version is available, nothing to upgrade from");
        return;
    }

    # Install the specific old versions
    my $libfreshclam = ($old_version =~ /^1\.5\./) ? "libfreshclam4" : "libfreshclam3";
    my @pkgs = ("clamav", "clamav-milter", "libclamav12", "libclammspack0", $libfreshclam);
    my $install_list = join(" ", map { "$_=$old_version" } @pkgs);

    install_package("$install_list", trup_reboot => 1);

    # Verify installation
    assert_script_run("rpm -qa | grep -E '(clamav|libclam|libfresh)' | sort");
    my $ver = (split('-', $old_version))[0];
    validate_script_output("clamscan --version", qr/ClamAV $ver/);

    # Upgrade to the latest version available in the repo
    if ($ver =~ /1.4.3/) {
        # Failed with version 1.4.3 is expected, bsc#1267420
        zypper_call("up @pkgs", timeout => 300);
    } else {
        zypper_call("up clamav", timeout => 300);
    }

    # Verify the upgrade was successful
    my $new_version = script_output("clamscan --version | awk '{print \$2}' | cut -d/ -f1");
    die "Upgrade failed: Version is still $ver" if ($new_version eq $ver);

    record_info("Upgrade Succeed", "Upgraded from $old_version to $new_version");

    # Final functional check
    assert_script_run("clamscan --version");
}

1;
