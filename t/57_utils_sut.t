# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use Test::Exception;
use Utils::SUT qw(bring_link_up bring_link_down);
use Utils::Backends qw(is_qemu);
use testapi qw(set_var check_var);

my $netdev = 'qanet0';
my @switch_calls;
my $sut_mock = Test::MockModule->new('Utils::SUT');
$sut_mock->redefine(
    switch_network => sub {
        my (%args) = @_;
        die 'not implemented for class' if !is_qemu;
        die 'No network qanet0 device found' if $netdev ne 'qanet0';
        push @switch_calls, $args{network_enabled};
        return 1;
    }
);

sub reset_state {
    my (%args) = @_;
    $netdev = $args{netdev} // 'qanet0';
    @switch_calls = ();
    set_var('BACKEND', $args{backend} // 'qemu');
    set_var('_NIC_LINK_IS_DOWN', $args{link_down});
}

subtest 'error handling when switch_network fails' => sub {
    my @error_cases = (
        {
            name => 'backend not supported',
            backend => 's390x',
            netdev => 'qanet0',
            want => qr/not implemented for class/,
        },
        {
            name => 'no net device',
            backend => 'qemu',
            netdev => 'qanet1',
            want => qr/qanet0/,
        },
    );

    for my $case (@error_cases) {
        reset_state(backend => $case->{backend}, netdev => $case->{netdev});
        ok !bring_link_up(), "$case->{name}: bring_link_up is a no-op when link was not brought down";
        throws_ok { bring_link_down() } $case->{want}, "$case->{name}: bring_link_down throws";
        ok !check_var('_NIC_LINK_IS_DOWN', 1), "$case->{name}: state stays unchanged after bring_link_down failure";

        reset_state(backend => $case->{backend}, netdev => $case->{netdev}, link_down => 1);
        throws_ok { bring_link_up() } $case->{want}, "$case->{name}: bring_link_up throws when link is marked down";
        ok check_var('_NIC_LINK_IS_DOWN', 1), "$case->{name}: state stays down after bring_link_up failure";
    }
};

subtest 'network link state transitions and idempotency' => sub {
    reset_state(backend => 'qemu', netdev => 'qanet0');

    ok !bring_link_up(), 'bring_link_up returns false when link was never brought down';
    is_deeply \@switch_calls, [], 'switch_network is not called when link is already up';

    ok bring_link_down(), 'bring_link_down returns true when link is up';
    ok check_var('_NIC_LINK_IS_DOWN', 1), '_NIC_LINK_IS_DOWN is set to 1';
    is_deeply \@switch_calls, [0], 'switch_network disables network';

    ok !bring_link_down(), 'bring_link_down returns false on second call';
    ok check_var('_NIC_LINK_IS_DOWN', 1), '_NIC_LINK_IS_DOWN stays 1';
    is_deeply \@switch_calls, [0], 'switch_network is not called again on duplicate bring_link_down';

    ok bring_link_up(), 'bring_link_up returns true when link is down';
    ok check_var('_NIC_LINK_IS_DOWN', 0), '_NIC_LINK_IS_DOWN is set to 0';
    is_deeply \@switch_calls, [0, 1], 'switch_network enables network';

    ok !bring_link_up(), 'bring_link_up returns false on second call';
    ok check_var('_NIC_LINK_IS_DOWN', 0), '_NIC_LINK_IS_DOWN stays 0';
    is_deeply \@switch_calls, [0, 1], 'switch_network is not called again on duplicate bring_link_up';
};

done_testing;
