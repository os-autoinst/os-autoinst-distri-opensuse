# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Disable Secure Boot for kernel build jobs
# Maintainer: QE-Virtualization <qe-virt@suse.de>

use Mojo::Base 'opensusebasetest';
use testapi;
use Utils::Backends qw(is_qemu);
use bootloader_setup qw(tianocore_disable_secureboot);
use utils qw(is_uefi_boot);
use version_utils qw(is_bootloader_grub2);

sub run {
    my ($self) = @_;
    my $kernel_build = get_var('BUILD', '') =~ /kernel/i;

    unless ($kernel_build || get_var('DISABLE_SECUREBOOT')) {
        record_info('Secure Boot', 'Not disabling: BUILD does not identify a kernel build');
        return;
    }

    die 'Disabling Secure Boot for kernel builds requires UEFI with QEMU'
      unless is_uefi_boot && is_qemu;

    my $secure_boot_disabled = get_var('UEFI_PFLASH_VARS', '') =~ /nosb/i
      || check_var('UEFI_PFLASH_SECURE_BOOT', '0');
    if ($secure_boot_disabled) {
        set_var('DISABLE_SECUREBOOT', 1);
        record_info('Secure Boot', 'Already disabled by firmware configuration');
        return;
    }

    die 'Tianocore Secure Boot setup requires the GRUB2 bootloader'
      unless is_bootloader_grub2;

    record_info('Secure Boot', 'Disabling for kernel build ' . get_var('BUILD', ''));
    $self->wait_grub;
    $self->tianocore_disable_secureboot;
    set_var('DISABLE_SECUREBOOT', 1);
}

sub test_flags {
    return {fatal => 1};
}

1;
