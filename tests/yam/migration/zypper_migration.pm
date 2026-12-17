# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Perform zypper migration for minor releases of SLES 16
# Maintainer: QE Installation and Migration <none@suse.de>

use testapi;
use Mojo::Base 'opensusebasetest';
use power_action_utils 'power_action';
use serial_terminal 'select_serial_terminal';
use Utils::Logging 'upload_solvertestcase_logs';
use utils 'zypper_call';

sub run {
    my $self = shift;

    my $arch = get_required_var("ARCH");
    my $target_version = get_required_var("VERSION");
    my $zypper_done = "ZYPPER-DONE";
    my $done_re = qr/^$zypper_done/m;
    my $zypper_prompts = {
        migration_target => qr/(\d+)\s+\|\s?SUSE Linux Enterprise Server.*?$target_version\s+$arch/m,
        select_id => qr/\[num\/q\]:/m,
        continue => qr/^Continue\? \[y/m,
        notification => qr/^View the notifications now\? \[y\/n\] \(n\):/m,
    };

    select_console 'root-console';

    # Install suseconnect-ng for Leap because the package is not installed by default.
    zypper_call("in suseconnect-ng") if (get_var("ISO") =~ /Leap/);

    # Register openSUSE Leap against SCC; Leap can not be registered against ProxySCC, it is not available on ProxySCC.
    assert_script_run("SUSEConnect -r " . get_var("SCC_REGCODE"), timeout => 60) if (get_var("ISO") =~ /Leap/);

    assert_script_run("echo 'url: " . get_var('SCC_URL') . "' > /etc/SUSEConnect") if get_var('SCC_URL');

    my $allow_vendor_change = (get_var("ISO") =~ /Leap/) ? '--allow-vendor-change' : '';
    script_run("(zypper migration $allow_vendor_change; echo $zypper_done) |& tee /dev/$serialdev", 0);

    my $match = wait_serial($zypper_prompts->{migration_target}, 120)
      || die "Target version $target_version was not found.";

    my ($target_id) = $match =~ $zypper_prompts->{migration_target}
      or die "Target id was not found";

    wait_serial($zypper_prompts->{select_id}, 60) || die "ID selection prompt not found";
    enter_cmd $target_id;
    save_screenshot;

    wait_serial($zypper_prompts->{continue}, 120) || die "Continue prompt was not found";
    enter_cmd "y";

    my $res = wait_serial([$zypper_prompts->{notification}, $done_re], 900)
      || die "Timed out waiting for zypper migration prompt or completion";

    if ($res =~ $zypper_prompts->{notification}) {
        enter_cmd "";
        wait_serial($done_re, 60) || die "zypper migration completion was not found";
    }

    select_console('root-console', await_console => 0);
    power_action('reboot', textmode => 1);
    $self->wait_boot(textmode => 1, bootloader_time => 300);
}

sub post_fail_hook {
    my $self = shift;

    select_serial_terminal;
    script_run("pkill zypper");
    upload_logs '/var/log/zypper.log';
    upload_solvertestcase_logs();
    $self->SUPER::post_fail_hook;
}

sub test_flags {
    return {milestone => 1};
}

1;
