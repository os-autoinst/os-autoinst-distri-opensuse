# Copyright 2017-2020 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package version_utils;

use base Exporter;
use Exporter;
use strict;
use warnings;
use testapi qw(check_var get_var get_required_var set_var script_output record_info);
use version 'is_lax';
use Carp 'croak';
use Utils::Backends;
use Utils::Architectures;
use SemVer;
use POSIX 'strftime';

use constant {
    VERSION => [
        qw(
          is_sle
          is_sled
          is_sle_nvidia
          is_pre_15
          is_microos
          is_leap_micro
          is_sle_micro
          is_micro
          is_alp
          is_agama
          is_headless_installation
          is_aeon
          is_selfinstall
          is_gnome_next
          is_jeos
          is_community_jeos
          is_krypton_argon
          is_leap
          is_opensuse
          is_tumbleweed
          is_slowroll
          is_rescuesystem
          is_sles4sap
          is_sles4sap_standard
          is_sles4migration
          is_released
          is_rt
          is_hpc
          is_staging
          is_storage_ng
          is_using_system_role
          is_using_system_role_first_flow
          is_public_cloud
          is_leap_migration
          is_tunneled
          is_bootloader_grub2
          is_bootloader_sdboot
          is_bootloader_grub2_bls
          get_bootloader
          get_default_bootloader
          is_plasma6
          requires_role_selection
          check_version
          get_os_release
          check_os_release
          verify_os_version
          package_version_cmp
          get_version_id
          php_version
          has_selinux_by_default
          has_selinux
          has_yast
          is_wsl
          is_ltss
        )
    ],
    BACKEND => [
        qw(
          is_vmware
          is_hyperv
          is_hyperv_in_gui
          is_aarch64_uefi_boot_hdd
          is_svirt_except_s390x
        )
    ],
    SCENARIO => [
        qw(
          install_this_version
          install_to_other_at_least
          is_upgrade
          is_sle12_hdd_in_upgrade
          is_installcheck
          is_desktop_installed
          is_system_upgrading
          is_virtualization_server
          is_server
          is_transactional
          is_livecd
          is_quarterly_iso
          uses_qa_net_hardware
          has_test_issues
        )
    ]
};

=head1 VERSION_UTILS

=head1 SYNOPSIS

Contains all the functions related to version checking
=cut

our @EXPORT = (@{(+VERSION)}, @{(+SCENARIO)}, @{+BACKEND});

our %EXPORT_TAGS = (
    VERSION => (VERSION),
    BACKEND => (BACKEND),
    SCENARIO => (SCENARIO)
);

=head2 is_jeos

Returns true if called on jeos
=cut

sub is_jeos {
    return get_var('FLAVOR', '') =~ /(JeOS|Minimal-VM)/ || get_var('MINIMAL_VM');
}

=head2 is_vmware

Returns true if called on vmware
=cut

sub is_vmware {
    return check_var('VIRSH_VMM_FAMILY', 'vmware');
}

=head2 is_krypton_argon

Returns true if called on krypton or argon
=cut

sub is_krypton_argon {
    return get_var('FLAVOR', '') =~ /(Krypton|Argon)/;
}

=head2 is_gnome_next

Returns true if called on Gnome-Live
=cut

sub is_gnome_next {
    return get_var('FLAVOR', '') =~ /Gnome-Live/;
}

=head2 is_installcheck

Returns true if 'INSTALLCHECK' is set
=cut

sub is_installcheck {
    return get_var('INSTALLCHECK');
}

=head2 is_rescuesystem

Returns true if called on a rescue system
=cut

sub is_rescuesystem {
    return get_var('RESCUESYSTEM');
}

=head2 is_virtualization_server

Returns true if called on a virtualization server
=cut

sub is_virtualization_server {
    return get_var('SYSTEM_ROLE', '') =~ /(kvm|xen)/;
}

=head2 is_livecd

Returns true if executed on a live cd
=cut

sub is_livecd {
    return get_var("LIVECD");
}

=head2 check_version

Usage: check_version('>15.0', get_var('VERSION'), '\d{2}')
Query format: [= > < >= <=] version [+] (Example: <=12-sp3 =12-sp1 <4.0 >=15 3.0+)
Check against: product version to check against - probably get_var('VERSION')
Regex format: checks query version format (Example: /\d{2}\.\d/)#
=cut

