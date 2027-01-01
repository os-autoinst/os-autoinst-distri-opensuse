# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Report the results of all xfstests subtests
# - Show the number of passed, failed and skipped tests
# - Show the result of each test and save it as status.log
# - Upload system logs
# Maintainer: Kernel QE <kernel-qa@suse.de>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use upload_system_log;
use Utils::Logging 'save_ulog';

# Short commands normally return instantly, but can be delayed for a minute
# or more when the worker host is under heavy disk I/O (poo#209184)
my $CMD_TIMEOUT = 180;

# The results are in the memory of the worker, see Kernel::basetest. They are
# complete also after snapshot rollbacks.
sub test_summary {
    my ($results) = @_;
    my %count = (PASSED => 0, SKIPPED => 0, FAILED => 0);
    my $total_time = 0;
    my $status_log = '';

    foreach my $entry (@$results) {
        my $name = (split(/:/, $entry->{test_fqn}))[-1];
        my $result = $entry->{test}->{result};
        my $time = sprintf('%.0f', $entry->{test}->{duration});

        $count{$result}++;
        $total_time += $time;
        $status_log .= "$name ... ... $result (${time}s)\n";
    }
    save_ulog($status_log, 'status.log');
    record_info('Summary', 'Test number: ' . scalar(@$results) . "\nPass: $count{PASSED}\nSkip: $count{SKIPPED}\nFail: $count{FAILED}\nTotal time: $total_time seconds\n");
    record_info('Test Ranges', $status_log);
}

sub run {
    my ($self, $tinfo) = @_;

    # Do this first, it does not need the SUT
    test_summary($tinfo->test_result_export->{results});
    select_serial_terminal;
    upload_system_logs(timeout => $CMD_TIMEOUT, upload_timeout => $CMD_TIMEOUT);
}

sub test_flags {
    return {no_rollback => 1};
}

1;
