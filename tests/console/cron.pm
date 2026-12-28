# Copyright 2019-2020 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: cronie
# Summary: Check for CRON daemon
# - check if cron is enabled
# - check if cron is active
# - check cron status
# - check that cron runs a job
# Maintainer: Dominik Heidler <dheidler@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils;
use package_utils 'install_package';
use version_utils qw(is_sle is_public_cloud is_opensuse is_leap);

sub run {
    select_serial_terminal;

    # Ensuring ntp-wait is done syncing to avoid cron starting issue bsc#1207042
    if ((is_sle("<15")) && !(is_public_cloud || check_var('YAML_SCHEDULE', 'schedule/qam/common/mau-extratests1.yaml'))) {
        script_retry("systemctl is-active ntp-wait.service | grep -vq 'activating'", retry => 10, delay => 60, fail_message => "ntp-wait did not finish syncing");
    }
    # cronie is only installed by default on sle/leap < 16
    unless (is_sle('<16') || is_leap('<16')) {
        install_package('cronie', trup_reboot => 1);
        systemctl('enable cron');
        systemctl('start cron');
    }
    # check if cronie is installed, enabled and running
    assert_script_run 'rpm -q cronie';
    systemctl 'is-enabled cron';
    script_retry 'systemctl is-active cron', retry => 3, delay => 10;
    systemctl 'status cron';
    # check that cron runs a job
    my $stamp = '/tmp/cron_test.stamp';
    assert_script_run "rm -f $stamp; echo '* * * * * root touch $stamp' > /etc/cron.d/openqa_cron_test";
    script_retry "test -e $stamp", retry => 15, delay => 10, fail_message => 'cron did not run the job';
    assert_script_run "rm -f /etc/cron.d/openqa_cron_test $stamp";
}

1;