sub check_version {
    my $query = lc shift;
    my $pv = lc shift;
    my $regex = shift // qr/[^<>=+]+/;

    # Matches operator($op), version($qv), plus($plus) - regex101.com to debug ;)
    if ($query =~ /^(?(?!.*\+$)(?<op>[<>=]|[<>]=))(?<qv>$regex)(?<plus>\+)?$/i) {
        my $qv = $+{qv} or die "Query $query not matching required format $regex";

        # Compare versions if they can be parsed
        if (is_lax($pv) && is_lax($qv)) {
            $pv = version->declare($pv);
            $qv = version->declare($qv);
        }
        elsif (index($pv, "sp") == -1 && index($qv, "sp") == -1) {
            eval {
                $pv = SemVer->declare($pv);
                $qv = SemVer->declare($qv);
            }
        }
        return $pv ge $qv if $+{plus} || $+{op} eq '>=';
        return $pv le $qv if $+{op} eq '<=';
        return $pv gt $qv if $+{op} eq '>';
        return $pv lt $qv if $+{op} eq '<';
        return $pv eq $qv if $+{op} eq '=';
    }
    # Version should be matched and processed by now
    croak "Unsupported version parameter for check_version: '$query'";
}

=head2 is_microos

Check if distribution is openSUSE MicroOS with optional filter:
Media type: DVD (iso) or VMX (all disk images)
Version: Tumbleweed | 15.2 (Leap)
Flavor: DVD | MS-HyperV | XEN | KVM-and-Xen | ..
=cut

sub is_microos {
    my $filter = shift;
    my $distri = get_var('DISTRI');
    my $flavor = get_var('FLAVOR');
    my $version = get_var('VERSION');
    return 0 unless $distri && $distri =~ /microos/;
    return 1 unless $filter;

    my $version_is_tw = ($version =~ /Tumbleweed/ || $version =~ /^Staging:/);

    if ($filter eq 'DVD') {
        return $flavor =~ /DVD/;    # DVD and Staging-?-DVD
    }
    elsif ($filter eq 'VMX') {
        return $flavor =~ /image|default|kvm/i;
    }
    elsif ($filter eq 'Tumbleweed') {
        return $version_is_tw;
    }
    elsif ($filter =~ /\d\.\d\+?$/) {
        # If we use '+' it means "this or newer", which includes tumbleweed
        return ($filter =~ /\+$/) if $version_is_tw;
        return check_version($filter, $version, qr/\d{1,}\.\d/);
    }
    else {
        return $flavor eq $filter;    # Specific FLAVOR selector
    }
}

=head2 is_leap_micro

Check if distribution is openSUSE Leap Micro
=cut

sub is_leap_micro {
    my $query = shift;
    my $version = shift // get_var('VERSION');

    return 0 unless check_var('DISTRI', 'leap-micro');
    return 1 unless $query;

    # Version check
    return check_version($query, $version, qr/\d{1,}\.\d/);
}

=head2 is_sle_micro

Check if distribution is SUSE Linux Enterprise Micro
=cut

sub is_sle_micro {
    my $query = shift;
    my $version = shift // get_var('VERSION');

    return 0 unless check_var('DISTRI', 'sle-micro');
    return 1 unless $query;

    # Version check
    return check_version($query, $version, qr/\d{1,}\.\d/);
}

=head2 is_micro

Check if distribution is any of MicroOS, Leap Micro or SL-Micro
=cut

sub is_micro {
    my $query = shift;
    my $version = shift // get_var('VERSION');

    return is_microos($query, $version) || is_leap_micro($query, $version) || is_sle_micro($query, $version);
}

=head2 is_alp

Check if distribution is ALP
=cut

sub is_alp {
    my $query = shift;
    my $version = shift // get_var('VERSION');

    return 0 unless check_var('DISTRI', 'alp');
    return 1 unless $query;

    # Version check
    return check_version($query, $version, qr/\d{1,}\.\d/);
}

=head2 is_aeon

Check if distribution is Aeon
=cut

sub is_aeon {
    return check_var('DISTRI', 'aeon');
}

=head2 is_selfinstall

Check if SLEM is in flavor of self installable iso
=cut

sub is_selfinstall {
    return get_var('FLAVOR') =~ /selfinstall/i || check_var('SELFINSTALL', '1');
}

=head2 is_tumbleweed

Returns true if called on tumbleweed
=cut

sub is_tumbleweed {
    # Tumbleweed and its stagings
    return 0 unless check_var('DISTRI', 'opensuse');
    return 1 if get_var('VERSION') =~ /Tumbleweed|Slowroll/;
    return 1 if is_gnome_next;
    return get_var('VERSION') =~ /^Staging:/;
}

