# SUSE's openQA tests
#
# Copyright 2025 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Fetch test repository metadata and only the packages zypper installs
# Maintainer: QE-C team <qa-c@suse.de>

package publiccloud::testrepos;

use base Exporter;
use Exporter;
use Mojo::DOM;
use Mojo::URL;

use strict;
use warnings;
use testapi;
use utils;

our @EXPORT = qw(fetch_packages metadata_prepared prepare_metadata repo_path);

use constant REPODIR => '/opt/repos/';
# The test modules run on the worker, while the repositories live on the SUT;
# all file operations go through script_run/script_retry on the SUT
use constant HOME_REPOS => '~/repos';

# Set once the metadata of at least one test repository was fetched in this job
my $metadata_prepared = 0;
# Packages already downloaded and transferred during this job
my %downloaded;

=head2 metadata_prepared

Return true if C<prepare_metadata> fetched the metadata of at least one test
repository in this job. C<patch_and_reboot> uses this to decide whether it
should fetch the patch payload before patching.

=cut

sub metadata_prepared { return $metadata_prepared }

=head2 repo_path

Map a repository URL to its directory below C<~/repos>:

  https://download.suse.de/ibs/SUSE:/SLFO:/.../SLES-16.0-x86_64/
  -> SUSE:/SLFO:/.../SLES-16.0-x86_64

=cut

sub repo_path {
    my ($url) = @_;

    my $path = Mojo::URL->new($url)->path->to_string;    # /ibs/SUSE:/SLFO:/...
    $path =~ s{^/ibs/}{};    # drop the IBS prefix
    $path =~ s{^/+}{};    # URLs not under /ibs/
    $path =~ s{/+\z}{};    # no trailing slash

    return $path;
}

=head2 prepare_metadata

Download only the repository metadata (repodata and .repo files) to
C<~/repos> on the SUT. Nothing is transferred to the instance here.

=cut

sub prepare_metadata {
    my (@urls) = @_;
    return unless @urls;

    assert_script_run('mkdir -p ' . HOME_REPOS);
    for my $url (@urls) {
        $url =~ s{/+\z}{};
        my $rc = script_run(_wget_command("$url/repodata/", '*.xml,*.xml.zst,*.xml.gz,*.tar.zst,*.key,*.asc'), timeout => 600);
        unless (defined $rc && $rc == 0) {
            record_info('Softfail', "Cannot fetch $url/repodata/", result => 'softfail');
            next;
        }
        $metadata_prepared = 1;
        # Pre-16 flows register repositories from .repo files shipped in the repository
        script_run(_wget_command("$url/", '*.repo'), timeout => 300);
    }

    record_info('repo metadata', '~/repos: ' . script_output('du -sh ' . HOME_REPOS));
}

sub _wget_command {
    my ($url, $accept) = @_;
    my $reject = 'index.html*,*.htm*';
    return "cd " . HOME_REPOS . " && wget -q -r -l 1 -np -nH --cut-dirs=1 --reject '$reject' --accept '$accept' '$url'";
}

=head2 fetch_packages

Ask zypper on the instance which packages the transaction needs and transfer
exactly those RPMs. C<$verb> is C<patch> for regular systems and C<up> for
transactional ones.

=cut

sub fetch_packages {
    my ($instance, $verb, @urls) = @_;
    $verb //= 'patch';
    @urls = grep { defined && length } @urls;
    return unless @urls;

    my $packages = _transaction_packages($instance, $verb);
    return unless @$packages;

    my ($files, $missing) = _download_packages($instance, $packages, _repo_sources(@urls));
    die 'Packages not found in the test repositories: ' . join(' ', @$missing) if @$missing;

    _transfer_packages($instance) if $files;
}

sub _transaction_packages {
    my ($instance, $verb) = @_;

    # The dry-run must use the same flags as the real command, otherwise
    # interactive patches are missing from the package list
    my $flags = $verb eq 'patch' ? '--with-interactive ' : '';
    my $xml = $instance->ssh_script_output(
        cmd => "sudo zypper -n --xmlout $verb --dry-run ${flags}-l",
        timeout => 600,
        proceed_on_failure => 1);

    return _parse_transaction($xml);
}

