use Mojo::Base -strict;

use Mojo::File qw(tempfile);
use Mojo::JSON;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use Test::MockObject;
use LTP::WhiteList;
use testapi;


subtest 'whitelist_entry_match' => sub {

    my $entry = {
        product => '^sle:15-SP[23]$'
    };
    my $env = {
        foo => 'something',
        product => 'sle:15-SP3'
    };

    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, "Product match regex");

    $entry->{arch} = '^x86_64$';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), undef, "Missing field in ltp-environment, doesn't match the entry");

    $env->{arch} = 'foo';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), undef, "Different value in ltp-environment, doesn't match the entry");

    $env->{arch} = 'x86_64';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, "Multiple values need match");

    $env->{flavor} = 'EC2-HVM';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, "Entry match with less attributes");

    for my $attr (qw(product ltp_version revision arch kernel backend retval flavor test_variant)) {
        $entry = {$attr => '^incredible_value$'};
        $env = {$attr => "incredible_value"};
        is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, "Check match attribute $attr");
    }

};


subtest last_bad => sub {
    my $entry = {product => '^sle:15-SP7$', last_bad => '6.4.0-150700.53.90'};
    my $env = {product => 'sle:15-SP7'};

    is(LTP::WhiteList::_whitelist_entry_match($entry, $env), undef, 'No kernel in environment, entry does not match');

    $env->{kernel} = '6.4.0-150700.53.87-default';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, 'Older kernel matches');

    $env->{kernel} = '6.4.0-150700.53.90-default';
    is_deeply(LTP::WhiteList::_whitelist_entry_match($entry, $env), $entry, 'Kernel equal to last_bad matches');

    $env->{kernel} = '6.4.0-150700.53.93-64kb';
    is(LTP::WhiteList::_whitelist_entry_match($entry, $env), undef, 'Newer kernel does not match, any flavor');

    $env->{kernel} = '6.4.0-150700.53.100-default';
    is(LTP::WhiteList::_whitelist_entry_match($entry, $env), undef, 'Numeric, not lexical, comparison');
};


