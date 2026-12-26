#!/usr/bin/perl
# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Cwd qw(getcwd);
use TAP::Parser;

my $helper = getcwd() . '/data/openqa_agnostic/lib/helper.sh';
my $converter = getcwd() . '/data/openqa_agnostic/lib/pass2tap.awk';
ok -f $helper, 'helper.sh exists' or BAIL_OUT("missing $helper");
ok -f $converter, 'pass2tap.awk exists' or BAIL_OUT("missing $converter");

sub parse_tap {
    my ($file) = @_;
    my @results;
    my $parser = TAP::Parser->new({source => $file});
    while (my $result = $parser->next) {
        next unless $result->is_test;
        push @results, {
            ok => $result->is_ok ? 1 : 0,
            skip => $result->has_skip ? 1 : 0,
            explanation => $result->explanation // '',
            description => $result->description // '',
        };
    }
    return \@results;
}

sub run_driver {
    my ($body, @args) = @_;
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/driver.sh" or die "open driver.sh: $!";
    print $fh $body;
    close $fh;
    my $cwd = getcwd();
    chdir $dir or die "chdir $dir: $!";
    my $out = qx{bash driver.sh @args 2>&1};
    my $rc = $? >> 8;
    chdir $cwd or die "chdir $cwd: $!";
    return ($out, $rc, $dir);
}

sub run_helper {
    my (%args) = @_;
    my $dir = tempdir(CLEANUP => 1);
    my $runner = $args{runner_path} // "$dir/runner";
    if ($args{body}) {
        open my $rfh, '>', $runner or die "open $runner: $!";
        print $rfh $args{body};
        close $rfh;
        chmod 0755, $runner;
    }
    my $driver = "source '$helper'\nrun_installed_tests testX '$runner'\n";
    open my $dfh, '>', "$dir/driver.sh" or die "open driver.sh: $!";
    print $dfh $driver;
    close $dfh;
    my $cwd = getcwd();
    chdir $dir or die "chdir $dir: $!";
    qx{bash driver.sh 2>&1};
    chdir $cwd or die "chdir $cwd: $!";
    my $tap = "$dir/results.tap";
    ok -f $tap, 'results.tap written';
    return parse_tap($tap);
}

sub run_converter {
    my ($body, @args) = @_;
    my $dir = tempdir(CLEANUP => 1);
    open my $fh, '>', "$dir/in.txt" or die "in.txt: $!";
    print $fh $body;
    close $fh;
    my $cwd = getcwd();
    chdir $dir or die "chdir $dir: $!";
    my $out = qx{awk @args -f $converter in.txt 2>&1};
    open my $ofh, '>', "$dir/out.tap" or die "out.tap: $!";
    print $ofh $out;
    close $ofh;
    chdir $cwd or die "chdir $cwd: $!";
    return ($out, parse_tap("$dir/out.tap"));
}

sub n_tests { scalar @{$_[0]} }
sub n_ok { scalar grep { $_->{ok} && !$_->{skip} } @{$_[0]} }
sub n_notok { scalar grep { !$_->{ok} } @{$_[0]} }
sub n_skip { scalar grep { $_->{skip} } @{$_[0]} }

subtest 'all pass' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
echo "PASS b"
echo "PASS c"
echo "SUMMARY: pass=3 fail=0 skip=0"
EOF
    is n_tests($r), 3, 'three cases';
    is n_ok($r), 3, 'all ok';
    is n_notok($r), 0, 'no failures';
};

subtest 'FAIL line with an indented log containing a hash' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
echo "FAIL b (exit 1)"
echo "    log line with # not a directive"
echo "SUMMARY: pass=1 fail=1 skip=0"
exit 1
EOF
    is n_tests($r), 2, 'the log line is not a case';
    is n_ok($r), 1, 'one ok';
    is n_notok($r), 1, 'one failure';
};

subtest 'FAIL on stderr' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
echo "FAIL b (exit 2)" >&2
echo "SUMMARY: pass=1 fail=1 skip=0"
exit 1
EOF
    is n_ok($r), 1, 'one ok';
    is n_notok($r), 1, 'the stderr FAIL is a failure';
};

subtest 'crash partway through' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
exit 139
EOF
    is n_ok($r), 1, 'the case before the crash is ok';
    is n_notok($r), 2, 'missing summary and non-zero exit are failures';
};

subtest 'all cases skipped' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "skip a (no hw)"
echo "skip b (no hw)"
echo "SUMMARY: pass=0 fail=0 skip=2"
EOF
    is n_tests($r), 3, 'two skips plus a failure';
    is n_skip($r), 2, 'both cases are skips';
    is n_notok($r), 1, 'no passing case fails the module';
};

