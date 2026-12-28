#!/usr/bin/perl
# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

use strict;
use warnings;
use Test::More;

use agnosticTestRunner;

sub run_parse {
    my ($tap) = @_;
    my @recorded;
    no warnings 'redefine';
    local *agnosticTestRunner::parse_extra_log = sub { return; };
    local *agnosticTestRunner::script_output = sub { return $tap; };
    local *agnosticTestRunner::record_info = sub {
        my ($title, $message, %args) = @_;
        push @recorded, {title => $title, message => $message, result => $args{result}};
    };
    local $autotest::current_test = {result => 'ok'};
    my $test = agnosticTestRunner->new({language => 'shell', name => 'testX', domain => 'console'});
    $test->parse_results;
    return (\@recorded, $autotest::current_test->{result});
}

subtest 'a PASS line is recorded as PASSED' => sub {
    my ($recorded, $result) = run_parse("testX.tap ..\nok 1 - alpha\n1..1\n");
    is scalar @$recorded, 1, 'one record';
    is $recorded->[0]{title}, 'PASSED: alpha', 'PASSED title';
    is $result, 'ok', 'module result stays ok';
};

subtest 'a SKIP line is recorded as SKIPPED' => sub {
    my ($recorded, $result) = run_parse("testX.tap ..\nok 1 - alpha # SKIP needs network\n1..1\n");
    is scalar @$recorded, 1, 'one record';
    is $recorded->[0]{title}, 'SKIPPED: alpha', 'SKIPPED title';
    is $recorded->[0]{message}, 'needs network', 'reason kept';
    is $result, 'ok', 'a skip does not fail the module';
};

subtest 'the SKIP directive is case-insensitive and may have no reason' => sub {
    my ($recorded) = run_parse("testX.tap ..\nok 1 - beta # skip\nok 2 - gamma # SKIP\n1..2\n");
    is $recorded->[0]{title}, 'SKIPPED: beta', 'lower-case skip';
    is $recorded->[1]{title}, 'SKIPPED: gamma', 'upper-case skip without reason';
    is $recorded->[1]{message}, '', 'empty reason kept';
};

subtest 'a # in a name is not a directive' => sub {
    my ($recorded) = run_parse("testX.tap ..\nok 1 - a\\#b\n1..1\n");
    is $recorded->[0]{title}, 'PASSED: a#b', 'the escaped hash is unescaped in the title';
};

subtest 'an escaped hash followed by SKIP is not a directive' => sub {
    my ($recorded) = run_parse("testX.tap ..\nok 1 - a\\# SKIP b\n1..1\n");
    is $recorded->[0]{title}, 'PASSED: a# SKIP b', 'the escaped hash is literal';
};

subtest 'the SKIP directive accepts a suffix like SKIPPED' => sub {
    my ($recorded) = run_parse("testX.tap ..\nok 1 - alpha # SKIPPED reason\n1..1\n");
    is $recorded->[0]{title}, 'SKIPPED: alpha', 'SKIPPED suffix';
    is $recorded->[0]{message}, 'reason', 'reason kept';
};

subtest 'a FAIL line is recorded as FAILED and fails the module' => sub {
    my ($recorded, $result) = run_parse("testX.tap ..\nok 1 - alpha\nnot ok 2 - beta (exit 1)\n1..2\n");
    is $recorded->[1]{title}, 'FAILED: beta (exit 1)', 'FAILED title';
    is $result, 'fail', 'module result set to fail';
};

subtest 'a real skip and a fail together' => sub {
    my ($recorded, $result) = run_parse("testX.tap ..\nok 1 - a # SKIP reason\nnot ok 2 - b\n1..2\n");
    is $recorded->[0]{title}, 'SKIPPED: a', 'skip recorded';
    is $recorded->[1]{title}, 'FAILED: b', 'fail recorded';
    is $result, 'fail', 'module fails';
};

done_testing;