=head2 is_slowroll

Returns true if called on slowroll
=cut

sub is_slowroll {
    # Slowroll and its stagings
    return 0 unless check_var('DISTRI', 'opensuse');
    return 1 if get_var('VERSION') =~ /Slowroll/;
    # Staging has VERSION=Slowroll:Staging which is covered by the line above
}

=head2 is_leap

Check if distribution is Leap with optional filter for:
Version: <=42.2 =15.0 >15.0 >=42.3 15.0+
=cut

sub is_leap {
    my $query = shift;
    my $version = get_var('VERSION', '');

    # Leap and its stagings
    return 0 unless check_var('DISTRI', 'opensuse');
    return 0 unless $version =~ /^\d{2,}\.\d/ || $version =~ /^Jump/;
    # GNOME-Next is 'mean' as it can be VERSION=42.0, easily to be confused with Leap 42.x
    # But GNOME-Next is always based on Tumbleweed
    return 0 if is_gnome_next;
    return 1 unless $query;

    # Hacks for staging and HG2G :)
    $query =~ s/^([<>=]*)42/${1}14/;
    $version =~ s/^42/14/;
    $version =~ s/:(Core|S)[:\w]*//i;
    $version =~ s/^Jump://i;

    return check_version($query, $version, qr/\d{2,}(?:\.\d)?/);
}

=head2 is_opensuse

Returns true if called on opensuse
=cut

sub is_opensuse {
    return 1 if check_var('DISTRI', 'opensuse');
    return 1 if check_var('DISTRI', 'microos');
    return 1 if check_var('DISTRI', 'leap-micro');
    return 0;
}

=head2 is_sle

Check if distribution is SLE with optional filter for:
Version: <=12-sp3 =12-sp1 >11-sp1 >=15 15+ (>=15 and 15+ are equivalent)
=cut

sub is_sle {
    my $query = shift;
    my $version = shift // get_var('VERSION_TO_INSTALL', get_var('VERSION'));

    return 0 unless check_var('DISTRI', 'sle');
    return 1 unless $query;

    # Version check
    return check_version($query, $version, qr/\d{2}((?:-sp\d)?|(?:\.\d)?)/);
}

=head2 is_sled

Check if distribution is SLED
=cut

sub is_sled {
    return check_var('SLE_PRODUCT', 'sled');
}

=head2 is_sle_nvidia

Returns true if called on SLES for NVIDIA
=cut

sub is_sle_nvidia {
    return check_var('AGAMA_PRODUCT_ID', 'SLES_NVIDIA');
}

=head2 is_transactional

Returns true if called on a transactional server
=cut

sub is_transactional {
    return 1 if (is_microos || is_sle_micro || is_leap_micro);
    return 1 if (is_alp && get_var('FLAVOR') !~ /NonTransactional/);
    return 1 if (get_var('FLAVOR', '') =~ /transactional/i);
    return 1 if (check_var('TRANSACTIONAL', '1'));
}

=head2 is_sles4migration

Returns true if called in a migration scenario
=cut

sub is_sles4migration {
    return get_var('FLAVOR', '') =~ /Migration|migrated/ && check_var('SLE_PRODUCT', 'sles');
}

=head2 is_sles4sap

Returns true if called in a SAP test
=cut

sub is_sles4sap {
    return get_var('FLAVOR', '') =~ /SAP/i || check_var('SLE_PRODUCT', 'sles4sap');
}

=head2 is_sles4sap_standard

Returns true if called in an SAP standard test
=cut

sub is_sles4sap_standard {
    return is_sles4sap && check_var('SLES4SAP_MODE', 'sles');
}

=head2 is_rt

Returns true if called on a real time system
=cut

sub is_rt {
    return (check_var('SLE_PRODUCT', 'rt') || get_var('FLAVOR') =~ /-rt/i);
}

=head2 is_hpc

Returns true if called in an HPC test
=cut

sub is_hpc {
    return check_var('SLE_PRODUCT', 'hpc');
}

=head2 is_wsl

Returns true if called on a wsl build, which is identified by its flavor.
=cut

sub is_wsl { check_var('FLAVOR', 'WSL') }

=head2 is_dualboot

Returns true if called on a dual boot test
=cut

sub is_dualboot { check_var('DUALBOOT', 1) }

=head2 is_released

Returns true if called on a released build
=cut

