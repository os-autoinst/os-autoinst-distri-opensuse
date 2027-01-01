use strict;
use warnings;
use Test::MockModule;
use Test::More;
use Test::Warnings;
use Mojo::JSON qw(encode_json);
use Mojo::Message::Response;
use Mojo::Transaction::HTTP;
use testapi;

use maintenance_smelt qw(get_incident_info get_incidents_overview forget_incident_cache);

my $smelt = 'https://smelt.suse.de/api/v1';
my @requested;
my %responses = (
    "$smelt/overview/testing/" => {
        count => 2,
        next => "$smelt/overview/testing/?page=2",
        results => [{
                incident => {incident_id => 111, project => 'SUSE:Maintenance:111', embargo => '2026-12-01T00:00:00', crd => '2026-12-02T00:00:00'},
                request_id => 222,
                packages => ['pkg-b', 'pkg-a'],
                status => {name => 'testing'},
        }],
    },
    "$smelt/overview/testing/?page=2" => {
        count => 2,
        next => undef,
        results => [{
                incident => {incident_id => 333, project => 'SUSE:Maintenance:333', embargo => undef, crd => undef},
                request_id => 444,
                packages => ['pkg-c'],
                status => {name => 'testing'},
        }],
    },
    "$smelt/overview/tested_ready/" => {count => 0, next => undef, results => []},
    "$smelt/overview/tested_declined/" => {count => 0, next => undef, results => []},
    "$smelt/basic/incidents/999/" => {project => 'SUSE:Maintenance:999', embargo => undef, crd => undef, status => {name => 'declined'}},
);

sub _tx {
    my ($code, $body) = @_;
    my $res = Mojo::Message::Response->new;
    $res->code($code)->message('OK')->body($body);
    my $tx = Mojo::Transaction::HTTP->new;
    $tx->res($res);
    return $tx;
}

my $ua = Test::MockModule->new('Mojo::UserAgent');
my $fail;
$ua->redefine(get => sub {
        my ($self, $url) = @_;
        push @requested, $url;
        return _tx(500, 'Internal Server Error') if $fail;
        return _tx(200, encode_json($responses{$url})) if exists $responses{$url};
        _tx(404, 'Not Found');
});

subtest '[get_incidents_overview] paging, embargo and packages' => sub {
    forget_incident_cache();
    @requested = ();
    my $overview = get_incidents_overview();
    is_deeply([sort keys %$overview], [111, 333], 'incidents from all overview pages collected');
    is($overview->{111}{embargoed}, 1, 'embargoed incident detected');
    is($overview->{333}{embargoed}, 0, 'public incident detected');
    is($overview->{111}{sr}, 222, 'release request stored');
    is_deeply($overview->{111}{packages}, ['pkg-b', 'pkg-a'], 'packages stored');
    is(scalar @requested, 4, 'all overview routes and pages fetched once');
};

subtest '[get_incident_info] cached lookups and basic API fallback' => sub {
    @requested = ();
    my $cached = get_incident_info(111);
    is($cached->{project}, 'SUSE:Maintenance:111', 'cached incident returned');
    is(scalar @requested, 0, 'no request for a cached incident');

    my $declined = get_incident_info(999);
    is($declined->{embargoed}, 0, 'incident missing in the overview is not embargoed');
    is_deeply($declined->{packages}, [], 'no packages known for the fallback');
    is_deeply(\@requested, ["$smelt/basic/incidents/999/"], 'only the basic API queried for the fallback');

    @requested = ();
    get_incident_info(999);
    is(scalar @requested, 0, 'fallback result cached as well');
};

subtest '[get_incident_info] SMELT failure is fatal' => sub {
    forget_incident_cache();
    $fail = 1;
    ok !eval { get_incident_info(111); 1 }, 'dies when SMELT returns an error';
    like($@, qr/response code 500/, 'error message mentions the response code');
    $fail = 0;
};

subtest '[forget_incident_cache] refetches after a reset' => sub {
    forget_incident_cache();
    @requested = ();
    get_incident_info(111);
    is(scalar @requested, 4, 'overview fetched again after the cache was cleared');
};

done_testing;
