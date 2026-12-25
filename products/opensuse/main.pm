# SUSE's openQA tests
#
# Copyright 2009-2013 Bernhard M. Wiedemann
# Copyright 2012-2020 SUSE LLC
# SPDX-License-Identifier: FSFAP

use strict;
use warnings;
use testapi qw(check_var get_var get_required_var set_var);
use lockapi;
use needle;
use version_utils qw(:VERSION is_upgrade);
use File::Find;
use File::Basename;
use DistributionProvider;
use scheduler 'load_yaml_schedule';
use main_containers;
use main_security;
BEGIN {
    unshift @INC, dirname(__FILE__) . '/../../lib';
}
use utils;
use version_utils qw(is_jeos is_gnome_next is_krypton_argon is_leap is_tumbleweed is_rescuesystem is_desktop_installed is_opensuse is_sle is_staging);
use main_common;
use main_ltp_loader 'load_kernel_tests';
use known_bugs;
use Utils::Architectures qw(is_aarch64);
use YuiRestClient;

init_main();

sub cleanup_needles {
    remove_common_needles;
    for my $distri (qw(opensuse microos)) {
        unregister_needle_tags("ENV-DISTRI-$distri") unless check_var('DISTRI', $distri);
    }
    unregister_needle_tags('ENV-LIVECD-' . (get_var('LIVECD') ? 0 : 1));
    for my $wm (qw(mate lxqt enlightenment awesome)) {
        remove_desktop_needles($wm) unless check_var('DE_PATTERN', $wm);
    }
    unregister_needle_tags('ENV-LEAP-1') unless is_leap;
    unregister_needle_tags('ENV-VERSION-Tumbleweed') unless is_tumbleweed;
    for my $flavor (qw(Krypton-Live Argon-Live GNOME-Live KDE-Live XFCE-Live Rescue-CD JeOS-for-AArch64 JeOS-for-kvm-and-xen)) {
        unregister_needle_tags("ENV-FLAVOR-$flavor") unless check_var('FLAVOR', $flavor);
    }
    unregister_needle_tags('ENV-FLAVOR-JeOS-for-kvm') unless is_jeos;
    # unregister christmas needles unless it is December where they should
    # appear. Unused needles should be disregarded by admin delete then
    unregister_needle_tags('CHRISTMAS') unless get_var('WINTER_IS_THERE');
}

# we need some special handling for the openSUSE winter needles
my @time = localtime();
set_var('WINTER_IS_THERE', 1) if ($time[4] == 11 || $time[4] == 0);

testapi::set_distribution(DistributionProvider->provide());

# Set failures
$testapi::distri->set_expected_serial_failures(create_list_of_serial_failures());
$testapi::distri->set_expected_autoinst_failures(create_list_of_autoinst_failures());

unless (get_var('DESKTOP')) {
    set_var('DESKTOP', check_var('VIDEOMODE', 'text') ? 'textmode' : 'kde');
    set_var('DESKTOP_DEFAULTED', 1);    # consumed by wait_boot_past_bootloader
}
# See https://github.com/agama-project/agama/issues/2143
# Autologin is not possible in agama as of now
my $has_autologin = (get_var('ZDUP', 0) && get_var('HDD_1', '') =~ /15\.\d/);
if ((is_leap("16.0+") || is_agama) && !$has_autologin) {
    set_var("NOAUTOLOGIN", 1);
}

# Preserve YaST in upgrades originating from openSUSE Leap 42.x or 15.x
my $origin = get_var('HDD_1', '') . get_var('HDDVERSION', '') . get_var('ORIGINAL_VERSION', '');
if (is_upgrade && $origin =~ /(?:15|42)\.\d/ && !is_leap('16+')) {
    set_var('HAS_YAST', 1) unless defined get_var('HAS_YAST');
}

if (check_var('DESKTOP', 'minimalx')) {
    set_var("NOAUTOLOGIN", 1);
    # lightdm is the default DM for Tumbleweed and Leap 15.0 per boo#1081760
    if (is_leap('<15.0')) {
        set_var("XDMUSED", 1);
        set_var('DM_NEEDS_USERNAME', 1);
    }
    # Set patterns for the new system role flow, as we need to select patterns, similarly to SLE12
    if (is_using_system_role && !get_var('PATTERNS')) {
        set_var('PATTERNS', 'default,minimalx');
    }
}

