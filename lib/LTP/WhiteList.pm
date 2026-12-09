# Copyright 2019-2021 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

# Summary: Override known failures for QAM
# Maintainer: Jan Baier <jbaier@suse.cz>

package LTP::WhiteList;

use strict;
use warnings;
use testapi;
use bmwqemu;
use bugzilla;
use version_utils 'package_version_cmp';
use Encode;
use Exporter;
use File::Copy 'copy';
use Mojo::UserAgent;
use Mojo::File 'path';
use YAML::PP;

my %file_cache;

sub new {
    my ($class, $url) = @_;
    my $self = bless({}, $class);
    my $path;

    $path = get_var('LTP_KNOWN_ISSUES_LOCAL') unless defined($url);
    $url //= get_var('LTP_KNOWN_ISSUES');

    if (!defined($path) && defined($url)) {
        $path = _download_whitelist($url);
    }

    $self->{whitelist} = _load_whitelist_file($path) if $path;
    $self->{whitelist} ||= {};
    return $self;
}

sub _download_whitelist {
    my $path = shift;
    return undef unless defined($path);

    return $file_cache{$path} if exists($file_cache{$path});

    my $res = Mojo::UserAgent->new(max_redirects => 5)->get($path)->result;
    unless ($res->is_success) {
        record_info("$path not downloaded!", $res->message, result => 'softfail');
        $file_cache{$path} = '';
        return;
    }

    my $basename = $path =~ s#.*/([^/]+)#$1#r;
    my $lfile = hashed_string($basename);

    mkdir('ulogs') if (!-d 'ulogs');
    save_tmp_file($basename, $res->body);
    copy($lfile, "ulogs/$basename");

    $file_cache{$path} = $lfile;
    return $lfile;
}

=head2 find_whitelist_entry

 find_whitelist_entry($env, @test_keys);

Walk the whitelist hash following C<@test_keys>, from the least to the most
specific (for example: collection, parent test, subtest). All but the last
key must match exactly; the last key (the leaf) is then looked up directly,
or, failing that, matched against a C<'*'> entry's C<test> regex at whichever
level the walk stopped. This allows a whitelist file to nest entries to an
arbitrary depth, with the C<'*'> wildcard always scoped to the most specific
level reached.

=cut

sub find_whitelist_entry {
    my ($self, $env, @test_keys) = @_;

    foreach my $cond ($self->_find_entries(@test_keys)) {
        next if exists $cond->{retry};
        return $cond if (_whitelist_entry_match($cond, $env));
    }

    return undef;
}

=head2 find_retry_entry

 find_retry_entry($env, @test_keys);

Same lookup as C<find_whitelist_entry>, but return the first matching entry
which has a C<retry> key. C<retry> is the number of extra runs for a failed
test.

=cut

sub find_retry_entry {
    my ($self, $env, @test_keys) = @_;

    foreach my $cond ($self->_find_entries(@test_keys)) {
        return $cond if (exists $cond->{retry} && _whitelist_entry_match($cond, $env));
    }

    return undef;
}

sub _find_entries {
    my ($self, @test_keys) = @_;

    my $leaf = pop(@test_keys);
    die('find_whitelist_entry() requires at least one test key') unless defined($leaf);

    $leaf =~ s/_postun$//g if check_var('KGRAFT', 1) && (check_var('UNINSTALL_INCIDENT', 1) || check_var('KGRAFT_DOWNGRADE', 1));

    my $node = $self->{whitelist};
    for my $key (@test_keys) {
        last if ref($node) eq 'ARRAY';
        return unless defined($node->{$key});
        $node = $node->{$key};
    }

    my @issues;
    if (ref($node) eq 'ARRAY') {
        @issues = @{$node};
    }
    elsif (ref($node->{$leaf}) eq 'ARRAY') {
        @issues = @{$node->{$leaf}};
    }
    else {
        return unless defined($node->{'*'});
        @issues = grep { $_->{test} && $leaf =~ m/$_->{test}/ } @{$node->{'*'}};
    }

    return @issues;
}

