# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
# Summary: Size constants as in include/linux/sizes.h of the kernel.
# Maintainer: Kernel QE <kernel-qa@suse.de>

package Kernel::sizes;

use base Exporter;
use Exporter;

use strict;
use warnings;
# SZ_4G and up do not fit in 32 bits
no warnings 'portable';

=head1 SYNOPSIS

 use Kernel::sizes qw(SZ_4K SZ_1G);

 die "$dev is smaller than 1 GiB" if get_block_dev_size($dev) < SZ_1G;

Size constants with the same names and values as in include/linux/sizes.h
of the kernel. Use them instead of expressions like C<1 << 30>.

=cut

use constant {
    SZ_1 => 0x00000001,
    SZ_2 => 0x00000002,
    SZ_4 => 0x00000004,
    SZ_8 => 0x00000008,
    SZ_16 => 0x00000010,
    SZ_32 => 0x00000020,
    SZ_64 => 0x00000040,
    SZ_128 => 0x00000080,
    SZ_256 => 0x00000100,
    SZ_512 => 0x00000200,

    SZ_1K => 0x00000400,
    SZ_2K => 0x00000800,
    SZ_4K => 0x00001000,
    SZ_8K => 0x00002000,
    SZ_16K => 0x00004000,
    SZ_32K => 0x00008000,
    SZ_64K => 0x00010000,
    SZ_128K => 0x00020000,
    SZ_256K => 0x00040000,
    SZ_512K => 0x00080000,

    SZ_1M => 0x00100000,
    SZ_2M => 0x00200000,
    SZ_4M => 0x00400000,
    SZ_8M => 0x00800000,
    SZ_16M => 0x01000000,
    SZ_32M => 0x02000000,
    SZ_64M => 0x04000000,
    SZ_128M => 0x08000000,
    SZ_256M => 0x10000000,
    SZ_512M => 0x20000000,

    SZ_1G => 0x40000000,
    SZ_2G => 0x80000000,
    SZ_4G => 0x100000000,
    SZ_8G => 0x200000000,
    SZ_16G => 0x400000000,
    SZ_32G => 0x800000000,
    SZ_64G => 0x1000000000,
};

our @EXPORT_OK = qw(
  SZ_1 SZ_2 SZ_4 SZ_8 SZ_16 SZ_32 SZ_64 SZ_128 SZ_256 SZ_512
  SZ_1K SZ_2K SZ_4K SZ_8K SZ_16K SZ_32K SZ_64K SZ_128K SZ_256K SZ_512K
  SZ_1M SZ_2M SZ_4M SZ_8M SZ_16M SZ_32M SZ_64M SZ_128M SZ_256M SZ_512M
  SZ_1G SZ_2G SZ_4G SZ_8G SZ_16G SZ_32G SZ_64G
);

1;
