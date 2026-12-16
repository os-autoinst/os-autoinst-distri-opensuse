# PREPARE TRANSACTIONAL SERVER MODULE
#
# Copyright 2022 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: This module do preparation work for virtual machine installation on
# transactional server, including extensions registration, packages installation,
# services toggle and other operations that are pertinent to transactonal server
# only or which need to to performed by leveraging transactional-update command.
#
# Maintainer: Wayne Chen <wchen@suse.com> qe-virt@suse.de
package prepare_transactional_server;

use Mojo::Base 'opensusebasetest';
use testapi;
use transactional;
use utils;
use version_utils;
use Utils::Systemd;
use Utils::Backends qw(get_serial_console);
use ipmi_backend_utils;
use virt_autotest::utils;
use virt_autotest::virtual_network_utils;

sub run {
    my $self = shift;

    $self->prepare_in_trup_shell;
    $self->prepare_on_active_system;
}

sub prepare_in_trup_shell {
    my $self = shift;

    transactional::enter_trup_shell(global_options => '--drop-if-no-change');
    my $esp_path = transactional::prepare_esp_partition;
    $self->prepare_extensions;
    $self->prepare_packages;
    $self->prepare_bootloader;
    transactional::restore_esp_partition(esp_path => $esp_path);
    transactional::exit_trup_shell_and_reboot();
}

sub prepare_on_active_system {
    my $self = shift;

    show_all_disks;
    double_check_xen_role if (is_xen_host and is_sle('>=16.1') and is_disk_image);
    check_kvm_modules if (is_kvm_host and is_sle('>=16.1') and is_disk_image);
    $self->prepare_services;
    $self->prepare_networks;
}

sub prepare_extensions {
    my $self = shift;

    virt_autotest::utils::subscribe_extensions_and_modules;
}

sub prepare_packages {
    my $self = shift;

    # install additional packages from product repositories
    install_product_software;
    # install auxiliary packages from additional repositories to facilitate automation, for example screen and etc.
    $self->install_additional_pkgs;
}

sub install_additional_pkgs {
    my $self = shift;

    # install auxiliary packages from additional repositories to facilitate automation, for example screen and etc.
    install_extra_packages;
}

sub prepare_bootloader {
    my $self = shift;

    my $serialconsole = get_serial_console();
    if (is_uefi_boot) {
        # System using systemd-boot bootloader does not have default grub and even
        # a corresponding one, so 'grub_to_change => 2' means it will not go into
        # anything with default grub operation associated.
        my $grub_to_change = (is_systemd_boot ? 2 : 3);
        ipmi_backend_utils::set_grub_terminal_and_timeout(grub_to_change => $grub_to_change, terminals => "gfxterm console", timeout => 30);
    }
    else {
        ipmi_backend_utils::set_grub_terminal_and_timeout(terminals => "console serial", timeout => 30);
    }
    ipmi_backend_utils::add_kernel_options(kernel_opts => "console=tty console=$serialconsole,115200");
}

sub prepare_services {
    my $self = shift;

    #Disable rebootmgr service to prevent scheduled maitenance reboot.
    disable_and_stop_service('rebootmgr.service');
    systemctl('status rebootmgr.service', ignore_failure => 1);
}

sub prepare_networks {
    my $self = shift;

    # Skip br0 bridge creation if SKIP_HOST_BRIDGE_SETUP is set
    get_var('SKIP_HOST_BRIDGE_SETUP') ? record_info("Host bridge br0 creating skipped") : virt_autotest::virtual_network_utils::create_host_bridge_nm;
}

sub test_flags {
    return {fatal => 1};
}

1;