sub override_known_failures {
    my ($self, $testmod, $env, $suite, $testname) = @_;
    my $entry;

    if ($env->{retval} && ref($env->{retval}) eq 'ARRAY') {
        my %local_env = %$env;

        my @retvals = grep { $_ ne 0 } @{$env->{retval}};
        # if all retvals are zero, we might catch one of the `retval=>'^0$'` filters.
        @retvals = (0) unless (@retvals);

        for my $retval (@retvals) {
            my $tmp = $self->find_whitelist_entry({%$env, retval => $retval}, $suite, $testname);
            return 0 unless ($tmp);
            $entry //= $tmp;
        }
    } else {
        $entry = $self->find_whitelist_entry($env, $suite, $testname);
    }

    return 0 unless defined($entry);

    if (exists $entry->{bugzilla}) {
        my $info = bugzilla_buginfo($entry->{bugzilla});

        if (!defined($info) || !exists $info->{bug_status}) {
            $testmod->record_resultfile('Bugzilla error',
                "Failed to query bug #$entry->{bugzilla} status",
                result => 'fail');
            return;
        }

        my $status = lc $info->{bug_status};

        if ($status eq 'resolved' || $status eq 'verified') {
            $testmod->record_resultfile('Bug closed',
                "Bug #$entry->{bugzilla} is closed, ignoring whitelist entry",
                result => 'fail');
            return;
        }
    }

    if ($entry->{keep_fail}) {
        $testmod->record_resultfile('Known', $entry->{message}, result => 'fail');
    }
    else {
        my $msg = "Failure in LTP:$suite:$testname is known, overriding to softfail";
        bmwqemu::diag($msg);
        $testmod->record_soft_failure_result(join("\n", $msg, ($entry->{message} // ())), force_status => 1);
    }

    return 1;
}

sub is_test_disabled {
    my $self = shift;
    my $entry = $self->find_whitelist_entry(@_);

    return 1 if defined($entry) && exists $entry->{skip} && $entry->{skip};
    return 0;
}

sub _load_whitelist_file {
    my $path = shift;
    return undef unless defined($path) and -e $path;

    # YAML::PP can handle both JSON and YAML
    # NOTE: JSON Surrogate Pairs not supported
    my $yp = YAML::PP->new(schema => [qw/ + Merge /]);

    my $content = decode_utf8(path($path)->slurp);

    # YAML::PP cannot handle BOM => remove it
    $content =~ s/^\x{FEFF}//;
    return $yp->load_string($content);
}

sub list_skipped_tests {
    my ($self, $env, $suite) = @_;
    my @skipped_tests;

    $suite = $self->{whitelist}->{$suite};
    return @skipped_tests unless ($suite);
    return @skipped_tests if (ref($suite) eq 'ARRAY');

    for my $test (keys(%$suite)) {
        next if $test eq '*';
        next unless ref($suite->{$test}) eq 'ARRAY';
        my @entrys = grep { $_->{skip} && _whitelist_entry_match($_, $env) } @{$suite->{$test}};
        push @skipped_tests, $test if @entrys;
    }
    return @skipped_tests;
}

sub _whitelist_entry_match
{
    my ($entry, $env) = @_;
    my @attributes = qw(product ltp_version revision arch kernel backend retval flavor machine test_variant log);

    foreach my $attr (@attributes) {
        next unless defined $entry->{$attr};
        return undef unless defined $env->{$attr};
        return undef if ($env->{$attr} !~ m/$entry->{$attr}/);
    }

    # last_bad: the entry applies up to and including this kernel version-release
    if (defined $entry->{last_bad}) {
        return undef unless $env->{kernel};
        # drop the flavor (-default, -rt, -64kb, ...) from `uname -r`
        my $kver = $env->{kernel} =~ s/-[^-]*[a-z][^-]*$//r;
        return undef if package_version_cmp($kver, $entry->{last_bad}) > 0;
    }
    return $entry;
}

1;