subtest override_known_failures => sub {
    my $tmpfile = tempfile;
    set_var('LTP_KNOWN_ISSUES_LOCAL' => "$tmpfile");
    my $self = Test::MockObject->new();
    my $msg;
    $self->{result} = 'not_set';
    $self->mock('record_soft_failure_result' => sub {
            my $test = shift;
            $msg = shift;

            $test->{result} = 'softfail';
    });

    my $known_issues_json = {
        testsuite_01 => {
            test_01 => [
                {
                    product => '^sle:15',
                    retval => '^2$',
                    message => 'overwrite result 2'
                },
                {
                    product => '^sle:12',
                    message => 'overwrite for product sle:12',
                    skip => 1
                },
                {
                    product => '^sle:11',
                    message => 'overwrite ZERO result',
                    retval => '^0$'
                },
                {
                    product => '^sle:11',
                    message => 'overwrite TWO result',
                    retval => '^2$'
                }
            ],
        }
    };

    $tmpfile->spew(Mojo::JSON::encode_json($known_issues_json));

    my $env = {product => 'sle:15', retval => 0};
    my $whitelist = LTP::WhiteList->new();
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 0, "Check override_known_failures doesn't override");

    $env = {product => 'sle:15', retval => 2};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures single retval");

    $env = {product => 'sle:15', retval => [0, 2]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures retval array");

    $env = {product => 'sle:15', retval => [0, 2, 3]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 0, "Check override_known_failures don't override on new error");


    $env = {product => 'sle:12', retval => 0};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures override with retval=0");

    $env = {product => 'sle:12', retval => [0]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures override with retval=0");

    $env = {product => 'sle:12', retval => 1};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures override");

    $env = {product => 'sle:12', retval => [1]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check override_known_failures override");


    $msg = undef;
    $env = {product => 'sle:11', retval => 0};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check for zero result");
    like($msg, qr/ZERO/, 'Check softrecord_message contains correct entry message ZERO');

    $msg = undef;
    $env = {product => 'sle:11', retval => [0, 0, 0]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Check for zero result, if all are zero");
    like($msg, qr/ZERO/, 'Check softrecord_message contains correct entry message ZERO');

    delete $self->{result};
    $msg = undef;
    $env = {product => 'sle:11', retval => [0, 0, 2, 0]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 1, "Ignore zero and softfail");
    like($msg, qr/TWO/, 'Check softrecord_message contains correct entry message TWO');
    is($self->{result}, 'softfail', 'Result was patched to `softfail`');

    $env = {product => 'sle:11', retval => [0, 0, 1, 0]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 0, "Ignore zero and fail");

    $env = {product => 'sle:11', retval => [0, 2, 1, 0]};
    is($whitelist->override_known_failures($self, $env, 'testsuite_01', 'test_01'), 0, "Ignore zero and fail [2]");

};

subtest find_whitelist_entry_nested => sub {
    my $tmpfile = tempfile;
    set_var('LTP_KNOWN_ISSUES_LOCAL' => "$tmpfile");

    my $known_issues_json = {
        net => {
            flat_subtest => [
                {product => '^sle:15', message => 'flat top-level entry'},
            ],
            veth_sh => {
                'with xdp attached - aggregation' => [
                    {product => '^sle:15', message => 'xdp aggregation known issue'},
                ],
                '*' => [
                    {test => '^wildcard', product => '^sle:15', message => 'veth_sh scoped wildcard'},
                ],
            },
            other_sh => {
                'flat_subtest' => [
                    {product => '^sle:15', message => 'same name, different parent, must not collide'},
                ],
            },
        },
    };

    $tmpfile->spew(Mojo::JSON::encode_json($known_issues_json));

    my $env = {product => 'sle:15'};
    my $whitelist = LTP::WhiteList->new();

    is($whitelist->find_whitelist_entry($env, 'net', 'veth_sh', 'aggregation'), undef,
        'nested exact lookup requires the exact subtest name');
    is($whitelist->find_whitelist_entry($env, 'net', 'veth_sh', 'with xdp attached - aggregation')->{message},
        'xdp aggregation known issue', 'nested exact match under the right parent');
    is($whitelist->find_whitelist_entry($env, 'net', 'with xdp attached - aggregation'), undef,
        'nested entry is not found without the parent argument');
    is($whitelist->find_whitelist_entry($env, 'net', 'veth_sh', 'wildcard case')->{message},
        'veth_sh scoped wildcard', 'nested wildcard match under the right parent');
    is($whitelist->find_whitelist_entry($env, 'net', 'other_sh', 'wildcard case'), undef,
        'nested wildcard of one parent does not leak into another parent');
    is($whitelist->find_whitelist_entry($env, 'net', 'flat_subtest')->{message},
        'flat top-level entry', 'flat whole-test array entry is unaffected by nesting support');
    is($whitelist->find_whitelist_entry($env, 'net', 'other_sh', 'flat_subtest')->{message},
        'same name, different parent, must not collide',
        'a nested entry wins over a flat entry of the same name when a parent is given');
    is($whitelist->find_whitelist_entry($env, 'net', 'veth_sh'), undef,
        'a single-key lookup landing on a nested group (not an array) is not mistaken for issues');
};

subtest retry_entries => sub {
    my $tmpfile = tempfile;
    set_var('LTP_KNOWN_ISSUES_LOCAL' => "$tmpfile");

    my $known_issues_json = {
        suite => {
            flaky => [
                {retval => '^1$', log => 'EBUSY \(16\)', retry => 3, message => 'flaky'},
            ],
            known_first => [
                {message => 'known entry'},
                {retry => 2, message => 'retry entry'},
            ],
        },
    };

    $tmpfile->spew(Mojo::JSON::encode_json($known_issues_json));

    my $env = {retval => 1, log => "TBROK: unlinkat(test-21): EBUSY (16)\n"};
    my $whitelist = LTP::WhiteList->new();

    is($whitelist->find_retry_entry($env, 'suite', 'flaky')->{retry}, 3, 'find_retry_entry returns the retry entry');
    is($whitelist->find_retry_entry({%$env, retval => 2}, 'suite', 'flaky'), undef, 'find_retry_entry checks retval');
    is($whitelist->find_retry_entry({%$env, log => "ENOSPC (28)\n"}, 'suite', 'flaky'), undef, 'find_retry_entry checks the log');
    is($whitelist->find_retry_entry($env, 'suite', 'known_first')->{message}, 'retry entry', 'find_retry_entry skips an entry without retry');
    is($whitelist->find_whitelist_entry($env, 'suite', 'flaky'), undef, 'find_whitelist_entry skips a retry entry');

    for my $lookup (qw(find_retry_entry find_whitelist_entry)) {
        is($whitelist->$lookup($env, 'no_suite', 'flaky'), undef, "$lookup finds nothing for an unknown suite");
    }
};

done_testing;
