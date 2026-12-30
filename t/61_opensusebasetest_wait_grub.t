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

$mock->unmock('wait_boot_past_bootloader');

my @boot_console_cases = (
    {
        desc => 'defaulted DESKTOP with opt-in accepts a text console',
        defaulted => 1,
        hdd => 1,
        opt_in => 1,
        nologin => 0,
        login_tag => 1,
        logins => 0,
    },
    {
        desc => 'caller-provided DESKTOP with opt-in keeps waiting for the desktop',
        defaulted => 0,
        hdd => 1,
        opt_in => 1,
        nologin => 0,
        login_tag => 0,
        logins => 0,
    },
    {
        desc => 'defaulted DESKTOP without opt-in keeps waiting for the desktop',
        defaulted => 1,
        hdd => 1,
        opt_in => 0,
        nologin => 0,
        login_tag => 0,
        logins => 0,
    },
    {
        desc => 'defaulted DESKTOP with opt-in accepts a text console instead of the display manager',
        defaulted => 1,
        hdd => 1,
        opt_in => 1,
        nologin => 1,
        login_tag => 1,
        logins => 0,
    },
    {
        desc => 'defaulted DESKTOP without opt-in waits for the display manager',
        defaulted => 1,
        hdd => 1,
        opt_in => 0,
        nologin => 1,
        login_tag => 0,
        logins => 1,
    },
    {
        desc => 'defaulted DESKTOP with opt-in but without an image waits for the display manager',
        defaulted => 1,
        hdd => 0,
        opt_in => 1,
        nologin => 1,
        login_tag => 0,
        logins => 1,
    },
);

for my $case (@boot_console_cases) {
    subtest $case->{desc} => sub {
        my @asserted;
        my $login_calls = 0;
        $mock->redefine(
            check_screen => 0,
            assert_screen => sub { my ($tags) = @_; push @asserted, [ref $tags ? @$tags : ($tags)] },
            match_has_tag => sub { my ($tag) = @_; grep { $_ eq $tag } @{$asserted[-1] // []} },
            handle_emergency_if_needed => 1,
            handle_login => sub { $login_calls++ },
            record_info => 1,
            record_soft_failure => 1,
            mouse_hide => 1,
            is_ipmi => 0,
            opensuse_welcome_applicable => 0,
        );
        set_var('HDD_1', $case->{hdd} ? 'image.qcow2' : undef);
        set_var('DESKTOP_DEFAULTED', $case->{defaulted} ? 1 : undef);
        set_var('DESKTOP_ALLOW_TEXT_CONSOLE', $case->{opt_in} ? 1 : undef);
        set_var('NOAUTOLOGIN', $case->{nologin} ? 1 : undef);
        my $basetest = prepare('kde', undef);
        $basetest->wait_boot_past_bootloader(ready_time => 1);
        is(scalar(grep { $_ eq 'linux-login' } @{$asserted[0] // []}), $case->{login_tag},
            'the first assert_screen call asks for linux-login as expected');
        is($login_calls, $case->{logins}, 'the expected number of logins was attempted');
        set_var('HDD_1', undef);
        set_var('DESKTOP_DEFAULTED', undef);
        set_var('DESKTOP_ALLOW_TEXT_CONSOLE', undef);
        set_var('NOAUTOLOGIN', undef);
    };
}

done_testing();
