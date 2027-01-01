# SUSE's openQA tests
#
# Copyright 2020-2021 SUSE LLC
# SPDX-License-Identifier: FSFAP
# Maintainer: QE-Core <qe-core@suse.de>
package maintenance_smelt;

use strict;
use warnings;
use testapi;
use List::Util qw(first);
use Mojo::UserAgent;
use version_utils qw(is_sle);

use base "Exporter";
use Exporter;

my $smelt_url = get_var("SMELT_URL", "https://smelt.suse.de");


our @EXPORT = qw(query_smelt get_incident_packages get_packagebins_in_modules get_incident_info get_incidents_overview forget_incident_cache);

my %incident_cache;
my $overview_loaded = 0;

sub query_smelt {
    my $graphql = $_[0];
    my $transaction = Mojo::UserAgent->new->post("$smelt_url/graphql/" => json => {query => "$graphql"});
    my $resp_code = $transaction->res->code;
    if ($resp_code != 200) {
        record_info "Response: $resp_code", "Unexpected response code from SMELT";
        die "Unexpected response code from SMELT: $resp_code";
    }
    return $transaction->res->body;
}

sub get_incident_packages {
    my $mr = $_[0];
    my $gql_query = "{incidents(incidentId: $mr){edges{node{incidentpackagesSet{edges{node{package{name}}}}}}}}";
    my $graph = JSON->new->utf8->decode(query_smelt($gql_query));
    my $exception_message = "Unexpected response code from SMELT\n";
    die $exception_message . "Error in getting incident data (incidentId:$mr) from SMELT" unless $graph;
    my $nodes = $graph->{data}{incidents}{edges}[0]{node}{incidentpackagesSet}{edges};
    die $exception_message . "Invalid/empty incident data (incidentId:$mr) from SMELT" unless $nodes;
    my @packages = map { $_->{node}{package}{name} } @{$nodes};
    die $exception_message . "Test could not parse any packages in SMELT response" if not @packages;
    return @packages;
}

sub get_packagebins_in_modules {
    # This function uses the term package in the way that SMELT uses it. Not as
    # an rpm but as a set of binaries that receive varying levels of support and are
    # in different modules.
    my ($self) = @_;
    my ($package_name, $module_ref) = ($self->{package_name}, $self->{modules});
    # substitute LTSS-ES, channel name in smelt is all upper case
    # https://suse.slack.com/archives/C02CLB8TZP1/p1730783709126159
    foreach (@{$module_ref}) { $_ =~ s/12-SP5-LTSS-Extended-Security/12-SP5-LTSS-EXTENDED-SECURITY/ if is_sle('=12-sp5'); }
    my $response = Mojo::UserAgent->new->get("$smelt_url/api/v1/basic/maintained/$package_name/")->result->body;
    my $graph = JSON->new->utf8->decode($response);
    # Get the modules to which this package provides binaries.
    my @existing_modules = grep { exists($graph->{$_}) } @{$module_ref};
    my @arr;
    foreach my $m (@existing_modules) {
        # The refs point to a hash of hashes. We only care about the value with
        # the codestream key. The Update key is different for every SLE
        # Codestream so instead of maintaining a LUT we just use a regex for it.
        my $upd_key = first { m/Update\b/ } keys %{$graph->{$m}};
        push(@arr, @{$graph->{$m}{$upd_key}});
    }
    # Return a hash of hashes, hashed by name. The values are hashes with the keys 'name', 'supportstatus' and
    # 'package'.
    return map { $_->{name} => $_ } @arr;
}

# Incidents are fetched in bulk from the overview routes, which also provide the
# packages and the release request. Ids missing there fall back to the basic API.
sub _smelt_get {
    my ($url) = @_;
    my $tx = Mojo::UserAgent->new->get($url);
    my $res = $tx->res;
    die "Request to $url failed: " . ($tx->error // {})->{message} // 'no response' unless $res;
    die "Request to $url failed, response code " . $res->code if $res->code > 299;
    return $res->json // die "Invalid JSON response from $url";
}

=head2 forget_incident_cache

 forget_incident_cache();

Clears the cached SMELT incident data, e.g. between test runs.

=cut

sub forget_incident_cache {
    %incident_cache = ();
    $overview_loaded = 0;
}

=head2 get_incidents_overview

 get_incidents_overview();

Returns a hash reference with all incidents from the SMELT overview routes, keyed
by incident number. The values are hashes with the keys C<project>, C<embargoed>,
C<sr>, C<packages> and C<status>. The data is fetched only once.

=cut

sub get_incidents_overview {
    return \%incident_cache if $overview_loaded;
    for my $route (qw(testing tested_ready tested_declined)) {
        my $url = "$smelt_url/api/v1/overview/$route/";
        while ($url) {
            my $json = _smelt_get($url);
            $url = $json->{next};
            for my $item (@{$json->{results}}) {
                my $incident = $item->{incident};
                # SMELT sets both fields for embargoed incidents and neither otherwise
                $incident_cache{$incident->{incident_id}} = {
                    project => $incident->{project},
                    embargoed => (defined $incident->{embargo} || defined $incident->{crd}) ? 1 : 0,
                    sr => $item->{request_id},
                    packages => $item->{packages} // [],
                    status => $item->{status}{name},
                };
            }
        }
    }
    $overview_loaded = 1;
    return \%incident_cache;
}

=head2 get_incident_info

 get_incident_info($incident);

Returns a hash reference with the keys C<project>, C<embargoed>, C<sr>, C<packages>
and C<status> for the given incident number. Incidents missing in the overview are
looked up in the basic API, where only the embargo state is available. Dies if
SMELT cannot be reached, so that embargoed updates are never tested by accident.

=cut

sub get_incident_info {
    my ($incident) = @_;
    get_incidents_overview() unless $overview_loaded;
    return $incident_cache{$incident} if exists $incident_cache{$incident};
    # e.g. declined incidents are not part of the overview anymore
    my $json = _smelt_get("$smelt_url/api/v1/basic/incidents/$incident/");
    return $incident_cache{$incident} = {
        project => $json->{project},
        embargoed => (defined $json->{embargo} || defined $json->{crd}) ? 1 : 0,
        sr => undef,
        packages => [],
        status => $json->{status}{name},
    };
}

1;