sub is_released {
    return get_var('FLAVOR') =~ /Incidents|Updates|QR/;
}


=head2 is_staging

Returns true if called in staging, checks for a particular staging if argument is passed
=cut

sub is_staging {
    my $staging = shift;
    return check_var('STAGING', $staging) if $staging;
    return get_var('STAGING');
}

=head2 is_storage_ng

Returns true if storage_ng is used
=cut

sub is_storage_ng {
    return get_var('STORAGE_NG') || is_sle('15+');
}

=head2 is_upgrade

Returns true in upgrade scenarios
=cut

sub is_upgrade {
    return get_var('UPGRADE') || get_var('ONLINE_MIGRATION') || get_var('ZDUP') || get_var('AUTOUPGRADE') || get_var('LIVE_UPGRADE');
}

=head2 is_sle12_hdd_in_upgrade

Returns true if called in SLES12 upgrade scenario
=cut

sub is_sle12_hdd_in_upgrade {
    return is_upgrade && is_sle('<15', get_var('HDDVERSION'));
}

=head2 is_desktop_installed

Returns true if a desktop is installed
=cut

sub is_desktop_installed {
    return get_var("DESKTOP") !~ /textmode|minimalx/;
}

=head2 is_system_upgrading

#TODO this should be documented
=cut

sub is_system_upgrading {
    # If PATCH=1, make sure patch action is finished
    return is_upgrade && (!get_var('PATCH') || (get_var('PATCH') && get_var('SYSTEM_PATCHED')));
}

=head2 is_pre15

Returns if system is older than SLE or Leap 15
=cut

sub is_pre_15 {
    return (is_sle('<15') || is_leap('<15.0')) && !is_tumbleweed;
}

=head2 is_aarch64_uefi_boot_hdd

Returns true if system is aarch64 with uefi and shall boot an hdd image
=cut

sub is_aarch64_uefi_boot_hdd {
    return get_var('MACHINE') =~ /aarch64/ && get_var('UEFI') && get_var('BOOT_HDD_IMAGE');
}

=head2 is_server

Returns true if executed on a server pattern, SLES4SAP or SLES4MIGRATION
=cut

sub is_server {
    return 1 if is_sles4sap();
    return 1 if is_sles4migration();
    return 1 if get_var('FLAVOR', '') =~ /^Server/;
    return 1 if get_var('FLAVOR', '') =~ /^DMS-QEMU/;
    return 1 if is_public_cloud();
    # If unified installer, we need to check SLE_PRODUCT
    return 0 if get_var('FLAVOR', '') !~ /^Installer-|^Online|^Full/;
    return check_var('SLE_PRODUCT', 'sles');
}

=head2 install_this_version

Returns true if INSTALL_TO_OTHERS is not set
=cut

sub install_this_version {
    return !check_var('INSTALL_TO_OTHERS', 1);
}

=head2 install_to_other_at_least

Check the real version of the test machine is at least some value, rather than the VERSION variable
It is for version checking for tests with variable "INSTALL_TO_OTHERS".
=cut

sub install_to_other_at_least {
    my $version = shift;

    if (!check_var("INSTALL_TO_OTHERS", "1")) {
        return 0;
    }

    #setup the var for real VERSION
    my $real_installed_version = get_var("REPO_0_TO_INSTALL");
    $real_installed_version =~ /.*SLES?-(\d+-SP\d+)-.*/m;
    $real_installed_version = $1;
    set_var("REAL_INSTALLED_VERSION", $real_installed_version);
    bmwqemu::save_vars();

    return is_sle(">=$version", $real_installed_version);
}

=head2 is_using_system_role

system_role selection during installation was added as a new feature since sles12sp2
so system_role.pm should be loaded for all tests that actually install to versions over sles12sp2
no matter with or without INSTALL_TO_OTHERS tag
On SLE 15 SP0 we unconditionally have system roles screen
SLE 15 SP1:
    * Has system roles only if more than one is available, meaning either registered or with all packages DVD;
    * RT Product has only one (minimal) role.
On microos, leap 15.1+, TW we have it instead of desktop selection screen
=cut

