# Copyright 2025 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

# Summary: Boot the system with encrypted partitions.
# Maintainer: QE Installation and Migration (QE Iam) <none@suse.de>

use Mojo::Base 'opensusebasetest';
use testapi;
use version_utils 'is_bootloader_sdboot';

sub run {
    my $enter_passphrase_for_root = $testapi::distri->get_enter_passphrase_for_root();
    my $enter_passphrase_for_swap = $testapi::distri->get_enter_passphrase_for_swap();
    my $enter_passphrase_for_home = $testapi::distri->get_enter_passphrase_for_home();
    my $boot_menu = is_bootloader_sdboot()
      ? $testapi::distri->get_systemd_boot_menu_installed_system()
      : $testapi::distri->get_grub_menu_installed_system();
    my $encrypted = get_var('ENCRYPTED_PARTITIONS') // '';

    # GRUB unlocks encrypted root BEFORE showing the menu
    if (!is_bootloader_sdboot() && $encrypted =~ /root/) {
        $enter_passphrase_for_root->expect_is_shown();
        $enter_passphrase_for_root->enter();
    }

    $boot_menu->expect_is_shown();
    $boot_menu->select_first_entry();

    # When systemd-boot, unlocking root caches the passphrase in the kernel
    # keyring and unlocks swap automatically if they share the same passphrase.
    if (is_bootloader_sdboot() && $encrypted =~ /root/) {
        $enter_passphrase_for_root->expect_is_shown();
        $enter_passphrase_for_root->enter();
    }
    elsif ($encrypted =~ /swap/) {
        $enter_passphrase_for_swap->expect_is_shown();
        $enter_passphrase_for_swap->enter();
    }

    if ($encrypted =~ /home/) {
        $enter_passphrase_for_home->expect_is_shown();
        $enter_passphrase_for_home->enter();
    }
}

sub test_flags {
    return {fatal => 1};
}

1;