if (is_using_system_role && check_var('DESKTOP', 'lxde') && !get_var('PATTERNS')) {
    set_var('PATTERNS', 'default,lxde');
}

if (is_using_system_role && check_var('DESKTOP', 'xfce') && !get_var('PATTERNS')) {
    set_var('PATTERNS', 'default,xfce');
}

# openSUSE specific variables
set_var('LEAP', '1') if is_leap;
set_var("WALLPAPER", '/usr/share/wallpapers/openSUSEdefault/contents/images/1280x1024.jpg');

# set KDE and GNOME, ...
set_var(uc(get_var('DESKTOP')), 1);

# now Plasma 5 is default KDE desktop
# openSUSE version less than or equal to 13.2 have to set KDE4 variable as 1
if (check_var('DESKTOP', 'kde') && !get_var('KDE4')) {
    set_var("PLASMA5", 1);
}

set_var('ZDUP', 1) if get_var('ZDUP_IN_X');

if (is_updates_test_repo && !get_var('ZYPPER_ADD_REPOS')) {
    my $repos = map_incidents_to_repo({OS => get_required_var('OS_TEST_ISSUES')}, {OS => get_required_var('OS_TEST_TEMPLATE')});
    set_var('ZYPPER_ADD_REPOS', $repos);
    # these are not using default gpg keys
    set_var('ZYPPER_ADD_REPO_PREFIX', 'untrusted');
}

if (get_var("WITH_UPDATE_REPO")
    || get_var("WITH_MAIN_REPO")
    || get_var("WITH_DEBUG_REPO")
    || get_var("WITH_SOURCE_REPO")
    || get_var("WITH_UNTESTED_REPO"))
{
    set_var('HAVE_ADDON_REPOS', 1);
}

$needle::cleanuphandler = \&cleanup_needles;

# dump other important ENV:
logcurrentenv(
    qw(ADDONURL BTRFS DESKTOP LIVETEST LVM
      MOZILLATEST NOINSTALL UPGRADE USBBOOT ZDUP
      ZDUPREPOS DISTRI NOAUTOLOGIN QEMUCPU QEMUCPUS RAIDLEVEL
      ENCRYPT INSTLANG QEMUVGA DOCRUN UEFI DVD GNOME KDE ISO ISO_MAXSIZE
      LIVECD NETBOOT NOIMAGES SPLITUSR VIDEOMODE)
);

if (load_yaml_schedule) {
    if (YuiRestClient::is_libyui_rest_api) {
        YuiRestClient::set_libyui_backend_vars;
        YuiRestClient::init_logger;
    }
    return 1;
}

return load_wicked_create_hdd if (get_var('WICKED_CREATE_HDD'));

sub have_addn_repos {
    return !get_var("NET") && !get_var("EVERGREEN") && get_var("SUSEMIRROR") && !is_staging();
}

sub load_consoletests_minimal {
    return unless (is_staging() && get_var('UEFI') || is_gnome_next || is_krypton_argon);
    # Stagings should test yast2-bootloader in miniuefi at least but not all
    loadtest "console/prepare_test_data";
    loadtest "console/consoletest_setup";
    loadtest "console/textinfo";
    loadtest "console/hostname";
    if (!get_var("LIVETEST") && has_yast) {
        loadtest "console/yast2_bootloader";
    }
    loadtest "console/consoletest_finish";
}

sub load_otherDE_tests {
    if (get_var("DE_PATTERN")) {
        my $de = get_var("DE_PATTERN");
        loadtest "console/system_prepare";
        loadtest "console/consoletest_setup";
        loadtest "console/hostname";
        loadtest "console/install_otherDE_pattern";
        loadtest "console/consoletest_finish";
        loadtest "x11/${de}_reconfigure_openqa";
        loadtest "x11/reboot_icewm";
        loadtest "installation/opensuse_welcome" if opensuse_welcome_applicable($de);
        # here comes the actual desktop specific test
        if ($de =~ /^awesome$/) { load_awesome_tests(); }
        if ($de =~ /^enlightenment$/) { load_enlightenment_tests(); }
        if ($de =~ /^mate$/) { load_mate_tests(); }
        if ($de =~ /^lxqt$/) { load_lxqt_tests(); }
        load_shutdown_tests;
        return 1;
    }
    return 0;
}

sub load_awesome_tests {
    loadtest "x11/awesome_menu";
    loadtest "x11/awesome_xterm";
}

