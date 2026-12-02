# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Disable Secure Boot on request or for kernel builds without the staging certificate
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
    my $disable_requested = get_var('DISABLE_SECUREBOOT');

    unless ($kernel_build || $disable_requested) {
        record_info('Secure Boot', 'Not disabling: BUILD does not identify a kernel build');
        return;
    }

    unless (is_uefi_boot && is_qemu) {
        record_info('Secure Boot', 'Not disabling: requires UEFI with QEMU');
        return;
    }

    my $secure_boot_disabled = get_var('UEFI_PFLASH_VARS', '') =~ /nosb/i
      || check_var('UEFI_PFLASH_SECURE_BOOT', '0');
    if ($secure_boot_disabled) {
        set_var('DISABLE_SECUREBOOT', 1);
        record_info('Secure Boot', 'Already disabled by firmware configuration');
        return;
    }

    if (!$disable_requested && check_var('UEFI_PFLASH_SECURE_BOOT', '1')
        && grep { $_ eq 'suse-unsupported.crt' } @{get_var_array('UEFI_PFLASH_CERTS')}) {
        record_info('Secure Boot', 'Keeping enabled: suse-unsupported.crt configured');
        return;
    }

    unless (is_bootloader_grub2) {
        record_info('Secure Boot', 'Not disabling: Tianocore setup requires GRUB2');
        return;
    }

    record_info('Secure Boot', $disable_requested ? 'Disabling by explicit request' : 'Disabling for kernel build ' . get_var('BUILD', ''));
    $self->wait_grub;
    $self->tianocore_disable_secureboot;
    set_var('DISABLE_SECUREBOOT', 1);
}

sub test_flags {
    return {fatal => 1};
}

1;