# Packages zypper resolved for the transaction; removals need no payload
sub _parse_transaction {
    my ($xml) = @_;
    die 'No XML output from zypper' unless defined $xml && $xml =~ /<stream/;

    my $selector = join ', ', map { "$_ solvable, $_ package" } qw(to-install to-upgrade to-downgrade);
    my @packages;
    for my $element (Mojo::DOM->new($xml)->find($selector)->each) {
        my $type = $element->attr('type');
        next if defined $type && $type ne 'package';

        my $name = $element->attr('name');
        my $arch = $element->attr('arch');
        my $edition = $element->attr('edition') // _edition($element);
        next unless $name && $arch && $edition;
        push @packages, {
            name => $name,
            arch => $arch,
            edition => $edition,
            repository => $element->attr('repository') // '',
        };
    }

    return _unique_packages(@packages);
}

# Older zypper versions split the edition into version and release
sub _edition {
    my ($element) = @_;
    my $version = $element->attr('version');
    my $release = $element->attr('release');
    return undef unless defined $version && defined $release;
    return "$version-$release";
}

sub _unique_packages {
    my (@packages) = @_;

    my %seen;
    my @unique;
    for my $package (@packages) {
        my $id = _rpm_filename($package);
        next if $seen{$id}++;
        push @unique, $package;
    }

    return \@unique;
}

sub _repo_sources {
    my (@urls) = @_;

    return map {
        my $url = $_;
        $url =~ s{/+\z}{};
        {url => $url, path => repo_path($url)};
    } @urls;
}

sub _rpm_filename {
    my ($package) = @_;
    return "$package->{name}-$package->{edition}.$package->{arch}.rpm";
}

# Map the repository alias from the zypper XML to its original URL
sub _repo_urls_by_alias {
    my ($instance, $by_path) = @_;

    my %urls;
    for my $line (split /\n/, $instance->ssh_script_output('zypper -n lr -u', timeout => 120)) {
        my @columns = map { s/^\s+|\s+$//gr } split /\|/, $line;
        next unless @columns > 2 && $columns[0] =~ /^\d+$/;

        my $uri = $columns[-1];
        next unless $uri =~ m{^(?:dir:|file:)?/opt/repos/(.+)$};
        my $path = $1;
        $path =~ s/%3A/:/g;
        $urls{$columns[1]} = $by_path->{$path} if $by_path->{$path};
    }

    return \%urls;
}

sub _download_packages {
    my ($instance, $packages, @sources) = @_;

    my %by_path = map { $_->{path} => $_->{url} } @sources;
    my $alias_urls = _repo_urls_by_alias($instance, \%by_path);

    my @urls;
    for my $package (@$packages) {
        my $rpm = _rpm_filename($package);
        next if $downloaded{$rpm};

        # Only packages from the local test repositories are copied; anything
        # else comes from SCC and is downloaded by zypper itself
        my $url = $alias_urls->{$package->{repository}};
        $url //= $sources[0]{url} unless %$alias_urls;
        next unless $url;
        # Product repos keep RPMs in <arch>/, maintenance repos at the root
        push @urls, "$url/$package->{arch}/$rpm", "$url/$rpm";
    }

    return (0, []) unless @urls;

    _download_urls($instance, \@urls);
    $downloaded{$_} = 1 for map { s{.*/}{}r } @urls;
    return (1, []);
}

sub _download_urls {
    my ($instance, $urls) = @_;

    my $name = 'testrepos_urls.txt';
    my $list = '/tmp/testrepos_urls.txt';
    save_tmp_file($name, join("\n", @$urls) . "\n");
    script_retry("curl -s -o $list '" . autoinst_url . "/files/$name'", retry => 3, delay => 5);

    my $rc = script_run('cd ' . HOME_REPOS . " && wget -q -nc -x -nH --cut-dirs=1 -i $list", timeout => 3600);
    # 8 means some candidate URLs do not exist; the other layout is downloaded
    record_info('download warnings', "wget exit $rc") if $rc;
}

sub _transfer_packages {
    my ($instance) = @_;

    my $remote = $instance->username . '@' . $instance->public_ip;
    my $options = '--timeout=2400 --partial --stats --archive --human-readable --dirs --ignore-existing';
    script_retry("rsync $options --rsh=ssh " . HOME_REPOS . "/./ '$remote:" . REPODIR . "'",
        timeout => 2410, retry => 3, delay => 30);

    record_info('patch payload', 'Transferred the repository metadata and patch payload');
}

1;