subtest 'FAIL with exit status 0' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "FAIL a (exit 1)"
echo "SUMMARY: pass=0 fail=1 skip=0"
exit 0
EOF
    is n_tests($r), 1, 'one case';
    is n_notok($r), 1, 'a FAIL line fails even with exit 0';
};

subtest 'missing runner' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $r = run_helper(runner_path => "$dir/does-not-exist");
    is n_tests($r), 1, 'one failure';
    is n_notok($r), 1, 'a missing runner fails cleanly';
    like $r->[0]{description}, qr/is executable/, 'the failure names the runner';
};

subtest 'skip with a reason' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS ok0"
echo "skip c (some reason)"
echo "SUMMARY: pass=1 fail=0 skip=1"
EOF
    is n_tests($r), 2, 'a pass and a skip';
    is n_skip($r), 1, 'it is a skip';
    is $r->[1]{explanation}, 'some reason', 'the reason is kept';
};

subtest 'skip without a reason' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS ok0"
echo "skip d"
echo "SUMMARY: pass=1 fail=0 skip=1"
EOF
    is n_tests($r), 2, 'a pass and a skip';
    is n_skip($r), 1, 'it is a skip';
    is $r->[1]{explanation}, '', 'no reason';
    unlike $r->[1]{description}, qr/skip d/, 'the case name does not repeat the keyword';
};

subtest 'missing summary' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
exit 0
EOF
    is n_ok($r), 1, 'the case is ok';
    is n_notok($r), 1, 'the missing summary is a failure';
};

subtest 'mismatched summary' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a"
echo "SUMMARY: pass=5 fail=0 skip=0"
exit 0
EOF
    is n_ok($r), 1, 'the case is ok';
    is n_notok($r), 1, 'the summary mismatch is a failure';
};

subtest 'hash in a case name is escaped' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a#b"
echo "SUMMARY: pass=1 fail=0 skip=0"
EOF
    is n_tests($r), 1, 'one case';
    is n_ok($r), 1, 'it is a pass, not a directive';
    is n_skip($r), 0, 'the hash did not make it a skip';
};

subtest 'a backslash before the hash is not a directive' => sub {
    my $r = run_helper(body => <<'EOF');
#!/bin/bash
echo "PASS a\\# SKIP x"
echo "SUMMARY: pass=1 fail=0 skip=0"
EOF
    is n_tests($r), 1, 'one case';
    is n_ok($r), 1, 'it is a pass';
    is n_skip($r), 0, 'the escaped hash did not become a skip';
};

subtest 'the converter is a standalone filter' => sub {
    my ($out, $r) = run_converter("PASS a\nskip b (no hardware)\nPASS c\n"
          . "SUMMARY: pass=2 fail=0 skip=1\n", '-v', 'testname=testX');
    like $out, qr/^testX\.tap \.\.$/m, 'it emits the TAP header';
    is n_tests($r), 3, 'three cases';
    is n_ok($r), 2, 'two passes';
    is n_skip($r), 1, 'one skip';
    is $r->[1]{explanation}, 'no hardware', 'the skip reason is kept';
};

subtest 'the converter escapes by character' => sub {
    my ($out) = run_converter("PASS a#b\nPASS back\\slash\n"
          . "SUMMARY: pass=2 fail=0 skip=0\n", '-v', 'testname=testX');
    my $hash = 'ok 1 - a' . "\\" . "#b\n";
    my $back = 'ok 2 - back' . "\\" . "\\" . "slash\n";
    ok index($out, $hash) >= 0, 'the hash is escaped';
    ok index($out, $back) >= 0, 'the backslash is escaped';
};

subtest 'handle_args allows an empty TEST_FILES' => sub {
    my ($out, $rc) = run_driver("source '$helper'\nTEST_FILES=()\nhandle_args \"\$0\" \"\$@\"\necho AFTER\n", '-f');
    is $rc, 0, 'exit status is 0';
    is $out, '', 'no files and no further output';
};

subtest 'handle_args lists files and help' => sub {
    my ($out, $rc) = run_driver("source '$helper'\nTEST_FILES=(a.py b.conf)\nhandle_args \"\$0\" \"\$@\"\n", '-f');
    is $rc, 0, 'files: exit status is 0';
    is $out, "a.py b.conf\n", 'files are listed';
    my ($help, $hrc) = run_driver("source '$helper'\nTEST_FILES=()\nhandle_args \"\$0\" \"\$@\"\n", '-h');
    is $hrc, 0, 'help: exit status is 0';
    like $help, qr/Usage:/, 'help is printed';
};

done_testing;