sub is_using_system_role {
    return is_sle('>=12-SP2') && is_sle('<15')
      && is_x86_64
      && is_server()
      && (!is_sles4sap() || is_sles4sap_standard())
      && (install_this_version() || install_to_other_at_least('12-SP2'))
      || (is_sles4sap() && main_common::is_updates_test_repo())
      || is_sle('=15')
      || (is_sle('>15') && (check_var('SCC_REGISTER', 'installation') || get_var('ADDONS') || get_var('ADDONURL') || get_var('FLAVOR') =~ /TERADATA/))
      || (is_sle('15-SP2+') && check_var('FLAVOR', 'Full'))
      || (is_opensuse && !is_leap('<15.1'))    # Also on leap 15.1, TW, MicroOS
}

=head2 is_using_system_role_first_flow

On leap 15.0 we have desktop selection first, and everywhere, where we have system roles
=cut

sub is_using_system_role_first_flow {
    return is_leap('=15.0') || is_using_system_role;
}

=head2 requires_role_selection

If there is only one role, there is no selection offered
=cut

sub requires_role_selection {
    # Applies to Krypton and Argon based on Leap 15.1+
    return !is_krypton_argon;
}

=head2 has_product_selection

    has_product_selection;

Identify cases when Installer has to show Product Selection screen.

Starting with SLE 15, all products are distributed using one medium, and Product
to install has to be chosen explicitly.

Though, there are some exceptions (like s390x on Sle15 SP0) when there is only
one Product, so that License agreement is shown directly, skipping the Product
selection step. Also, Product Selection screen is not shown during upgrade.
on SLE 15+, zVM preparation test shouldn't show Product Selection screen.

Returns true (1) if Product Selection step has to be shown for the certain
configuration, otherwise returns false (0).
=cut

sub has_product_selection {
    # Product selection behavior changed for s390 on 15-SP4, so now there's only a single product
    # and there's no need for the installer to request anything, however for QU this might change
    # following PR should be used as a reference for when product selection changes again in the
    # future
    # https://github.com/os-autoinst/os-autoinst-distri-opensuse/pull/13880
    my $does_not_have = is_sle('>=15-SP4') && check_var('FLAVOR', 'Full') && is_s390x();
    if (is_sle('15+') && !get_var('UPGRADE')) {
        return 0 if $does_not_have;
        return (is_sle('>=15-SP1') || !is_s390x()) && !get_var('BASE_VERSION');
    }
}

=head2 has_license_on_welcome_screen

    has_license_on_welcome_screen;

Identify cases when License Agreement has to be shown on Welcome screen and should be accepted there.

Returns true (1) if License Agreement has to be shown on Welcome screen for the certain
configuration, otherwise returns false (0).

=cut

sub has_license_on_welcome_screen {
    return 1 if is_sle_micro;
    if (get_var('HASLICENSE')) {
        return 1 if (
            ((is_sle('>=15-SP1') && get_var('BASE_VERSION') && !get_var('UPGRADE')) && is_s390x())
            || is_sle('<15')
            || (is_sle('=15') && is_s390x())
            || (is_sle('>=15-SP4') && check_var('FLAVOR', 'Full') && is_s390x() && !get_var('UPGRADE'))
        );
    }

    return 0;
}

=head2 has_license_to_accept

Returns true if the system has a license that needs to be accepted
=cut

sub has_license_to_accept {
    return has_license_on_welcome_screen || has_product_selection;
}

=head2 uses_qa_net_hardware

Returns true if the SUT uses qa net hardware
=cut

sub uses_qa_net_hardware {
    return !check_var("IPXE", "1") && is_ipmi || check_var("BACKEND", "generalhw");
}

=head2 get_os_release

Get SLE release version, service pack, distribution name and ID_LIKE info from any running sles os without any dependencies
It parses the info from /etc/os-release file, which can reside in any physical host or virtual machine
The file can also be placed anywhere as long as it can be reached somehow by its absolute file path,
which should be passed in as the second argument os_release_file, for example, "/etc/os-release"
At the same time, connection method to the entity in which the file reside should be passed in as the
first argument go_to_target, for example, "ssh root at name or ip address" or "way to download the file"
For use only on locahost, no argument needs to be specified
The 4th return value (ID_LIKE) is useful to detect e.g. sle-micro, which since the SLE 16 unified base
reports ID="sles" and only differentiates itself via ID_LIKE containing "sle-micro"/"microos"
=cut