sub load_enlightenment_tests {
    loadtest "x11/enlightenment_first_start";
    loadtest "x11/terminology";
}

sub load_lxqt_tests {
}

sub load_mate_tests {
    loadtest "x11/mate_terminal";
}

sub install_online_updates {
    return 0 unless get_var('INSTALL_ONLINE_UPDATES');

    my @tests = qw(
      console/zypper_disable_deltarpm
      console/zypper_add_repos
      update/zypper_up
      console/console_reboot
    );

    for my $test (@tests) {
        loadtest "$test";
    }
    load_shutdown_tests;

    return 1;
}

sub load_qam_install_tests {
    return 0 unless get_var('INSTALL_PACKAGES');
    loadtest "console/system_prepare";
    loadtest "console/prepare_test_data";
    loadtest 'console/consoletest_setup';
    loadtest 'console/import_gpg_keys';
    loadtest 'update/zypper_up';
    loadtest 'console/install_packages';
    loadtest 'console/zypper_add_repos';
    loadtest 'console/qam_zypper_patch';
    loadtest 'console/qam_verify_package_install';

    return 1;
}

sub load_slenkins_tests {
    if (get_var("SLENKINS_CONTROL")) {
        unless (get_var("SUPPORT_SERVER")) {
            loadtest "slenkins/login";
            loadtest "slenkins/slenkins_control_network";
        }
        loadtest "slenkins/slenkins_control";
        return 1;
    }
    elsif (get_var("SLENKINS_NODE")) {
        loadtest "slenkins/login";
        loadtest "slenkins/slenkins_node";
        return 1;
    }
    return 0;
}

sub prepare_target {
    if (get_var("BOOT_HDD_IMAGE")) {
        boot_hdd_image;
    }
    else {
        load_boot_tests();
        load_inst_tests();
        load_reboot_tests();
    }
}

sub load_default_tests {
    if (is_agama) {
        # With INST_AUTO the installer boots itself, see load_agama_installation_tests
        load_boot_tests() unless get_var('INST_AUTO');
        load_agama_installation_tests();
    }
    else {
        load_boot_tests();
        load_inst_tests();
    }
    return 1 if get_var('EXIT_AFTER_START_INSTALL');
    load_reboot_tests();
}

# load the tests in the right order
if (is_jeos) {
    load_jeos_tests();
}

