# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Unit tests for accepting an already booted SUT in wait_grub and handle_grub
# Maintainer: Oliver Kurz <okurz@suse.de>

use strict;
use warnings;
use Test::More;
use Test::MockModule;
use testapi qw(set_var);

use opensusebasetest;

my @asserted_tags;
my $matched_tag;
my $grub_selected;

my $mock = Test::MockModule->new('opensusebasetest');
$mock->redefine(
    assert_screen => sub {
        my ($tags) = @_;
        @asserted_tags = ref $tags ? @$tags : ($tags);
        return $matched_tag;
    },
    match_has_tag => sub {
        my ($tag) = @_;
        return defined $matched_tag && $matched_tag eq $tag;
    },
    grub_select => sub { $grub_selected = 1 },
    send_key => sub { 1 },
    send_key_until_needlematch => sub { 1 },
);

set_var('BOOTLOADER', 'grub2');
set_var('MACHINE', '64bit');
set_var('VERSION', 'Tumbleweed');
set_var('USE_SUPPORT_SERVER', undef);

sub prepare {
    my ($desktop, $matched) = @_;
    set_var('DESKTOP', $desktop);
    @asserted_tags = ();
    $matched_tag = $matched;
    $grub_selected = 0;
    return opensusebasetest->new;
}

sub login_tags_asserted {
    return scalar(grep { $_ eq 'linux-login' || $_ eq 'displaymanager' } @asserted_tags);
}

my @wait_grub_cases = (
    {
        desc => 'default call asserts only the bootloader menu',
        desktop => 'gnome',
        args => {},
        matched => 'grub2',
        booted => 0,
        login_tags => 0,
    },
    {
        desc => 'textmode SUT at linux-login is accepted as booted',
        desktop => 'textmode',
        args => {accept_already_booted => 1},
        matched => 'linux-login',
        booted => 1,
        login_tags => 2,
    },
    {
        desc => 'KDE SUT at displaymanager is accepted as booted',
        desktop => 'kde',
        args => {accept_already_booted => 1},
        matched => 'displaymanager',
        booted => 1,
        login_tags => 2,
    },
    {
        desc => 'Xfce SUT at displaymanager is accepted as booted',
        desktop => 'xfce',
        args => {accept_already_booted => 1},
        matched => 'displaymanager',
        booted => 1,
        login_tags => 2,
    },
    {
        desc => 'accept_already_booted still waits for GRUB interaction on grub2',
        desktop => 'gnome',
        args => {accept_already_booted => 1},
        matched => 'grub2',
        booted => 0,
        login_tags => 2,
    },
    {
        desc => 'in_grub without accept_already_booted does not accept a login prompt',
        desktop => 'kde',
        args => {in_grub => 1},
        matched => 'displaymanager',
        booted => 0,
        login_tags => 0,
    },
);

for my $case (@wait_grub_cases) {
    subtest $case->{desc} => sub {
        my $basetest = prepare($case->{desktop}, $case->{matched});
        my $ret = $basetest->wait_grub(%{$case->{args}});
        is($ret, $case->{booted}, 'wait_grub reports whether the SUT was already booted');
        is(login_tags_asserted(), $case->{login_tags}, 'expected number of login screens was asserted');
    };
}

my @handle_grub_cases = (
    {
        desc => 'handle_grub selects the GRUB entry when the SUT is at the bootloader',
        desktop => 'gnome',
        args => {accept_already_booted => 1},
        matched => 'grub2',
        grub_selected => 1,
    },
    {
        desc => 'handle_grub returns without GRUB interaction when the SUT is already booted',
        desktop => 'kde',
        args => {accept_already_booted => 1},
        matched => 'displaymanager',
        grub_selected => 0,
    },
);

for my $case (@handle_grub_cases) {
    subtest $case->{desc} => sub {
        my $basetest = prepare($case->{desktop}, $case->{matched});
        $basetest->handle_grub(%{$case->{args}});
        is($grub_selected, $case->{grub_selected}, 'GRUB entry selection matches the boot state');
    };
}

my @wait_boot_cases = (
    {
        desc => 'wait_boot passes accept_already_booted to the GRUB2 path',
        bootloader => 'grub2',
        args => {accept_already_booted => 1},
        expected => 1,
    },
    {
        desc => 'wait_boot passes accept_already_booted to the GRUB2 BLS path',
        bootloader => 'grub2-bls',
        args => {accept_already_booted => 1},
        expected => 1,
    },
    {
        desc => 'wait_boot defaults accept_already_booted to 0',
        bootloader => 'grub2',
        args => {},
        expected => 0,
    },
);

for my $case (@wait_boot_cases) {
    subtest $case->{desc} => sub {
        my @handle_grub_args;
        my $boot_mock = Test::MockModule->new('opensusebasetest');
        $boot_mock->redefine(
            handle_grub => sub { my ($self, %args) = @_; push @handle_grub_args, {%args} },
            is_pvm => 0,
            is_pvm_hmc => 0,
            is_ipmi => 0,
            is_hyperv => 0,
            reset_consoles => 1,
            reconnect_s390 => 0,
            reconnect_xen => 1,
            uses_qa_net_hardware => 0,
            need_unlock_after_bootloader => 0,
            wait_boot_past_bootloader => 1,
        );
        my $basetest = prepare($case->{desktop}, $case->{matched});
        set_var('BOOTLOADER', $case->{bootloader});
        $basetest->wait_boot(%{$case->{args}});
        is(scalar @handle_grub_args, 1, 'handle_grub is called once');
        is($handle_grub_args[0]{accept_already_booted}, $case->{expected}, 'accept_already_booted is passed through');
        set_var('BOOTLOADER', 'grub2');
    };
}

done_testing();
