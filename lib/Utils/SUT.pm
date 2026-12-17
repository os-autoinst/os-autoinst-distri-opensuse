# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

=head1 Utils::SUT

=head1 SYNOPSIS

    use Utils::SUT qw(bring_link_up bring_link_down);

Helper functions to manage the SUT. Nothing is exported by default.

=cut

package Utils::SUT;
use Mojo::Base -strict;
use Exporter qw(import);
use testapi;

our @EXPORT_OK = qw(bring_link_up bring_link_down);

=head2 bring_link_up

    bring_link_up;

Bring the network link up. Uses C<_NIC_LINK_IS_DOWN> to track state.

=cut

sub bring_link_up {
    if (check_var('_NIC_LINK_IS_DOWN', 1)) {
        switch_network network_enabled => 1;
        set_var('_NIC_LINK_IS_DOWN', 0);
        return 1;
    }
    return 0;
}

=head2 bring_link_down

    bring_link_down;

Bring the network link down. Uses C<_NIC_LINK_IS_DOWN> to track state.

=cut

sub bring_link_down {
    if (!check_var('_NIC_LINK_IS_DOWN', 1)) {
        switch_network network_enabled => 0;
        set_var('_NIC_LINK_IS_DOWN', 1);
        return 1;
    }
    return 0;
}

1;
