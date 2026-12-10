# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Summary: Verify that the signed kernel is using the expected key length
#
# Maintainer: QE Security <none@suse.de>

use Mojo::Base 'opensusebasetest';
use testapi;
use utils;
use serial_terminal 'select_serial_terminal';
use version_utils 'is_transactional';
use package_utils 'install_package';

sub run {
    my ($self) = shift;
    select_serial_terminal;
    # Full flavors have disabled default DVD repo
    zypper_call("mr -e 1") if (check_var('FLAVOR', 'Full') || (check_var('FLAVOR', 'Full-Immutable')));
    my $packages = 'go';
    $packages .= ' curl' if is_transactional();
    install_package($packages, trup_reboot => 1);
    # download and compile the go program to check the key length
    # upstream project: https://github.com/ilmanzo/autograph-pls
    # to update: $ curl -O --output-dir data/security/secureboot https://raw.githubusercontent.com/ilmanzo/autograph-pls/main/parsesign.go
    assert_script_run 'curl -O ' . data_url('security/secureboot/parsesign.go');
    assert_script_run('go build parsesign.go');
    record_info '/boot/ directory:', script_output('ls -l /boot/');
    my $kver = script_output('uname -r');
    $self->{image_name} = get_boot_image_name($kver);
    record_info 'Current kernel image and cmdline:', $self->{image_name} . ' ' . script_output 'cat /proc/cmdline';
    # systemd-boot boots a copy of the kernel stored in the ESP, make sure it is the validated image
    if (script_run("test -d /boot/sles/$kver") == 0) {
        my %sums;
        $sums{(split)[0]}++ for split /\n/, script_output("sha256sum $self->{image_name} /boot/sles/$kver/linux-*");
        die "Kernel in the ESP differs from $self->{image_name}" if keys %sums != 1;
    }
    my $expected_keylength = get_expected_keylength();
    validate_script_output('./parsesign ' . $self->{image_name}, sub { /Key size calculation: $expected_keylength bits/ });
    assert_script_run 'rm parsesign parsesign.go';    # cleanup
}

sub get_boot_image_name {
    my $kver = shift;
    my $arch = get_required_var('ARCH');
    # SLE 16.2 with systemd-boot has no unversioned link in /boot, only the versioned file
    my %kernel_paths = (
        s390x => "/boot/image-$kver",
        aarch64 => "/boot/Image-$kver",
        x86_64 => "/boot/vmlinuz-$kver",
        ppc64le => '/boot/vmlinux',
    );
    return $kernel_paths{$arch} if exists $kernel_paths{$arch};
    die "Unsupported architecture: $arch";
}

# on x86_64 and aarch64 we expect 2048 bits keys
# for s390x and ppc64le we expect 4096 bits keys (except for kernel staging builds)
sub get_expected_keylength {
    return '2048' unless get_required_var('ARCH') =~ /s390x|ppc64le/;
    return '(2048|4096)' if get_var('STAGING');
    return '4096';
}

sub post_fail_hook {
    my ($self) = shift;
    upload_logs $self->{image_name} if defined $self->{image_name};
    $self->SUPER::post_fail_hook;
}


1;
