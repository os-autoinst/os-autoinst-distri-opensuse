# SUSE's openQA tests
#
# Copyright 2019 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: timezone coreutils
# Summary: Check that it's possible to dump a zone data and to set a
#          custom rule for a given zone.
# - Check if timezone is installed
# - Run "zdump Europe/London", check output string format
# - Run "date", check output string format
# - Create custom command "zdump -v Europe/Rome | grep 'Sun Mar 25
# 01:00:00 2018 UT'" and validate output for "Europe" "Rome" and isdst=1
# - Compile a custom timezone rule into a scratch directory, check "isdst=" output
# - Compile it again with DST, check "isdst=" output, remove the scratch directory
# Maintainer: Paolo Stivanin <pstivanin@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils;
use version_utils 'is_sle';

my $zoneinfo = '/tmp/zoneinfo';

sub get_tz_data {
    my $save = shift;
    my $test_data = <<EOF;
Rule    EU      1981    max     -       Mar     lastSun  1:00u  $save   S
Rule    EU      1996    max     -       Oct     lastSun  1:00u  0       -
Zone Europe/Rome -1:00 EU CE%sT
EOF
    return $test_data;
}

sub set_data_and_validate {
    my $tz_data = get_tz_data($_[0]);
    my $fn = "testdata.zone";
    save_tmp_file($fn, $tz_data);
    assert_script_run("curl -O " . join('/', autoinst_url, 'files', $fn));
    assert_script_run("zic -d $zoneinfo $fn");
    my @dst = split /:/, $_[0];
    validate_script_output($_[1], sub { m/Europe\/Rome.*isdst=$dst[0].*/ });
}

sub run {
    select_serial_terminal;

    assert_script_run("rpm -q timezone");

    validate_script_output("zdump Europe/London", sub { m/Europe\/London\s+\w{3} \w{3}\s+\d+ (\d{2}|:){5} \d{4} (GMT|BST)/ });
    my $dateformat = is_sle ? "+'%a %b %e %r %Z %Y'" : "";
    validate_script_output("LC_TIME=\$(localectl status | head -n1 | cut -d= -f2) date $dateformat", sub { m/\w{3} \w{3}\s+\d+ (\d{2}|:){5} (AM|PM) \w+ \d{4}/ });

    # the transition at 01:00 UT; the line before it has isdst=0 in any case
    my $zdump_cmd = "zdump -v %s | grep 'Sun Mar 25 01:00:00 2018 UT'";

    # validate that isdst is set to 1 (default, from upstream)
    validate_script_output(sprintf($zdump_cmd, 'Europe/Rome'), sub { m/Europe\/Rome.*isdst=1.*/ });

    # write a file with a custom rule for Europe/Rome with isdst set to 0, compile it with zic
    # into a scratch directory, not the system's zoneinfo, and verify that the change was applied
    set_data_and_validate("0", sprintf($zdump_cmd, "$zoneinfo/Europe/Rome"));

    # and back with DST
    set_data_and_validate("1:00", sprintf($zdump_cmd, "$zoneinfo/Europe/Rome"));
    assert_script_run("rm -rf $zoneinfo");
}

1;