sub get_os_release {
    my ($go_to_target, $os_release_file) = @_;
    $go_to_target //= '';
    $os_release_file //= '/etc/os-release';
    my %os_release = script_output("$go_to_target cat $os_release_file") =~ /^([^#]\S+)="?([^"\r\n]+)"?$/gm;
    %os_release = map { uc($_) => $os_release{$_} } keys %os_release;
    ($os_release{VERSION}) = $os_release{VERSION} =~ /(^\d+\S*\d*)/im;
    my ($os_version, $os_service_pack) = split(/\.|-sp/i, $os_release{VERSION});
    $os_service_pack //= 0;
    return $os_version, $os_service_pack, $os_release{ID}, $os_release{ID_LIKE} // '';
}

=head2 check_os_release

Identify running os without any dependencies parsing the I</etc/os-release>.

=over 4

=item C<distri_name> - The expected distribution name to compare.

=item C<line> - The line we'll be parsing and checking.

=item C<go_to_target> - Command connecting to the SUT

=item C<os_release_file> - The full path to the Operating system identification file. Default to I</etc/os-release>.

Returns 1 (true) if the ID_LIKE variable contains C<distri_name>.

=back
=cut

sub check_os_release {
    my ($distri_name, $line, $go_to_target, $os_release_file) = @_;
    die '$distri_name is not given' unless $distri_name;
    die '$line is not given' unless $line;
    $go_to_target //= '';
    $os_release_file //= '/etc/os-release';
    my $os_like_name = script_output("$go_to_target grep -e \"^$line\\b\" ${os_release_file} | cut -d'\"' -f2");
    return ($os_like_name =~ /$distri_name/i);
}

=head2 verify_os_version

  verify_os_version([$version, [$os_release_file]]);

Make sure that the os release version matches C<$version>. Compare the
"VERSION" or "VARIANT" line in C<$os_release_file> with C<$version> and die
with the PRETTY_NAME of the os release if they do not match.
VARIANT contains the version on SL Micro/Microos from 6.2.

C<$version> is "VERSION" var by default. It can also use the format of
UPGRADE_PRODUCT (sles-15-sp7), which is converted to the VERSION format (15-SP7).
C<$os_release_file> is /etc/os-release by default.

Returns the matching line of the os release.

=cut

sub verify_os_version {
    my ($version, $os_release_file) = @_;
    $version //= get_var("VERSION");
    $os_release_file //= '/etc/os-release';
    # Convert the UPGRADE_PRODUCT format to the VERSION format: sles-15-sp7 to 15-SP7
    $version = uc($version =~ s/^sles-//ir) if $version =~ /^sles-/i;
    my $match = script_output("grep 'VERSION=\\|VARIANT=' $os_release_file | grep $version", proceed_on_failure => 1);
    unless ($match) {
        my $pretty_name = script_output("grep '^PRETTY_NAME=' $os_release_file | cut -d'\"' -f2", proceed_on_failure => 1);
        die "OS version mismatch: expected $version, but $os_release_file has $pretty_name";
    }
    record_info('OS version', "OS runs the expected version $version:\n$match");
    return $match;
}

=head2 is_public_cloud

Returns true if PUBLIC_CLOUD is set to 1
=cut

sub is_public_cloud {
    return get_var('PUBLIC_CLOUD');
}

=head2 is_leap_migration

Returns true if called in a leap to sle migration scenario
=cut

sub is_leap_migration {
    return is_upgrade && get_var('ORIGIN_SYSTEM_VERSION') =~ /leap/;
}

=head2 is_tunneled

Returns true if TUNNELED is set to 1
=cut

sub is_tunneled {
    return get_var('TUNNELED', 0);
}

=head2 is_community_jeos

Returns true for tests using the images built by the "JeOS" package on OBS
=cut

sub is_community_jeos {
    return (get_var('FLAVOR', '') =~ /JeOS-for-(AArch64|armv9|RISCV|RPi)/);
}

=head2 is_bootloader_grub2

Returns true if the SUT uses GRUB2 as bootloader
=cut

sub is_bootloader_grub2 {
    return get_bootloader() eq 'grub2';
}

=head2 is_bootloader_sdboot

Returns true if the SUT uses systemd-boot as bootloader
=cut

sub is_bootloader_sdboot {
    return get_bootloader() eq 'systemd-boot';
}

=head2 is_bootloader_grub2_bls

Returns true if the SUT uses GRUB2-BLS as bootloader
=cut

sub is_bootloader_grub2_bls {
    return get_bootloader() eq 'grub2-bls';
}

=head2 is_migrating_from

Returns true if VERSION_UPGRADE_FROM set as expected version.
=cut

sub is_migrating_from {
    my ($version_query) = @_;
    my $from = get_var('VERSION_UPGRADE_FROM');
    return $from && check_version($version_query, $from);
}

=head2 get_bootloader

Returns the expected bootloader based on test variables
can be grub2, grub2-bls or systemd-boot
=cut

sub get_bootloader {
    my $bootloader = get_var('BOOTLOADER');
    return $bootloader if $bootloader;

    return 'wsl' if is_wsl;
    return 'grub2' if !(check_var('UEFI', 1) || check_var('IPXE_UEFI', 1));
    # https://jira.suse.com/browse/PED-10703, BLS support in sle16.2 + UEFI
    return 'grub2' if is_sle('<16.2') || is_leap('<16.2') || is_sle_micro || is_migrating_from('<16.2');
    return 'grub2' if (get_var('FLAVOR', '') =~ /(MicroOS-SelfInstall|MicroOS-Image|Image-ContainerHost|JeOS-for-kvm-and-xen|JeOS-for-OpenStack-Cloud)$/);
    return 'grub2' if is_community_jeos;
    return 'grub2' if is_slowroll;
    return 'systemd-boot';
}

=head2 get_default_bootloader

Returns the default bootloader, can be grub2, grub2-bls or sdboot
This is a helper function for unit tests.
=cut

sub get_default_bootloader {
    return 'grub2' if is_bootloader_grub2;
    return 'grub2-bls' if is_bootloader_grub2_bls;
    return 'systemd-boot' if is_bootloader_sdboot;
    die "Could not figure out bootloader";
}

=head2 is_plasma6

Returns true if the SUT uses Plasma 6.
=cut

sub is_plasma6 {
    return 0 unless check_var('DESKTOP', 'kde');
    return 1 if is_krypton_argon;
    return 0 if is_leap("<16.0");
    return 1;
}


=head2 has_test_issues

Returns true if test issues are present (i.e. is update tests are present)

=cut

sub has_test_issues() {
    if (is_opensuse) {
        return 1 if (get_var('OS_TEST_ISSUES') ne "");
    } elsif (is_sle) {
        return 1 if (get_var('BASE_TEST_ISSUES') ne "");
        return 1 if (get_var('CONTM_TEST_ISSUES') ne "");
        return 1 if (get_var('DESKTOP_TEST_ISSUES') ne "");
        return 1 if (get_var('LEGACY_TEST_ISSUES') ne "");
        return 1 if (get_var('OS_TEST_ISSUES') ne "");
        return 1 if (get_var('PYTHON2_TEST_ISSUES') ne "");
        return 1 if (get_var('SCRIPT_TEST_ISSUES') ne "");
        return 1 if (get_var('SDK_TEST_ISSUES') ne "");
        return 1 if (get_var('SERVERAPP_TEST_ISSUES') ne "");
        return 1 if (get_var('WE_TEST_ISSUES') ne "");
    }
    return 0;
}

=head2 package_version_cmp

Compare two SUSE-style version strings. Returns an integer that is less than,
equal to, or greater than zero if the first argument is less than, equal to,
or greater than the second one, respectively.

=cut

sub package_version_cmp {
    my ($ver1, $ver2) = @_;

    my @chunks1 = split(/[+-]/, $ver1);
    my @chunks2 = split(/[+-]/, $ver2);
    my $chunk_cnt = $#chunks1 > $#chunks2 ? scalar @chunks1 : scalar @chunks2;

    for (my $cid = 0; $cid < $chunk_cnt; $cid++) {
        my @tokens1 = split(/\./, $chunks1[$cid] // '0');
        my @tokens2 = split(/\./, $chunks2[$cid] // '0');
        my $token_cnt = scalar @tokens1;
        $token_cnt = scalar @tokens2 if $#tokens2 > $#tokens1;

        for (my $tid = 0; $tid < $token_cnt; $tid++) {
            my $tok1 = $tokens1[$tid] // '0';
            my $tok2 = $tokens2[$tid] // '0';

            if ($tok1 =~ m/^\d+$/ && $tok2 =~ m/^\d+$/) {
                next if $tok1 == $tok2;
                return $tok1 - $tok2;
            } else {
                next if $tok1 eq $tok2;
                return 1 if $tok1 gt $tok2;
                return -1;
            }
        }
    }

    return 0;
}

=head2 is_quarterly_iso

Returns true if called in quarterly iso testing
=cut

sub is_quarterly_iso {
    return 1 if get_var('FLAVOR', '') =~ /QR/;
}

=head2 get_version_id

  get_version_id(dst_machine => 'machine')

Get SLES version from VERSION_ID in /etc/os-release. This subroutine also supports
performing query on remote machine if dst_machine is given specific ip address or
fqdn text of the remote machine. If C<dst_machine> is given it will run on the remote
as B<root>. To run it as another user, C<dst_machine> can be also specified as [user@]hostname.

The default location that contains VERSION_ID is file /etc/os-release if nothing else
is passed in to argument verid_file.

=cut

sub get_version_id {
    my (%args) = @_;
    $args{dst_machine} //= 'localhost';
    $args{verid_file} //= '/etc/os-release';

    my $cmd = "cat $args{verid_file} | grep VERSION_ID | grep -Eo \"[[:digit:]]{1,}\\.[[:digit:]]{1,}\"";
    if ($args{dst_machine} ne 'localhost') {
        if ($args{dst_machine} =~ /^(\w+)@.+/) {
            $cmd = "ssh $args{dst_machine} " . "$cmd";
        } else {
            $cmd = "ssh root\@$args{dst_machine} " . "$cmd";
        }
    }
    return script_output($cmd);
}

sub php_version {
    my ($php, $php_pkg, $php_ver);
    if (is_sle('<15')) {
        $php = 'php';
        $php_pkg = 'php5';
        $php_ver = '5';
    }
    elsif (is_leap("<15.4") || is_sle("<15-SP4")) {
        $php = 'php7';
        $php_pkg = 'php7';
        $php_ver = '7';
    }
    else {
        $php = 'php8';
        $php_pkg = 'php8';
        $php_ver = '8';
    }
    ($php, $php_pkg, $php_ver);
}

=head2 has_selinux_by_default

Returns true if the distro has SELinux as default MAC
=cut

sub has_selinux_by_default {
    return is_tumbleweed || is_sle_micro('5.4+') || is_leap_micro('5.4+') || is_microos || is_sle('16+') || is_leap('16.0+');
}

=head2 has_selinux

    has_selinux;

Returns true if the system has SELinux enabled, will use C<SECURITY_MAC> variable if defined, otherwise will use
C<SELINUX> variable or fall back to default value.
=cut

sub has_selinux {
    my $security_mac = get_var('SECURITY_MAC');
    if (defined $security_mac) {
        return $security_mac eq 'selinux';
    } else {
        return get_var('SELINUX', has_selinux_by_default);
    }
}

=head2 has_yast_by_default

Returns true if the distribution is expected to pull YaST via patterns_base.
=cut

sub has_yast_by_default {
    return 1 if is_sle('<16') || is_leap('<16');
    return 0;
}

=head2 has_yast

Returns true if YaST is available in default installation, C<HAS_YAST> will override the default.
=cut

sub has_yast {
    return get_var('HAS_YAST', has_yast_by_default);
}

=head2 is_agama

Check if agama installation is being used
=cut

sub is_agama {
    return 1 if get_var('AGAMA');
    return 1 if get_var('INST_AUTO');

    my $flavor = get_var('FLAVOR', '');
    return 1 if $flavor =~ /agama/;
    return 1 if is_opensuse && $flavor =~ /(online|offline)-install/;

    return 0;
}

=head2 is_headless_installation

Check if agama headless installation is being used
=cut

sub is_headless_installation {
    return 1 if (get_var('EXTRABOOTPARAMS', '') =~ /systemd.unit=multi-user.target/);
    return 0;
}

=head2 is_ltss

Returns true if the system is running on LTSS (Long Term Service Support)
=cut

sub is_ltss {
    my $version = get_required_var('VERSION');
    my $current_date = strftime("%Y%m%d", localtime);
    # Product Support Lifecycle Dates defined at https://www.suse.com/lifecycle
    my %general_ends = (
        '15-SP7' => '20310731',
        '16.0' => '20271130',
        '16.1' => '20281130',
        '16.2' => '20291130',
        '16.3' => '20301130',
        '16.4' => '20311130',
        '16.5' => '20321130',
        '16.6' => '20351130'
    );
    # Not valid for openSUSE products
    return 0 if is_opensuse;

    # All versions <=15-SP6 are already in LTSS
    return 1 if is_sle('<=15-SP6');

    # Die if version is not in the lifecycle table (including non-SLE products)
    die "Version $version is not defined in LTSS lifecycle table.\nPlease update lib/version_utils.pm\n\n"
      unless exists $general_ends{$version};

    # Check if current date is past the lifecycle date
    return $general_ends{$version} <= $current_date;
}