if (is_kernel_test()) {
    load_kernel_tests();
}
elsif (is_container_test) {
    load_container_tests();
}
elsif (get_var('NFV')) {
    load_nfv_tests();
}
elsif (get_var("PYNFS") || get_var("CTHON04")) {
    loadtest "boot/boot_to_desktop";
    load_nfs_tests;
}
elsif (get_var("REGRESSION")) {
    load_common_x11;
}
elsif (is_memtest) {
    if (!get_var("OFW")) {    #no memtest on PPC
        load_svirt_vm_setup_tests;
        loadtest "installation/memtest";
    }
}
elsif (is_rescuesystem) {
    loadtest "installation/rescuesystem";
    loadtest "installation/rescuesystem_validate_131";
}
elsif (get_var("SUPPORT_SERVER")) {
    loadtest "support_server/boot";
    loadtest "support_server/login";
    loadtest "support_server/setup";
    loadtest "support_server/meddle_multipaths" if (get_var("SUPPORT_SERVER_TEST_INSTDISK_MULTIPATH"));
    loadtest "support_server/custom_pxeboot" if (get_var("SUPPORT_SERVER_PXE_CUSTOMKERNEL"));
    loadtest "support_server/flaky_mp_iscsi" if (get_var("ISCSI_MULTIPATH_FLAKY"));
    unless (load_slenkins_tests()) {    # either run the slenkins control node or just wait for connections
        loadtest "support_server/wait_children";
    }
}
elsif (ssh_key_import) {
    load_ssh_key_import_tests;
}
elsif (get_var("ISO_IN_EXTERNAL_DRIVE")) {
    load_iso_in_external_tests();
    load_inst_tests();
    load_reboot_tests();
}
elsif (get_var('CPU_BUGS')) {
    load_mitigation_tests;
}
elsif (get_var('SECURITY_TEST')) {
    prepare_target();
    load_security_tests();
}
elsif (get_var('XFSTESTS')) {
    # Bisecting a kernel regression means running one and the same xfstests
    # image against many kernel builds, so the kernel has to be replaced
    # before the tests start. Same order as products/sle/main.pm:
    # update_kernel boots the image on its own and reboots at the end without
    # waiting for that boot, so the regular boot has to follow it.
    if (get_var('XFSTESTS_AUTO_BISECT')) {
        get_required_var('KOTD_REPO');
        get_required_var('BOOT_HDD_IMAGE');
        loadtest 'kernel/update_kernel';
    }
    prepare_target();
    if (check_var('XFSTESTS', 'installation')) {
        loadtest 'xfstests/install';
        unless (get_var('NO_KDUMP')) {
            loadtest 'xfstests/enable_kdump';
        }
        loadtest 'shutdown/shutdown';
    }
    else {
        loadtest 'xfstests/partition';
        loadtest 'xfstests/run';
    }
}
else {
    if (get_var("LIVETEST") || get_var('LIVE_INSTALLATION') || get_var('LIVE_UPGRADE')) {
        if (get_var('PATCH_BEFORE_MIGRATION')) {
            boot_hdd_image;
            loadtest 'migration/patch_and_reboot_system';
            loadtest 'migration/reboot_to_upgrade';
        }
        load_boot_tests();
        loadtest "installation/finish_desktop";
        # Not available on the TW aarch64 kde live (poo#157174).
        # Can't be part of opensuse_welcome_applicable because it's present after
        # live installation.
        unless (check_var('FLAVOR', 'KDE-Live') && is_tumbleweed && is_aarch64) {
            loadtest "installation/opensuse_welcome" if opensuse_welcome_applicable;
        }
        if (get_var('LIVE_INSTALLATION') || get_var('LIVE_UPGRADE')) {
            loadtest "installation/live_installation";
            load_inst_tests();
            load_reboot_tests();
            return 1;
        }
    }
    elsif (get_var("AUTOYAST")) {
        loadtest 'autoyast/prepare_profile';
        load_boot_tests();
        load_autoyast_tests();
        load_reboot_tests();
    }
    elsif (installzdupstep_is_applicable()) {
        if (is_upgrade && get_var('PATCH_BEFORE_MIGRATION')) {
            boot_hdd_image;
            loadtest 'migration/patch_and_reboot_system';
            loadtest 'migration/reboot_to_upgrade' unless get_var('OPENSUSE_MIGRATION_TOOL');
        }
        load_zdup_tests();
    }
    elsif (get_var("BOOT_HDD_IMAGE")) {
        boot_hdd_image;
        if (is_upgrade && get_var('PATCH_BEFORE_MIGRATION')) {
            loadtest 'migration/patch_and_reboot_system';
            loadtest 'migration/reboot_to_upgrade';
            load_boot_tests();
            load_inst_tests();
            load_reboot_tests();
        }
        if (get_var("ISCSI_SERVER")) {
            set_var('INSTALLONLY', 1);
            loadtest "iscsi/iscsi_server";
        }
        if (get_var("ISCSI_CLIENT")) {
            set_var('INSTALLONLY', 1);
            loadtest "iscsi/iscsi_client";
        }
        if (get_var("REMOTE_CONTROLLER")) {
            loadtest "remote/remote_controller";
            load_inst_tests();
        }
    }
    elsif (get_var("REMOTE_TARGET")) {
        load_boot_tests();
        loadtest "remote/remote_target";
        load_reboot_tests();
    }
    else {
        return 1 if load_default_tests;
    }

    if (is_systemd_test()) {
        load_upstream_systemd_tests();
    }

    unless (install_online_updates()
        || load_qam_install_tests()
        || load_extra_tests()
        || load_virtualization_tests()
        || load_otherDE_tests()
        || load_slenkins_tests()
        || is_systemd_test())
    {
        loadtest "console/system_prepare";
        loadtest "x11/disable_screensaver" if (check_var('FLAVOR', 'NET') && check_var('UPGRADE', '1') && check_var('ORIGINAL_VERSION', '15.0'));
        load_system_update_tests();
        load_rescuecd_tests();
        if (consolestep_is_applicable) {
            load_consoletests();
        }
        elsif (is_staging() && get_var('UEFI') || is_gnome_next || is_krypton_argon) {
            load_consoletests_minimal();
        }
        load_x11tests();
        if (get_var('ROLLBACK_AFTER_MIGRATION') && (snapper_is_applicable())) {
            load_rollback_tests();
        }
    }
}

load_common_opensuse_sle_tests;

1;
