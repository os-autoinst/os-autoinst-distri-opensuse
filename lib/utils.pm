# Copyright 2015-2025 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package utils;

use base Exporter;
use Exporter;

use strict;
use warnings;
use testapi qw(is_serial_terminal :DEFAULT);
use lockapi 'mutex_wait';
use version_utils qw(is_sle_micro is_microos is_krypton_argon is_leap is_leap_micro is_public_cloud is_sle is_sle12_hdd_in_upgrade is_storage_ng is_jeos package_version_cmp is_transactional is_bootloader_grub2_bls is_bootloader_sdboot is_bootloader_grub2);
use Carp qw(croak);
use Utils::Architectures;
use Utils::Systemd qw(systemctl disable_and_stop_service);
use Utils::Backends;
use Mojo::UserAgent;
use zypper qw(wait_quit_zypper);
use Storable qw(dclone);
use File::Basename;
use security::config;
use JSON;
use Scalar::Util qw(refaddr);
use LWP::Simple;
use LWP::UserAgent;
use Data::Dumper;

our @EXPORT = qw(
  check_console_font
  clear_console
  type_string_slow
  type_string_very_slow
  type_string_slow_extended
  enter_cmd_slow
  enter_cmd_very_slow
  save_svirt_pty
  type_line_svirt
  integration_services_check
  integration_services_check_ip
  unlock_if_encrypted
  get_netboot_mirror
  zypper_call
  zypper_enable_install_dvd
  zypper_ar
  zypper_version_cmp
  fully_patch_system
  handle_patch_11sp4_zvm
  ssh_fully_patch_system
  minimal_patch_system
  parse_zypper_table
  zypper_search
  zypper_repos
  zypper_patches
  zypper_install_available
  set_zypper_lock_timeout
  unlock_bootloader
  is_boot_encrypted
  need_unlock_after_bootloader
  is_bridged_networking
  set_bridged_networking
  assert_screen_with_soft_timeout
  quit_packagekit
  wait_for_purge_kernels
  systemctl
  addon_decline_license
  addon_license
  addon_products_is_applicable
  noupdatestep_is_applicable
  installwithaddonrepos_is_applicable
  random_string
  handle_emergency
  handle_grub_zvm
  handle_untrusted_gpg_key
  service_action
  assert_gui_app
  get_root_console_tty
  get_x11_console_tty
  OPENQA_FTP_URL
  OPENQA_HTTP_URL
  IN_ZYPPER_CALL
  arrays_differ
  arrays_subset
  ensure_serialdev_permissions
  assert_and_click_until_screen_change
  exec_and_insert_password
  shorten_url
  reconnect_mgmt_console
  check_nm_connectivity
  restart_network
  set_hostname
  show_tasks_in_blocked_state
  show_oom_info
  svirt_host_basedir
  disable_serial_getty
  script_retry
  script_run_interactive
  create_btrfs_subvolume
  create_raid_loop_device
  file_content_replace
  ensure_ca_certificates_suse_installed
  is_efi_boot
  install_patterns
  common_service_action
  ensure_service_disabled
  script_output_retry
  validate_script_output_retry
  get_secureboot_status
  assert_secureboot_status
  susefirewall2_to_firewalld
  permit_root_ssh
  permit_root_ssh_in_sol
  cleanup_disk_space
  package_upgrade_check
  remount_tmp_if_ro
  detect_bsc_1063638
  script_start_io
  script_finish_io
  handle_screen
  define_secret_variable
  write_sut_file
  ping_size_check
  is_ipxe_boot
  is_uefi_boot
  is_usb_boot
  is_systemd_boot
  is_esp_system
  find_esp_mount_point
  remove_efiboot_entry
  empty_usb_disks
  upload_y2logs
  enable_persistent_kernel_log
  enable_console_kernel_log
  ensure_testuser_present
  is_disk_image
  is_ipxe_with_disk_image
  is_reboot_needed
  install_extra_packages
  render_autoinst_url
  is_agama_guest
  upload_folders
  cmd_run
  assert_cmd_run
  parse_json
  inspect_existing_issue
  dump_tasktrace
  show_all_disks
  render_scc_url
  query_installed_packages
  remove_installed_packages
);

our @EXPORT_OK = qw(
  download_script
);

=head1 SYNOPSIS

Main file for all kind of functions
=cut

# USB kbd in raw mode is rather slow and QEMU only buffers 16 bytes, so
# we need to type very slowly to not lose keypresses.

# arbitrary slow typing speed for bootloader prompt when not yet scrolling
use constant SLOW_TYPING_SPEED => 13;

# type even slower towards the end to ensure no keybuffer overflow even
# when scrolling within the boot command line to prevent character
# mangling
use constant VERY_SLOW_TYPING_SPEED => 4;

# openQA internal ftp server url
our $OPENQA_FTP_URL = "ftp://openqa.suse.de";

# openQA internal http server url
our $OPENQA_HTTP_URL = "http://openqa.suse.de/assets/repo";

# set flag IN_ZYPPER_CALL in zypper_call and unset when leaving
our $IN_ZYPPER_CALL = 0;

# seconds between SIGTERM and SIGKILL when zypper_call runs zypper under timeout
my $ZYPPER_KILL_GRACE = 60;

=head2 save_svirt_pty

 save_svirt_pty();

Save the pty device within the svirt shell session so that we can refer to the
correct pty pointing to the first tty, e.g. for password entry for encrypted
partitions and rewriting the network definition of zKVM instances.

Does B<not> work on B<Hyper-V>.
=cut

sub save_svirt_pty {
    return if check_var('VIRSH_VMM_FAMILY', 'hyperv');
    my $name = console('svirt')->name;
    enter_cmd "pty=`virsh ttyconsole $name`";
    wait_still_screen 1;
    enter_cmd "echo \$pty";
}

=head2 type_line_svirt

 type_line_svirt($string [, expect => $expect] [, timeout => $timeout] [, fail_message => $fail_message]);

Sends C<$string> to the svirt terminal, waits up to C<$timeout> seconds
and expects C<$expect> to be returned on the terminal if C<$expect> is set.
If the expected text is not found, it will fail with C<$fail_message>.

=cut

sub type_line_svirt {
    my ($string, %args) = @_;
    enter_cmd "echo $string > \$pty";
    if ($args{expect}) {
        wait_serial($args{expect}, $args{timeout}) || die $args{fail_message} // 'expected \'' . $args{expect} . '\' not found';
    }
}

=head2 unlock_zvm_disk

 unlock_zvm_disk($console);

Unlock the zvm disk if needed.
C<$console> should be set to C<console('x3270')>.
C<$testapi::password> will be used as password.

=cut

sub unlock_zvm_disk {
    my ($console) = @_;
    my $password = check_var('SYSTEM_ROLE', 'Common_Criteria') ? $security::config::strong_password : $testapi::password;
    eval { $console->expect_3270(output_delim => 'Please enter passphrase', timeout => 30) };
    if ($@) {
        diag 'No passphrase asked, continuing';
    }
    else {
        $console->sequence_3270("String(\"$password\")", "ENTER");
        diag 'Passphrase entered';
    }

}

=head2 handle_grub_zvm

 handle_grub_zvm($console);

Make sure that grub was started and send four enter keys to boot the system.
C<$console> should be set to C<console('x3270')>.

TODO: Add support for GRUB_BOOT_NONDEFAULT, GRUB_SELECT_FIRST_MENU, GRUB_SELECT_SECOND_MENU,
see boot_grub_item()
=cut

sub handle_grub_zvm {
    my ($console) = @_;
    eval { $console->expect_3270(output_delim => 'GNU GRUB', timeout => 60); };
    if ($@) {
        diag 'Could not find GRUB screen, continuing nevertheless, trying to boot';
    }
    else {
        $console->sequence_3270("ENTER", "ENTER", "ENTER", "ENTER");
    }
}

=head2 handle_untrusted_gpg_key

 handle_untrusted_gpg_key();

This function is used during the installation.
Check if a previous needle match included the tag C<import-known-untrusted-gpg-key>.
If yes, import the key, otherwise don't.

=cut

sub handle_untrusted_gpg_key {
    if (match_has_tag('import-known-untrusted-gpg-key')) {
        record_info('Import', 'Known untrusted gpg key is imported');
        wait_screen_change { send_key 'alt-t'; send_key 'alt-y' };    # import/yes, depending on variant
    }
    else {
        record_info('Cancel import', 'Untrusted gpg key is NOT imported');
        wait_screen_change { send_key 'alt-c'; send_key 'spc' };    # cancel/no, depending on variant
    }
}

=head2 integration_services_check_ip

 integration_services_check_ip();

Check that guest IP address that host and guest see is the same.
Die, if this is not the case.

=cut

sub integration_services_check_ip {
    # Host-side of Integration Services
    my $vmname = console('svirt')->name;
    my $ips_host_pov;
    if (check_var('VIRSH_VMM_FAMILY', 'hyperv')) {
        (undef, $ips_host_pov) = console('svirt')->run_cmd(
            'powershell -Command "Get-VM ' . $vmname . ' | Get-VMNetworkAdapter | Format-Table -HideTableHeaders IPAddresses"', wantarray => 1);
    }
    elsif (check_var('VIRSH_VMM_FAMILY', 'vmware')) {
        (undef, $ips_host_pov) = console('svirt')->run_cmd(
            "set -x; vmid=\$(vim-cmd vmsvc/getallvms | awk '/$vmname/ { print \$1 }');" .
              "if [ \$vmid ]; then vim-cmd vmsvc/get.guest \$vmid | awk '/ipAddress/ {print \$3}' " .
              "| head -n1 | sed -e 's/\"//g' | sed -e 's/,//g'; fi", domain => 'sshVMwareServer', wantarray => 1);
    }
    $ips_host_pov =~ m/(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})/;
    $ips_host_pov = $1;
    # Guest-side of Integration Services
    my $ips_guest_pov = script_output("default_iface=\$(awk '\$2 == 00000000 { print \$1 }' /proc/net/route); ip addr show dev \"\$default_iface\" | awk '\$1 == \"inet\" { sub(\"/.*\", \"\", \$2); print \$2 }'");
    record_info('IP (host)', $ips_host_pov);
    record_info('IP (guest)', $ips_guest_pov);
    die "ips_host_pov=<$ips_host_pov> ips_guest_pov=<$ips_guest_pov>" if $ips_host_pov ne $ips_guest_pov;
    die 'Client nor host see IP address of the VM' unless $ips_host_pov;
}

=head2 integration_services_check

 integration_services_check();

Make sure integration services (e.g. kernel modules, utilities, services)
are present and in working condition.

=cut

sub integration_services_check {
    if (check_var('VIRSH_VMM_FAMILY', 'hyperv')) {
        if (script_run('rpmquery hyper-v') != 0) {
            record_soft_failure("Workaround for bsc#1257498");
            zypper_call('in hyper-v');
            systemctl('enable --now hv_kvp_daemon.service', timeout => 180);
            systemctl('enable --now hv_vss_daemon.service', timeout => 180);
        }
    }
    elsif (check_var('VIRSH_VMM_FAMILY', 'vmware')) {
        if (script_run('rpmquery open-vm-tools') != 0) {
            record_soft_failure("Workaround for bsc#1257498");
            zypper_call('in open-vm-tools');
            systemctl('enable --now vmtoolsd', timeout => 180);
            systemctl('enable --now vgauthd', timeout => 180);
        }
    }
    integration_services_check_ip();
    if (check_var('VIRSH_VMM_FAMILY', 'hyperv')) {
        # Guest-side of Integration Services
        assert_script_run('rpmquery hyper-v');
        assert_script_run('rpmverify hyper-v');
        my $base = is_jeos() ? '-base' : '';
        # Check Hyper-V drivers: may be builtin or loaded as modules depending on kernel
        for my $module (qw(utils netvsc storvsc vmbus)) {
            assert_script_run("modinfo hv_$module");
            if (script_run("modinfo -F filename hv_$module | grep -qF '(builtin)'") == 0) {
                record_info("hv_$module", "Module is built into the kernel");
            } else {
                assert_script_run("rpmquery -l kernel-default$base | grep hv_${module}.ko");
                assert_script_run("lsmod | grep hv_$module");
            }
        }
        # 'hv_balloon' need not to be loaded
        assert_script_run('modinfo hv_balloon');
        systemctl('is-active hv_kvp_daemon.service');
        systemctl('is-active hv_vss_daemon.service');
        # 'Guest Services' are not enabled by default on our VMs
        assert_script_run('systemctl list-unit-files | grep hv_fcopy_daemon.service');
    }
    elsif (check_var('VIRSH_VMM_FAMILY', 'vmware')) {
        assert_script_run('rpmquery open-vm-tools');
        assert_script_run('rpmquery open-vm-tools-desktop') unless check_var('DESKTOP', 'textmode');
        assert_script_run('modinfo vmw_vmci');
        systemctl('is-active vmtoolsd');
        systemctl('is-active vgauthd');
    }
}

=head2 unlock_if_encrypted

 unlock_if_encrypted([check_typed_password => $check_typed_password]);

Check whether the system under test has an encrypted partition and attempts to unlock it.
C<$check_typed_password> will default to C<0>.

=cut

sub unlock_if_encrypted {
    my (%args) = @_;
    $args{check_typed_password} //= 0;
    my $password = check_var('SYSTEM_ROLE', 'Common_Criteria') ? $security::config::strong_password : $testapi::password;
    return unless get_var("ENCRYPT");
    record_info("Attempting to unlock disk");

    if (get_var('S390_ZKVM')) {
        select_console('svirt');
        save_svirt_pty;

        # enter passphrase twice (before grub and after grub) if full disk is encrypted
        if (get_var('FULL_LVM_ENCRYPT')) {
            wait_serial("Please enter passphrase for disk.*", 300);
            type_line_svirt "$password";
        }
        wait_serial('GNU GRUB') || diag 'Could not find GRUB screen, continuing nevertheless, trying to boot';
        type_line_svirt '', expect => "Please enter passphrase for disk.*", timeout => 100, fail_message => 'Could not find "enter passphrase" prompt';
        type_line_svirt "$password";
    }    # Handle zVM scenario
    elsif (is_backend_s390x) {
        my $console = console('x3270');
        # Enter password before GRUB if boot is encrypted
        # Boot partition is always encrypted, if not using expert partitioner with
        # separate unencrypted boot
        unlock_zvm_disk($console) unless get_var('UNENCRYPTED_BOOT');
        handle_grub_zvm($console);
        unlock_zvm_disk($console);
    }
    else {
        assert_screen("encrypted-disk-password-prompt", 200);
        type_password $password;
        save_screenshot;
        if ($args{check_typed_password}) {
            unless (check_screen "encrypted_disk-typed_password", 30) {
                record_info("Invalid password", "Not all password characters were typed successfully, retyping");
                send_key "backspace" for (0 .. 9);
                type_password $password;
                assert_screen "encrypted_disk-typed_password";
            }
        }
        send_key "ret";
        wait_still_screen 15;
    }
}

=head2 clear_console

 clear_console();

C<ctrl-l> does not get queued up in buffer.
If this happens to fast, the screen would not be cleared.
So this function will simply type C<clear\n>.

=cut

sub clear_console {
    enter_cmd "clear";
}

=head2 assert_gui_app

 assert_gui_app($application [, install => $install] [, exec_param => $exec_param] [, remain => $remain]);

assert_gui_app (optionally installs and) starts an application, checks it started
and closes it again. It's the most minimalistic way to test a GUI application

Mandatory parameter: C<application> (the name of the application).

Optional parameters are:

 install: boolean
     Does the application have to be installed first? Especially
     on live images where we want to ensure the disks are complete
     the parameter should not be set to true - otherwise we might
     mask the fact that the app is not on the media.

 exec_param: string
     When calling the application, pass this parameter on the command line.

 remain: boolean
     If set to true, do not close the application when tested it is
     running. This can be used if the application shall be tested further.

=cut

sub assert_gui_app {
    my ($application, %args) = @_;
    ensure_installed($application) if $args{install};
    my $params = $args{exec_param} ? " $args{exec_param}" : '';
    x11_start_program($application . $params, target_match => "test-$application-started");
    send_key "alt-f4" unless $args{remain};
}

=head2 check_console_font

 check_console_font();

Check the console font using a needle.

13.2, Leap 42.1, SLE12 GA&SP1 have problems with setting up the
console font, we need to call systemd-vconsole-setup to workaround
that.

=cut

sub check_console_font {
    # Does not make sense on ssh-based consoles
    return if get_var('BACKEND', '') =~ /ipmi|spvm|pvm_hmc/;
    # we do not await the console here, as we have to expect the font to be broken
    # for the needle to match, for migration, need wait root console
    my $flavor = get_var('FLAVOR');
    select_console('root-console', await_console => ($flavor =~ /Migration/) ? 1 : 0);

    # if this command failed, we're not in a console (e.g. in a svirt
    # ssh connection) and don't see the console font but the local
    # xterm font - no reason to change
    return if script_run 'showconsolefont';
    assert_screen [qw(broken-console-font correct-console-font)];
    if (match_has_tag 'broken-console-font') {
        assert_script_run("/usr/lib/systemd/systemd-vconsole-setup");
        assert_screen 'correct-console-font';
    }
}

=head2 type_string_slow_extended

 type_string_slow_extended($string);

Enable additional arguments for nested calls of C<wait_still_screen>.

=cut

sub type_string_slow_extended {
    my ($string) = @_;
    type_string($string, max_interval => SLOW_TYPING_SPEED, wait_still_screen => 0.05, timeout => 5, similarity_level => 38);
}

=head2 type_string_slow

 type_string_slow($string);

Typing a string with C<SLOW_TYPING_SPEED> to avoid losing keys.

=cut

sub type_string_slow {
    my ($string) = @_;

    type_string $string, max_interval => SLOW_TYPING_SPEED;
}

=head2 type_string_very_slow

 type_string_very_slow($string);

Typing a string even slower with C<VERY_SLOW_TYPING_SPEED>.

The bootloader prompt line is very delicate with typing especially when
scrolling. We are typing very slow but this could still pose problems
when the worker host is utilized so better wait until the string is
displayed before continuing
For the special winter grub screen with moving penguins
C<wait_still_screen> does not work so we just revert to sleeping a bit
instead of waiting for a still screen which is never happening. Sleeping
for 3 seconds is less waste of time than waiting for the
C<wait_still_screen> to timeout, especially because C<wait_still_screen> is
also scaled by C<TIMEOUT_SCALE> which we do not need here.

=cut

sub type_string_very_slow {
    my ($string) = @_;

    type_string $string, max_interval => VERY_SLOW_TYPING_SPEED;

    if (get_var('WINTER_IS_THERE')) {
        sleep 3;
    }
    else {
        wait_still_screen(1, 3);
    }
}

=head2 enter_cmd_slow

 enter_cmd_slow($cmd);

Enter a command with C<SLOW_TYPING_SPEED> to avoid losing keys.

=cut

sub enter_cmd_slow {
    my ($cmd) = @_;

    enter_cmd $cmd, max_interval => SLOW_TYPING_SPEED;
}

=head2 enter_cmd_very_slow

 enter_cmd_very_slow($cmd);

Enter a command even slower with C<VERY_SLOW_TYPING_SPEED>. Compare to
C<type_string_very_slow>.

=cut

sub enter_cmd_very_slow {
    my ($cmd) = @_;

    enter_cmd $cmd, max_interval => VERY_SLOW_TYPING_SPEED;
    wait_still_screen(1, 3);
}


=head2 get_netboot_mirror

 get_netboot_mirror();

Return the mirror URL eg from the C<MIRROR_HTTP> var if C<INSTALL_SOURCE> is set to C<http>.

=cut

sub get_netboot_mirror {
    my $m_protocol = get_var('INSTALL_SOURCE', 'http');
    return get_var('MIRROR_' . uc($m_protocol));
}

=head2 zypper_call

 zypper_call($command [, exitcode => $exitcode] [, timeout => $timeout] [, log => $log] [, dumb_term => $dumb_term]);

Function wrapping 'zypper -n' with allowed return code, timeout and logging facility.
First parammeter is required command, all others are named and provided as hash
for example:

 zypper_call("up", exitcode => [0,102,103], log => "zypper.log");

 # up        --> zypper -n up --> update system
 # exitcode  --> allowed return code values
 # log       --> capture log and store it in zypper.log
 # dumb_term --> pipes through cat if set to 1 and log is not set. This is a  workaround
 #               to get output without any ANSI characters in zypper before 1.14.1. See boo#1055315.

C<dumb_term> will default to C<is_serial_terminal()>.

C<retry_on_timeout> is the number of extra attempts after zypper timed out, it defaults to C<0> (die on timeout).
When set, zypper runs under C<timeout -k 60> inside the SUT so the shell prompt is back after a timeout. Before the next
attempt, C<zypper_call> waits for C<zypper> and C<zypp-rpm> to exit (it never kills a running rpm transaction) and sets
C<ZYPP_LOCK_TIMEOUT> to 120 seconds unless already set. It dies after the last attempt. Best used for C<ref>, C<ar> and
other short operations, not for long running commit phases. Ignored if C<timeout> is not available on the SUT.

On maintenance flavors (C<FLAVOR> contains C<-Updates>, C<-Incidents> or C<-Increments>), C<zypper_call> retries
exit codes 8, 105, 106, 139 and 141 up to 5 attempts in total and records a soft failure for each retry
(poo#52319). These codes usually come from network problems. Exit code 4 is retried on every flavor; only flavors
ending in C<-Updates> or C<-Incidents> record the soft failure.
=cut

sub zypper_call {
    my $command = shift;
    my %args = @_;
    my $allow_exit_codes = $args{exitcode} || [0];
    my $timeout = $args{timeout} || 700;
    my $retry_on_timeout = $args{retry_on_timeout} // 0;
    my $log = $args{log};
    my $var = $args{tmpfs} ? '/var' : '';
    my $dumb_term = $args{dumb_term} // is_serial_terminal;
    my $check_typing = is_serial_terminal ? '0' : '1';

    my $printer = $log ? "| tee $var/tmp/$log" : $dumb_term ? '| cat' : '';
    die 'Exit code is from PIPESTATUS[0], not grep' if $command =~ /^((?!`).)*\| ?grep/;

    $IN_ZYPPER_CALL = 1;
    # Retrying workarounds
    my $ret;
    my $search_conflicts = 'awk \'BEGIN {print "Processing conflicts - ",NR; group=0}
                    /Solverrun finished with an ERROR/,/statistics/{ print group"|",
                    $0; if ($0 ~ /statistics/ ){ print "EOL"; group++ }; }\'\
                    /var/log/zypper.log
                    ';
    my $use_timeout = 0;
    if ($retry_on_timeout > 0) {
        $use_timeout = script_run('command -v timeout >/dev/null') == 0;
        record_info('zypper_call', 'timeout command not found, retry_on_timeout ignored') unless $use_timeout;
    }
    my $timeout_retries = 0;
    for (1 .. 5) {
        my $zypper = "zypper -n $command $printer";
        my $script_timeout = $timeout;
        if ($use_timeout) {
            my $env = $timeout_retries ? 'ZYPP_LOCK_TIMEOUT=${ZYPP_LOCK_TIMEOUT:-120} ' : '';
            $zypper = "${env}timeout -k $ZYPPER_KILL_GRACE $timeout zypper -n $command $printer";
            $script_timeout += $ZYPPER_KILL_GRACE + 30;
        }
        $ret = script_run("$zypper; ( exit \${PIPESTATUS[0]} )", $script_timeout, check_typing_cmd => $check_typing);
        die "zypper did not finish in $timeout seconds" unless defined($ret);
        if ($use_timeout && ($ret == 124 || $ret == 137)) {
            last if $timeout_retries >= $retry_on_timeout;
            die "zypper or zypp-rpm still running after zypper timed out, cannot retry safely" unless _wait_for_zypper_exit();
            $timeout_retries++;
            record_info("Retry $timeout_retries/$retry_on_timeout", "'zypper -n $command' did not finish in $timeout seconds");
            next;
        }
        if ($ret == 4) {
            if (script_run('grep "Error code.*502" /var/log/zypper.log') == 0) {
                die 'According to bsc#1070851 zypper should automatically retry internally. Bugfix missing for current product?';
            }
            elsif (get_var('WORKAROUND_PREINSTALL_CONFLICT')) {
                record_soft_failure('poo#113033 Workaround maintenance package preinstall conflict, job cloned with WORKAROUND_PREINSTALL_CONFLICT');
                script_run q(zypper -n rm $(awk '/conflicts with/ {print$7}' /var/log/zypper.log|uniq));
                next;
            }
            elsif (script_run('grep "Solverrun finished with an ERROR" /var/log/zypper.log') == 0) {
                my $conflicts = script_output($search_conflicts);
                record_info("Conflict", $conflicts, result => 'fail');
                diag "Package conflicts found, not retrying anymore" if $conflicts;
                last;
            }
            next unless get_var('FLAVOR', '') =~ /-(Updates|Incidents)$/;
        }
        if (get_var('FLAVOR', '') =~ /-(Updates|Incidents|Increments)/ && ($ret == 4 || $ret == 8 || $ret == 105 || $ret == 106 || $ret == 139 || $ret == 141)) {
            if (script_run('grep "Exiting on SIGPIPE" /var/log/zypper.log') == 0) {
                record_soft_failure 'Zypper exiting on SIGPIPE received during package download bsc#1145521';
            }
            else {
                record_soft_failure 'Retry due to network problems poo#52319';
            }
            next;
        }
        last;
    }

    if ($use_timeout && ($ret == 124 || $ret == 137)) {
        upload_logs('/var/log/zypper.log', failok => 1);
        die "'zypper -n $command' did not finish in $timeout seconds after " . ($timeout_retries + 1) . ' attempt(s)';
    }

    # log all install and remove actions for later use by tests/console/zypper_log_packages.pm
    my @packages = split(" ", $command);
    my $dry_run = 0;
    for (my $i = 0; $i < scalar(@packages); $i++) {
        if ($packages[$i] eq "--root" || $packages[$i] eq "-R") {
            splice(@packages, $i, 2);
        }
        elsif ($packages[$i] eq "--name" || $packages[$i] eq "-n") {
            splice(@packages, $i, 2);
        }
        elsif ($packages[$i] eq "--from") {
            splice(@packages, $i, 2);
        }
        elsif ($packages[$i] eq "--repo" || $packages[$i] eq "-r") {
            splice(@packages, $i, 2);
        }
        elsif ($packages[$i] eq "--download") {
            splice(@packages, $i, 2);
        }
        elsif ($packages[$i] eq "--dry-run" || $packages[$i] eq "--download-only" || $packages[$i] eq '-d') {
            $dry_run = 1;
        }
        elsif ($packages[$i] eq "--solver-focus") {
            splice(@packages, $i, 2);
        }
    }
    @packages = grep(/^[^-]/, @packages);
    my $zypper_action = shift(@packages);
    $zypper_action = "install" if ($zypper_action eq "in");
    $zypper_action = "remove" if ($zypper_action eq "rm");
    if ($zypper_action =~ m/^(install|remove)$/ && !$dry_run) {
        push(@{$testapi::distri->{zypper_packages}}, {
                raw_command => $command,
                action => $zypper_action,
                packages => \@packages,
                return_code => $ret,
                test => {
                    module => $autotest::current_test->{name},
                    category => $autotest::current_test->{category}
                }
        });
    }

    upload_logs("$var/tmp/$log") if $log;

    unless (grep { $_ == $ret } @$allow_exit_codes) {
        upload_logs('/var/log/zypper.log');
        my $msg = "'zypper -n $command' failed with code $ret";
        if ($ret == 104) {
            $msg .= " (ZYPPER_EXIT_INF_CAP_NOT_FOUND)\n\nRelated zypper logs:\n";
            script_run('tac /var/log/zypper.log | grep -F -m1 -B100000 "Hi, me zypper" | tac | grep \'\(SolverRequester.cc\|THROW\|CAUGHT\)\' > /tmp/z104.txt');
            $msg .= script_output('cat /tmp/z104.txt');
        }
        elsif ($ret == 107) {
            $msg .= " (ZYPPER_EXIT_INF_RPM_SCRIPT_FAILED)\n\nRelated zypper logs:\n";
            script_run('tac /var/log/zypper.log | grep -F -m1 -B100000 "Hi, me zypper" | tac | grep \'RpmPostTransCollector.cc(executeScripts):.* scriptlet failed, exit status\' > /tmp/z107.txt');
            $msg .= script_output('cat /tmp/z107.txt') . "\n\n";
        }
        else {
            script_run('tac /var/log/zypper.log | grep -F -m1 -B100000 "Hi, me zypper" | tac | grep \'Exception.cc\' > /tmp/zlog.txt');
            $msg .= "\n\nRelated zypper logs:\n";
            $msg .= script_output('cat /tmp/zlog.txt');
        }
        die $msg;
    }
    $IN_ZYPPER_CALL = 0;
    return $ret;
}


# Wait for a timed out zypper and its zypp-rpm child to exit, never kill them. Returns true if both are gone.
sub _wait_for_zypper_exit {
    my $wait = q{sh -c 'while pgrep -x "zypper|zypp-rpm" >/dev/null; do sleep 1; done'};
    return 1 if script_run("timeout 120 $wait", 150) == 0;
    return 0 if script_run('pgrep -x zypp-rpm >/dev/null') != 0;
    record_info('zypp-rpm running', 'rpm transaction still in progress, waiting up to 300 more seconds');
    return script_run("timeout 300 $wait", 330) == 0;
}

=head2 zypper_enable_install_dvd

 zypper_enable_install_dvd();

Enables the install DVDs if they were used during the installation.

=cut

sub zypper_enable_install_dvd {
    # If DVD Packages is used we need to (re-)enable the local repos
    # see FATE#325541
    zypper_call('mr -e -l') if (is_sle('15+') and (get_var('ISO_1', '') =~ /SLE-.*-Packages-.*\.iso/ || check_var('FLAVOR', 'Full') || ((get_required_var('FLAVOR') =~ /Migration/) && get_var('MEDIA_UPGRADE', '')) || get_var('ISO', '') =~ /SLE-.*-Full-.*\.iso/));
    zypper_call 'ref', retry_on_timeout => 1;
}

=head2 zypper_ar

 zypper_ar($url, [ name => NAME ], [ priority => N ]);

Add repository (with C<zypper ar>) unless it's already repo C<$name> already added
and refresh repositories.

Options:

C<$name> alias for repository, optional
When used, additional check if repo not yet exists is done, and adding
only if it doesn't exist. Also zypper ref is run only on this repository.
NOTE: if not used, $url must be a URI pointing to a .repo file.

C<$no_gpg_check> pass --no-gpgcheck for repos with not valid GPG key, optional

C<$priority> set repo priority, optional

C<$params> other ar subcommand parameters, optional

Examples:

 zypper_ar('http://dist.nue.suse.com/ibs/QA:/Head/SLE-15-SP1', name => 'qa-head);
 zypper_ar('https://download.opensuse.org/repositories/devel:/kubic/openSUSE_Tumbleweed/devel:kubic.repo', no_gpg_check => 1, priority => 90);

=cut

sub zypper_ar {
    my ($url, %args) = @_;
    my $name = $args{name} // '';
    my $priority = $args{priority} // undef;
    my $params = $args{params} // '';
    my $no_gpg_check = $args{no_gpg_check} // '';

    $no_gpg_check = $no_gpg_check ? "--no-gpgcheck" : "";
    my $prioarg = defined($priority) && !is_sle('<=12') ? "-p $priority" : "";
    my $cmd_ar = "--gpg-auto-import-keys ar -f $prioarg $no_gpg_check $params $url";
    my $cmd_mr = "mr $prioarg $url";
    my $cmd_ref = "--gpg-auto-import-keys ref";

    # repo file
    if (!$name) {
        zypper_call($cmd_ar);
        zypper_call($cmd_mr) if defined($priority) && is_sle('<12');
        return zypper_call($cmd_ref, retry_on_timeout => 1);
    }

    # URI alias
    my $out = script_output("LC_ALL=C zypper lr $name 2>&1", proceed_on_failure => 1);
    if ($out =~ /Repository.*$name.*not found/i) {
        zypper_call("$cmd_ar $name");
        zypper_call($cmd_mr) if $priority && is_sle('<12');
        return zypper_call("$cmd_ref --repo $name", retry_on_timeout => 1);
    }
}


=head2 zypper_version_cmp

 zypper_version_cmp($ver1, $ver2);

Compare the versions supplied as arguments and tell whether version1 is
older or newer than version2 or the two version strings match.

The default output is in human-friendly form. If --terse global option is used,
the result is an integer number, negative/positive if version1 is older/newer
than version2, zero if they match.

=cut

sub zypper_version_cmp {
    my ($ver1, $ver2) = @_;
    my ($ret, $output) = cmd_run("zypper --terse vcmp $ver1 $ver2");
    die "Zypper cannot compare $ver1 and $ver2" unless defined($ret) && grep { $_ == $ret } (0, 11, 12);
    chomp($output);
    die "Invalid zypper output: $output" unless $output =~ m/^-?[01]$/;
    return $output;
}

=head2 fully_patch_system

 fully_patch_system();

Run C<zypper patch> twice. The first run will update the package manager,
the second run will update the system.

=cut

sub fully_patch_system {
    my (%args) = @_;
    my $trup_call_timeout = $args{trup_call_timeout} // '1800';
    # special handle for 11-SP4 s390 install
    if (is_sle('=11-SP4') && is_s390x && is_backend_s390x) {
        # first run, possible update of packager -- exit code 103
        zypper_call('patch --with-interactive -l', exitcode => [0, 102, 103], timeout => 3000);
        handle_patch_11sp4_zvm();
        return;
    }

    my $ret = 1;
    if (is_transactional) {
        # Update the package manager first, then continue patching in the same
        # snapshot so a single reboot applies both. The second patch runs with
        # the updated package manager from the snapshot (bsc#1216504).
        transactional::trup_call('patch', timeout => $trup_call_timeout);
        transactional::trup_call('--continue patch', timeout => $trup_call_timeout);
        transactional::reboot_on_changes();
        return;
    } else {
        # Repeatedly call zypper patch until it returns something other than 103 (package manager updates)
        # Add -q to reduce the unnecessary log output.
        # Reduce the pressure of serial port when running hyperv test with sle15.
        # poo#115454
        my $zypp_opt = check_var('VIRSH_VMM_FAMILY', 'hyperv') ? '-q' : '';
        for (1 .. 3) {
            $ret = zypper_call("$zypp_opt patch --with-interactive -l", exitcode => [0, 4, 102, 103], timeout => 6000);
            last if $ret != 103;
        }
    }
    if (($ret == 4) && is_sle('>=12') && is_sle('<15')) {
        record_soft_failure 'bsc#1176655 openQA test fails in patch_sle - binutils-devel-2.31-9.29.1.aarch64 requires binutils = 2.31-9.29.1';
        my $para = '';
        $para = '--force-resolution' if get_var('FORCE_DEPS');
        $ret = zypper_call("patch --with-interactive -l $para", exitcode => [0, 102], timeout => 6000);
        save_screenshot;
    }

    die "Zypper failed with $ret" if ($ret != 0 && $ret != 102);
    return $ret;
}

sub _ssh_fully_patch_system_upload_solver {
    my ($remote) = @_;
    script_run("ssh $remote 'tar -czvf /tmp/solver.tar.gz /var/log/zypper.solverTestCase /var/log/zypper.log'");
    script_run("scp $remote:/tmp/solver.tar.gz /tmp/solver.tar.gz");
    upload_logs('/tmp/solver.tar.gz', failok => 1);
}

sub _ssh_fully_patch_system_run_patch {
    my (%args) = @_;
    my $remote = $args{remote};
    my $timeout = $args{timeout};
    my $label = $args{label};
    my $accept_codes = $args{accept_codes};
    my $instance = $args{instance};

    my $t0 = time();
    my $cmd;
    my $ret;

    if ($instance) {
        $cmd = "patch --with-interactive -l";
        # Lazy require to avoid a circular `use` loop at compile time
        # (publiccloud::zypper -> transactional -> utils).
        require publiccloud::zypper;
        $ret = publiccloud::zypper::pc_pkg_call($instance, $cmd, exitcode => $accept_codes, timeout => $timeout);
    }
    else {
        $cmd = "ssh $remote 'sudo zypper -n patch --with-interactive -l'";
        $ret = script_run($cmd, $timeout);
    }
    record_info('zypper patch', "$label took " . (time() - $t0) . "s (exit $ret)");
    return $ret;
}

=head2 ssh_fully_patch_system

 ssh_fully_patch_system($host);

Connect to the remote host C<$host> using ssh and update the system by
running C<zypper patch> twice. The first run will update the package manager,
the second run will update the system.

=cut

sub ssh_fully_patch_system {
    my ($remote, $instance) = @_;

    # First run — allow 103 (zypper updated itself)
    _ssh_fully_patch_system_run_patch(
        instance => $instance,
        remote => $remote,
        timeout => 1500,
        label => 'zypper patch (first run)',
        accept_codes => [0, 102, 103]
    );

    # Second run — system update, only 0/102 allowed
    _ssh_fully_patch_system_run_patch(
        instance => $instance,
        remote => $remote,
        timeout => 6000,
        label => 'zypper patch (second run)',
        accept_codes => [0, 102]
    );
}

=head2 minimal_patch_system

 minimal_patch_system([version_variable => $version_variable]);

zypper doesn't offer --updatestack-only option before 12-SP1, use patch for sp0 to update packager
=cut

sub minimal_patch_system {
    my (%args) = @_;
    $args{version_variable} //= 'VERSION';
    if (is_sle('12-SP1+', get_var($args{version_variable}))) {
        zypper_call('patch --with-interactive -l --updatestack-only', exitcode => [0, 102, 103], timeout => 3000, log => 'minimal_patch.log');
    }
    else {
        zypper_call('patch --with-interactive -l', exitcode => [0, 102, 103], timeout => 3000, log => 'minimal_patch.log');
    }
}

=head2 parse_zypper_table

 parse_zypper_table($table);

Parse ASCII table generated by commands such as C<zypper search> into an array
of hashes. Pass the ASCII table in C<$table> as a single string. Column names
will be derived from the table header.

=cut

sub parse_zypper_table {
    my ($table) = @_;
    return [] unless defined $table;

    my @lines = split /\n/, $table;

    # Use the line above the "--+---" separator as the header. Lines before
    # the header (e.g. "[|]" progress spinners) can also contain "|".
    my $start = 0;
    for my $i (1 .. $#lines) {
        if ($lines[$i] =~ /^\s*-+(?:\+-+)+\s*$/) {
            $start = $i - 1;
            last;
        }
    }

    my @rows;
    for my $line (@lines[$start .. $#lines]) {
        next unless $line =~ /\|/;
        $line =~ s/^\s*(.*?)\s*$/$1/;
        push @rows, [split /\s*\|\s*/, $line, -1];
    }
    return [] unless @rows;

    my @header = map { s/\s+/_/gr } map { lc } @{shift @rows};

    my @ret;
    for my $row (@rows) {
        next if @$row < @header;
        my %tmp;
        @tmp{@header} = @$row;
        push @ret, \%tmp;
    }

    return \@ret;
}

=head2 zypper_search

 zypper_search($search_params);

Run C<zypper search> with given command line arguments and parse the output
into an array of hashes.

=cut

sub zypper_search {
    my $params = shift // '';

    my ($ret, $output) = cmd_run("zypper -n se $params");

    die 'zypper search failed unexpectedly'
      unless defined($ret) && ($ret == 0 || $ret == 104);
    my $rows = parse_zypper_table($output);
    for my $row (@$rows) {
        $row->{status} //= $row->{s} if exists $row->{s};
    }
    return $rows;
}

=head2 zypper_repos

 zypper_repos($params);

Run C<zypper repos> with given command line arguments and parse the output into
an array of hashes. Only table output is supported.

=cut

sub zypper_repos {
    my $params = shift // '';
    my $output = script_output("zypper lr $params");
    my $rows = parse_zypper_table($output);
    for my $row (@$rows) {
        $row->{order} //= $row->{'#'} if exists $row->{'#'};
    }
    return $rows;
}

=head2 zypper_patches

 zypper_patches($params);

Run C<zypper patches> with given command line arguments and parse the output
into an array of hashes.

=cut

sub zypper_patches {
    my $params = shift // '';
    my $cmd = is_sle('<12-SP2') ? 'pch' : 'lp -a';
    my $output = script_output("zypper $cmd $params", 300);
    return parse_zypper_table($output);
}

=head2

 zypper_install_available(@packages);

Install all available packages from the given list. Packages not found
in enabled repositories will be skipped. Package availability is tested
by exact name match.
=cut

sub zypper_install_available {
    my $packlist = join(' ', @_);
    my $result = zypper_search("-t package --match-exact $packlist");
    my @foundpacks = map { $_->{name} } @$result;

    return 0 unless @foundpacks;
    return zypper_call('-t in ' . join(' ', @foundpacks));
}

=head2 set_zypper_lock_timeout

 set_zypper_lock_timeout($timeout);

Set how many seconds zypper will wait for other processes to release
the system lock. If this function is called without arguments, it'll set
timeout to 300 seconds.

=cut

sub set_zypper_lock_timeout {
    my $timeout = shift // 300;

    script_run("export ZYPP_LOCK_TIMEOUT='$timeout'");
}

=head2 unlock_bootloader

 unlock_bootloader();

Unlock bootloader if boot partition is encrypted.

=cut

sub unlock_bootloader {
    unlock_if_encrypted if is_boot_encrypted();
}

=head2 is_boot_encrypted

 is_boot_encrypted();

This will return C<1> if the env variables suggest
that the boot partition is encrypted.

=cut

sub is_boot_encrypted {
    my $is_enc_cc_s390x = check_var('SYSTEM_ROLE', 'Common_Criteria') && check_var('FULL_LVM_ENCRYPT', '1') && is_s390x;

    # systemd-boot and grub-bls don't support encrypted bootloader
    return 0 if !is_bootloader_grub2;
    return 0 if get_var('UNENCRYPTED_BOOT') && !$is_enc_cc_s390x;
    return 0 if !get_var('ENCRYPT') && !get_var('FULL_LVM_ENCRYPT');
    # for Leap 42.3 and SLE 12 codestream the boot partition is not encrypted
    # Only aarch64 needs separate handling, it has unencrypted boot for fresh
    # installations, but has encrypted boot if cancel activation of existing
    # encrypted partitions
    # ppc64le on pre-storage-ng boot was part of encrypted LVM
    return 0 if !get_var('FULL_LVM_ENCRYPT') && !is_storage_ng && !is_ppc64le()
      && !(get_var('ENCRYPT_CANCEL_EXISTING') && get_var('ENCRYPT') && is_aarch64());
    # SLES 15: we don't have scenarios for cryptlvm which boot partion is unencrypted.
    return 0 if is_sle('15+') && !get_var('ENCRYPT');
    # If the encrypted disk is "just activated" it does not mean that the
    # installer would propose an encrypted installation again
    return 0 if get_var('ENCRYPT_ACTIVATE_EXISTING') && !get_var('ENCRYPT_FORCE_RECOMPUTE');

    return 1;
}

=head2 need_unlock_after_bootloader

 need_unlock_after_bootloader();

Whether the disk encryption password(s) need to be entered during system boot
(e.g. plymouth or systemd-cryptsetup text prompt).

With newer grub2 (in TW and SLE15-SP6 currently), if root disk is encrypted and
contains `/boot`, entering the passphrase in GRUB2 is enough. The key is passed
on during boot, so it's not asked for a second time.
We need to enter the passphrase again if there are separate partitions encrypted
without LVM configuration (cr_swap,cr_home etc).

=cut

sub need_unlock_after_bootloader {
    # MicroOS with sdboot supports automatic TPM based unlocking.
    return 0 if is_microos && (is_bootloader_sdboot || is_bootloader_grub2_bls) && get_var('QEMUTPM');
    return 0 if check_var('ENCRYPT', 0) && (is_bootloader_sdboot || is_bootloader_grub2_bls) && get_var('QEMUTPM');

    my $is_enc_cc_s390x = check_var('SYSTEM_ROLE', 'Common_Criteria') && check_var('FULL_LVM_ENCRYPT', '1') && is_s390x;
    my $need_unlock_after_bootloader = is_leap('<15.6') ||
      is_sle('<15-sp6') ||
      is_leap_micro ||
      is_sle_micro ||
      (!get_var('LVM', '0')
        && !get_var('FULL_LVM_ENCRYPT', '0'))
      || $is_enc_cc_s390x;
    return 0 if is_boot_encrypted && !$need_unlock_after_bootloader;

    return 1;
}

=head2 is_bridged_networking

 is_bridged_networking();

returns C<BRIDGED_NETWORKING>.

=cut

sub is_bridged_networking {
    return get_var('BRIDGED_NETWORKING');
}

=head2 set_bridged_networking

 set_bridged_networking();

Sets C<BRIDGED_NETWORKING> to C<1> if applicable.

=cut

sub set_bridged_networking {
    my $ret = 0;
    if (is_svirt and !is_s390x) {
        my $vmm_family = get_required_var('VIRSH_VMM_FAMILY');
        $ret = ($vmm_family =~ /xen|vmware|hyperv/);
    }
    # Some needles match hostname which we can't set permanently with bridge.
    set_var('BRIDGED_NETWORKING', 1) if $ret;
}

=head2 print_ip_info

  print_ip_info();

Print the interface addresses, routes and adjacent network nodes (that
have been seen). Especially useful for multi-machine test debugging.

=cut

sub print_ip_info {
    script_run('ip addr');
    script_run('ip route');
    script_run('ip neigh');
}

=head2 check_nm_connectivity

  check_nm_connectivity();

helper function to check NetworkManager connectivity

=cut

sub check_nm_connectivity {
    my $attempts = shift // 5;
    my $state;

    for (my $i = 0; $i < $attempts; $i++) {
        $state = script_output("nmcli -w 5 networking connectivity check", proceed_on_failure => 1);
        last if $state =~ /full/;
        sleep 1;
    }
    return $state;
}

=head2 restart_network

  restart_network();

Restart the network stack to propagate hostname changes to DHCP/DNS.

On QEMU systems with NetworkManager, disconnects and reconnects each
network device to trigger a DHCP lease renewal. On wicked systems,
reloads or restarts the network service.

=cut

sub restart_network {
    if (is_qemu && systemctl('is-active NetworkManager', ignore_failure => 1) == 0) {
        record_info('nmcli device status', script_output('nmcli device s'));
        my @devs = split("\n", script_output('nmcli device'));
        foreach my $indx (keys @devs) {
            my $line = $devs[$indx];

            if (!($line =~ /^([a-z0-9_-]+)/i)) {
                record_info('nmcli output error', 'device id did not match: ' . $devs[$indx], result => 'fail');
                next;
            }
            my $dev = $1;

            next if ($indx == 0 && $dev eq 'DEVICE');
            next if ($dev eq 'lo');

            # poo#169726: 120s timeout needed for slow VMs (ARM qemu, nested virt)
            script_run('nmcli -w 120 device disconnect ' . $dev, timeout => 120);
            script_run('nmcli device connect ' . $dev, timeout => 120);
        }

        check_nm_connectivity();
        record_info('nmcli device status', script_output('nmcli device s'));
    } else {
        assert_script_run "if systemctl -q is-active network.service; then systemctl reload-or-restart network.service; fi";
    }
}

=head2 set_hostname

 set_hostname($hostname);
 set_hostname($hostname, restart_network => 1);

Set the system hostname using hostnamectl and verify it took effect.

By default, no network restart is performed because all existing
callers use C</etc/hosts> for name resolution and do not depend on
DHCP/DNS propagation of the hostname.

Pass C<restart_network =E<gt> 1> to force a network restart after
setting the hostname (disconnects and reconnects all NM devices to
trigger DHCP lease renewal). This is only needed if downstream code
resolves the hostname via DHCP-registered dynamic DNS rather than
C</etc/hosts>.

=cut

sub set_hostname {
    my ($hostname, %args) = @_;
    my $do_restart = $args{restart_network} // 0;

    assert_script_run "hostnamectl set-hostname $hostname";
    assert_script_run "hostnamectl status|grep $hostname";
    assert_script_run "uname -n|grep $hostname";
    save_screenshot;

    if ($do_restart) {
        systemctl 'status network.service';
        restart_network();
        print_ip_info;
        script_run("dig +short $hostname.openqa.test");
    }
}

=head2 assert_and_click_until_screen_change

 assert_and_click_until_screen_change($mustmatch [, $wait_change [, $repeat ]]);

This will repeat C<assert_and_click($mustmatch)> up to C<$repeat> times, trying
againg if the screen has not changed within C<$wait_change> seconds after
the C<assert_and_click>. Returns the number of attempts made.
C<$wait_change> defaults to 2 (seconds) and C<$repeat> defaults to 3.

You can check if the screen changed by using an explicit repeat and comparing it
to the returned number of attempts. If the value equals repeat the screen didn't change.

=cut

sub assert_and_click_until_screen_change {
    my ($mustmatch, $wait_change, $repeat) = @_;
    $wait_change //= 2;
    $repeat //= 3;
    my $i = 0;

    # This is not totally race free - wait_screen_change may timeout, then the screen
    # changes and the next assert_and_click will fail.
    for (; $i < $repeat; $i++) {
        my $changed = wait_screen_change(sub { assert_and_click $mustmatch }, $wait_change);
        last if $changed;
    }

    return $i;
}

=head2 handle_livecd_reboot_failure

 handle_livecd_reboot_failure();

Handle a potential failure on a live CD related to boo#993885 that the reboot
action from a desktop session does not work and we are stuck on the desktop.

=cut

sub handle_livecd_reboot_failure {
    mouse_hide;
    wait_still_screen;
    assert_screen([qw(generic-desktop-after_installation grub2)]);
    if (match_has_tag('generic-desktop-after_installation')) {
        record_soft_failure 'boo#993885 Kde-Live net installer does not reboot after installation';
        select_console 'install-shell';
        enter_cmd "reboot";
        save_screenshot;
    }
}

=head2 assert_screen_with_soft_timeout

 assert_screen_with_soft_timeout($mustmatch, bugref => $bugref [,timeout => $timeout] [,soft_timeout => $soft_timeout] [,soft_failure_reason => $soft_failure_reason]);

Extending assert_screen with a soft timeout. When C<$soft_timeout> is hit, a
soft failure is recorded with the message C<$soft_failure_reason> but
C<assert_screen> continues until the (hard) timeout C<$timeout> is hit. This
makes sense when an assert screen should find a screen within a lower time but
still should not fail and continue until the hard timeout, e.g. to discover
performance issues.

There MUST be a C<$bugref> set for the softfail.
If it is not set this function will die.

Example:

 assert_screen_with_soft_timeout('registration-found', timeout => 300, soft_timeout => 60, bugref => 'bsc#123456');

=cut

sub assert_screen_with_soft_timeout {
    my ($mustmatch, %args) = @_;
    # as in assert_screen
    $args{timeout} //= 30;
    $args{soft_timeout} //= 0;
    my $needle_info = ref($mustmatch) eq "ARRAY" ? join(',', @$mustmatch) : $mustmatch;
    die("\$args{bugref} is not set in assert_screen_with_soft_timeout") unless ($args{bugref});
    $args{soft_failure_reason} //= "$args{bugref}: needle(s) $needle_info not found within $args{soft_timeout}";
    if ($args{soft_timeout}) {
        die "soft timeout has to be smaller than timeout" unless ($args{soft_timeout} < $args{timeout});
        my $ret = check_screen $mustmatch, $args{soft_timeout};
        return $ret if $ret;
        record_info('Softfail', "$args{soft_failure_reason}", result => 'softfail');
    }
    return assert_screen $mustmatch, $args{timeout} - $args{soft_timeout};
}

=head2 quit_packagekit

 quit_packagekit();

Stop and mask packagekit service and wait until it is really dead.
This is needed to prevent access conflicts to the RPM database.

=cut

sub quit_packagekit {
    script_run("systemctl mask packagekit; systemctl stop packagekit; while pgrep packagekitd; do sleep 1; done", timeout => 60);
}

=head2 wait_for_purge_kernels

 wait_for_purge_kernels();

Wait until purge-kernels is done
Prevent RPM lock e.g. SUSEConnect fail

=cut

sub wait_for_purge_kernels {
    script_run('while pgrep purge-kernels; do sleep 1; done');
}

=head2 addon_decline_license

 addon_decline_license();

TODO someone should document this
=cut

sub addon_decline_license {
    if (get_var("HASLICENSE")) {
        if (check_screen 'next-button-is-active', 5) {
            send_key $cmd{next};
            assert_screen "license-refuse";
            send_key 'alt-n';    # no, don't refuse agreement
            wait_still_screen 2;
            send_key $cmd{accept};    # accept license
        }
        else {
            wait_still_screen 2;
            send_key $cmd{accept};    # accept license
        }
    }
}

=head2 addon_license

 addon_license($addon);

TODO someone should document this
=cut

sub addon_license {
    my ($addon) = @_;
    my $uc_addon = uc $addon;    # variable name is upper case
    my @tags = ('import-untrusted-gpg-key');
    push @tags, (get_var("BETA_$uc_addon") ? "addon-betawarning-$addon" : "addon-license-$addon");
  license: {
        do {
            # license on SLE15+ is shown only once during registration bsc#1057223
            # don't expect license if addon was already registered via SCC and license already viewed
            if (is_sle('15+') && check_var('SCC_REGISTER', 'installation') && get_var('SCC_ADDONS') =~ /$addon/ && !check_screen \@tags) {
                return 1;
            }
            assert_screen \@tags;
            if (match_has_tag('import-untrusted-gpg-key')) {
                record_info 'untrusted gpg key', "Trusting untrusted GPG key", result => 'softfail';
                wait_screen_change { send_key 'alt-t' };
            }
            elsif (match_has_tag("addon-betawarning-$addon")) {
                wait_screen_change { send_key 'ret' };
                assert_screen 'addon-license-beta';
                last;
            }
        } until (match_has_tag("addon-license-$addon"));
    }
    addon_decline_license;
    wait_still_screen 2;
    send_key $cmd{next};
}

=head2 addon_products_is_applicable

 addon_products_is_applicable();

Return C<1> if C<ADDONURL> is set and C<LIVECD> is unset.

=cut

sub addon_products_is_applicable {
    return !get_var('LIVECD') && get_var('ADDONURL');
}

=head2 noupdatestep_is_applicable

 noupdatestep_is_applicable();

Return C<1> if neither C<UPGRADE> nor C<LIVE_UPGRADE> is set.

=cut

sub noupdatestep_is_applicable {
    return !get_var("UPGRADE") && !get_var("LIVE_UPGRADE");
}

=head2 installwithaddonrepos_is_applicable

 installwithaddonrepos_is_applicable();

Return C<1> if installation should be done with addon repos
based on ENV variables.

=cut

sub installwithaddonrepos_is_applicable {
    return get_var("HAVE_ADDON_REPOS") && !get_var("UPGRADE") && !get_var("NET");
}

=head2 random_string

 random_string($length);

Returns a random string with length C<$length> (default: 4)
containing alphanumerical characters.

=cut

sub random_string {
    my ($self, $length) = @_;
    $length //= 4;
    my @chars = ('A' .. 'Z', 'a' .. 'z', 0 .. 9);
    return join '', map { @chars[rand @chars] } 1 .. $length;
}

=head2 handle_emergency

 handle_emergency();

Handle emergency shell or (systemd) emergency mode and dump
some basic logging information to the serial output.

=cut

sub handle_emergency {
    if (match_has_tag('emergency-shell')) {
        # get emergency shell logs for bug, scp doesn't work
        type_password;
        send_key 'ret';
        script_run "cat /run/initramfs/rdsosreport.txt > /dev/$serialdev";
        script_run "echo \"\n--------------Beginning of journalctl--------------\n\" > /dev/$serialdev";
        script_run "journalctl --no-pager -o short-precise > /dev/$serialdev";
        die "hit emergency shell";
    }
    elsif (match_has_tag('emergency-mode')) {
        type_password;
        send_key 'ret';
        script_run "journalctl --no-pager -o short-precise > /dev/$serialdev";
        die "hit emergency mode";
    }
}

=head2 service_action

 service_action($service_name [, {type => ['$unit_type', ...] [,action => ['$service_action', ...]]}]);

Control systemd services. C<type> may be set to service, socket, ... and C<$action>
to start, stop, ... Default action is to 'stop' $service_name.service unit file.

Example:

 service_action('dbus', {type => ['socket', 'service'], action => ['unmask', 'start']});

=cut

sub service_action {
    my ($name, $args) = @_;

    # default action is to 'stop' ${service_name}.service unit file
    my @types = $args->{type} ? @{$args->{type}} : 'service';
    my @actions = $args->{action} ? @{$args->{action}} : 'stop';
    foreach my $action (@actions) {
        foreach my $type (@types) {
            systemctl "$action $name.$type";
        }
    }
}

=head2 get_root_console_tty

 get_root_console_tty();

Returns tty number used designed to be used for root-console.
When console is not yet initialized, we cannot get it from arguments.
Since SLE 15 gdm is running on tty2, so we change behaviour for it and
openSUSE distris, except for Xen PV (bsc#1086243).

=cut

sub get_root_console_tty {
    return (!is_sle('<15') && !is_microos && !check_var('VIRSH_VMM_TYPE', 'linux')) ? 6 : 2;
}

=head2 get_x11_console_tty

 get_x11_console_tty();

Returns tty number used designed to be used for X.
Since SLE 15 gdm is always running on tty7, currently the main GUI session
is running on tty2 by default, except for Xen PV and Hyper-V (bsc#1086243).
See also: bsc#1054782
SDDM 0.20 uses the first free VT (usually tty2) for the greeter as well as
the session.

=cut

sub get_x11_console_tty {
    my $new_sddm = (!is_sle('<15-SP6') && !is_leap('<15.6')) || is_krypton_argon;
    # Agama uses tty7 for graphical install
    if (check_var('DESKTOP', 'kde') || check_var('DESKTOP', 'lxqt')) {
        return $new_sddm ? 2 : 7;
    }

    my $new_gdm
      = !is_sle('<15')
      && !is_leap('<15.0')
      && !is_microos
      && !check_var('VIRSH_VMM_FAMILY', 'hyperv')
      && !check_var('VIRSH_VMM_TYPE', 'linux')
      && !get_var('VERSION_LAYERED');
    # $newer_gdm means GDM version >= 3.32, which will start gnome desktop
    # on tty2 including auto-login cases.
    my $newer_gdm
      = $new_gdm
      && !is_sle('<15-SP2')
      && !is_leap('<15.2');
    return (check_var('DESKTOP', 'gnome') && (get_var('NOAUTOLOGIN') || $newer_gdm) && $new_gdm) ? 2 : 7;
}

=head2 arrays_differ

 arrays_differ(\@array1, \@array2);

Comparing two arrays passed by reference. Return 1 if arrays has symmetric difference
and 0 otherwise.
=cut

sub arrays_differ {
    my ($array1_ref, $array2_ref) = @_;
    my @array1 = @{$array1_ref};
    my @array2 = @{$array2_ref};
    return 1 if scalar(@array1) != scalar(@array2);
    foreach my $item (@array1) {
        return 1 if !grep($item eq $_, @array2);
    }
    return 0;
}

=head2 arrays_subset

 arrays_subset(\@array1, \@array2);

Compares two arrays passed by reference to identify if array1 is a subset of
array2.

Returns resulting array containing items of array1 that do not exist in array2.
If all the items of array1 exist in array2, returns an empty array (which means
array1 is a subset of array2).

=cut

sub arrays_subset {
    my ($array1_ref, $array2_ref) = @_;
    my @result;
    foreach my $item (@{$array1_ref}) {
        push(@result, $item) if !grep($item eq $_, @{$array2_ref});
    }
    return @result;
}

=head2 ensure_testuser_present
Ensure testuser (UID 1000) is present on the system.

If the user is not present, it will create it with the default password
=cut

sub ensure_testuser_present {
    if ($testapi::username ne 'root' && script_run("id $testapi::username") != 0) {
        assert_script_run("useradd -u 1000 -m $testapi::username");
        assert_script_run("echo '$testapi::username:$testapi::password' | chpasswd");
    }
}

=head2 ensure_serialdev_permissions

 ensure_serialdev_permissions();

Grant user permission to access serial port immediately as well as persisting
over reboots. Used to ensure that testapi calls like script_run work for the
test user as well as root.

=cut

sub ensure_serialdev_permissions {
    my ($self) = @_;
    return if get_var('ROOTONLY');

    ensure_testuser_present;

    # /dev/sshserial is not a device. It is a FIFO that the SSH based consoles
    # (for example root-ssh) create with mode 666 when they connect. If only the
    # serial-ssh terminal was used since boot, the FIFO does not exist yet and
    # there is nothing to change.
    if ($testapi::serialdev eq 'sshserial' && script_run('test -p /dev/sshserial') != 0) {
        record_info('No sshserial', '/dev/sshserial does not exist, skip the permission setup');
        return;
    }

    # ownership has effect immediately, group change is for effect after
    # reboot an alternative https://superuser.com/a/609141/327890 would need
    # handling of optional sudo password prompt within the exec
    # Need backwards support for SLES11-SP4 here, the command "gpasswd" and "stat" are only available with SLES-12 at least.
    if (is_sle && check_var('VERSION', '11-SP4')) {
        assert_script_run "chown $username /dev/$serialdev";
    }
    else {
        # when serial getty is started, it changes the group of serialdev from dialout to tty (but doesn't change it back when stopped)
        # let's make sure that both will work
        assert_script_run("chown $testapi::username /dev/$testapi::serialdev && usermod -a -G tty,dialout,\$(stat -c %G /dev/$testapi::serialdev) $testapi::username", timeout => 120);
    }
}

=head2 disable_serial_getty

 disable_serial_getty();

Serial getty service pollutes serial output with login prompt, which
interferes with the output, e.g. when calling C<script_output>.
Login prompt messages on serial are used on some remote backend to
identify that system has been booted, so do not mask on non-qemu backends.
This is only necessary for Linux < 4.20.4 so skipped on more recent versions.

=cut

sub disable_serial_getty {
    my ($self) = @_;
    my $service_name = "serial-getty\@$testapi::serialdev";
    # Do not run on zVM as running agetty is required by iucvconn in order to work
    return if is_backend_s390x;
    # No need to apply on more recent kernels
    return unless is_sle('<=15-SP2') || is_leap('<=15.2');
    # Stop serial-getty on serial console to avoid serial output pollution with login prompt
    # Doing early due to bsc#1103199 and bsc#1112109
    # Mask if is qemu backend as use serial in remote installations e.g. during reboot
    my $mask = is_qemu;
    my $cmd = $mask ? 'mask' : 'disable';
    disable_and_stop_service($service_name, mask_service => $mask, ignore_failure => 1);
    # os-autoinst keeps *-virtio-terminal consoles on level 1 serial markers and
    # reads them back from the virtio console, but the shell running there still
    # inherits the PRETTY_SERIAL_MARKER PROMPT_COMMAND hook from ~/.bashrc and
    # writes to /dev/$serialdev on every single prompt. With serial-getty masked
    # that write can block until the port drains, and has been seen to block for
    # good, leaving the shell without a prompt for the rest of the job. Drop the
    # hook where it buys us nothing; consoles that do rely on it install it into
    # their own shell from ~/.bashrc, which is left untouched.
    script_run('unset PROMPT_COMMAND') if is_serial_terminal;
    record_info 'serial-getty', "Serial getty $cmd for $testapi::serialdev";
}

=head2 exec_and_insert_password

 exec_and_insert_password($cmd);

1. Execute a command (C<$cmd>) that ask for a password

2. Detects password prompt

3. Insert password and hits enter

=cut

sub exec_and_insert_password {
    my ($cmd) = @_;
    my $hashed_cmd = hashed_string("SR$cmd");
    wait_serial(serial_terminal::serial_term_prompt(), undef, 0, no_regex => 1) if is_serial_terminal();
    # We need to clear the console to correctly catch the password needle if needed
    clear_console if !is_serial_terminal();
    type_string "$cmd";
    if (is_serial_terminal()) {
        enter_cmd " ; echo $hashed_cmd-\$?-";
        wait_serial(qr/Password:\s*$/i);
    }
    else {
        send_key 'ret';
        assert_screen('password-prompt', 60);
    }
    if (get_var("VIRT_AUTOTEST")) {
        type_password(get_required_var('_SECRET_GUEST_PASSWORD'));
    }
    else {
        type_password;
    }
    send_key "ret";

    if (is_serial_terminal()) {
        wait_serial(qr/$hashed_cmd-\d+-/);
    }
    else {
        wait_still_screen(stilltime => 10);
    }
}

=head2 shorten_url

 shorten_url($url, [wishid => $wishid]);

Shorten url via schort(s.qa.suse.de)
This is mainly used for autoyast url shorten to avoid limit of x3270 xedit.

C<$url> is the url to short. C<$wishid> is the prefered short url id.

=cut

sub shorten_url {
    my ($url, %args) = @_;
    $args{wishid} //= '';

    my $ua = Mojo::UserAgent->new;

    my $res = $ua->post('s.qa.suse.de' => form => {url => $url, wishId => $args{wishid}})->result;
    if ($res->is_success) { return $res->body }
    elsif ($res->is_error) { die "Shorten url got $res->code response: $res->message" }
    else { die "Shorten url failed with unknown error" }
}

=head2 _handle_login_not_found

 _handle_login_not_found($str);

Internal helper function used by C<reconnect_mgmt_console>.

=cut

sub _handle_login_not_found {
    my ($str) = @_;
    record_info 'Investigation', 'Expected welcome message not found, investigating bootup log content: ' . $str;
    diag 'Checking for bootloader';
    record_info 'grub not found', 'WARNING: bootloader grub menue not found' unless $str =~ /GNU GRUB/;
    diag 'Checking for ssh daemon';
    record_info 'ssh not found', 'WARNING: ssh daemon in SUT is not available' unless $str =~ /Started OpenSSH Daemon/;
    diag 'Checking for any welcome message';
    die 'no welcome message found, system seems to have never passed the bootloader (stuck or not enough waiting time)' unless $str =~ /Welcome to/;
    diag 'Checking login target reached';
    record_info 'No login target' unless $str =~ /Reached target Login Prompts/;
    diag 'Checking for login prompt';
    record_info 'No login prompt' unless $str =~ /login:/;
    diag 'Checking for known failure';
    return record_soft_failure 'bsc#1040606 - incomplete message when LeanOS is implicitly selected instead of SLES'
      if $str =~ /Welcome to SUSE Linux Enterprise 15/;
    my $error_details = $str;
    if (is_backend_s390x) {
        diag 'Trying to look for "blocked tasks" with magic sysrq';
        console('x3270')->sequence_3270("String(\"^-w\\n\")");
        my $r = console('x3270')->expect_3270(buffer_full => qr/(MORE\.\.\.|HOLDING)/);
        save_screenshot;
        $error_details = join("\n", @$r);
    }

    die "unknown error, system couldn't boot. Detailed bootup log:\n$error_details";
}

=head2 _handle_firewall

 _handle_firewall();

Internal helper function used by C<reconnect_mgmt_console>.

=cut

sub _handle_firewall {
    select_console 'root-console';
    return if script_run("iptables -S | grep 'A input_ext.*tcp.*dport 59.*-j ACCEPT'", 30) == 0;
    wait_quit_zypper;
    my $ret;
    my $max_num = 3;
    # Sometimes wait_quit_zypper still not wait enough timeout
    for (1 .. $max_num) {
        $ret = zypper_call("in susefirewall2-to-firewalld", exitcode => [0, 7]);
        if ($ret == 7) {
            record_info('The ZYPP library is still locked, wait more seconds');
            wait_quit_zypper;
        } else {
            last;
        }
    }

    susefirewall2_to_firewalld();
}

=head2 reconnect_mgmt_console

 reconnect_mgmt_console([timeout => $timeout]);

After each reboot we have to reconnect to the management console on remote backends.
C<$timeout> can be set to some specific time and if during reboot GRUB is shown twice C<grub_expected_twice>
can be set to 1.

=cut

sub reconnect_mgmt_console {
    my (%args) = @_;
    $args{timeout} //= 300;
    $args{grub_expected_twice} //= 0;

    if (is_s390x) {
        my $login_ready = serial_terminal::get_login_message();
        console('installation')->disable_vnc_stalls;

        # different behaviour for z/VM and z/KVM
        if (is_backend_s390x) {
            my $console = console('x3270');
            # grub is handled in unlock_if_encrypted unless affected by bsc#993247 or https://fate.suse.com/321208
            handle_grub_zvm($console) if (!get_var('ENCRYPT') || get_var('ENCRYPT_ACTIVATE_EXISTING') && !get_var('ENCRYPT_FORCE_RECOMPUTE'));
            my $r;
            eval { $r = console('x3270')->expect_3270(output_delim => $login_ready, timeout => $args{timeout}); };
            if ($@) {
                my $ret = $@;
                _handle_login_not_found($ret);
            }
            reset_consoles;

            # reconnect the ssh for serial grab
            select_console('iucvconn');
        }
        else {
            # In case of encrypted partition, the GRUB screen check is implemented in 'unlock_if_encrypted' module
            if (get_var('ENCRYPT')) {
                wait_serial($login_ready) || diag 'Could not find GRUB screen, continuing nevertheless, trying to boot';
            }
            else {
                select_console('svirt');
                save_svirt_pty;
                if ($args{grub_expected_twice}) {
                    wait_serial('Press enter to boot the selected OS') ||
                      diag 'Could not find boot selection, continuing nevertheless, trying to boot';
                    type_line_svirt '';
                }
                wait_serial('GNU GRUB', $args{grub_timeout}) ||
                  diag 'Could not find GRUB screen, continuing nevertheless, trying to boot';
                type_line_svirt '', expect => $login_ready, timeout => $args{timeout}, fail_message => 'Could not find login prompt';
                # Wait for the post-migration login prompt on serial console (bsc#1259353)
                wait_serial('susetest login', timeout => $args{timeout}, fail_message => 'Could not find login prompt') if (is_sle('>=16.0') && get_var('VERSION_UPGRADE_FROM'));
            }
        }

        if (!check_var('DESKTOP', 'textmode')) {
            if (check_var("UPGRADE", "1") && is_sle('15+') && is_sle('<15', get_var('HDDVERSION'))) {
                _handle_firewall;
            }
            reset_consoles;
            select_console('x11', await_console => 0);
        }
    }
    elsif (is_ppc64le) {
        if (is_spvm) {
            select_console 'novalink-ssh', await_console => 0;
        } elsif (is_pvm_hmc) {
            select_console 'powerhmc-ssh', await_console => 0;
            if ($args{grub_expected_twice}) {
                check_screen 'grub2', 60;
                wait_screen_change { send_key 'ret' };
            }
        }
    }
    elsif (is_x86_64) {
        if (is_ipmi) {
            select_console 'sol', await_console => 0;
            my $screen_to_match = [qw(qa-net-selection prague-pxe-menu nue-ipxe-menu grub2 systemd-boot)];
            push @$screen_to_match, 'linux-login' if (get_var('WORKER_CLASS') =~ /ipmi-nvdimm/);
            assert_screen($screen_to_match, 300);
            if ($args{grub_expected_twice}) {
                check_screen 'grub2', 60;
                wait_screen_change { send_key 'ret' };
            }
        }
    }
    elsif (is_aarch64) {
        if (is_ipmi) {
            select_console 'sol', await_console => 0;
            # aarch64 baremetal machine takes longer to boot than 5 minutes
            assert_screen([qw(qa-net-selection prague-pxe-menu grub2 systemd-boot)], 600);
            if ($args{grub_expected_twice}) {
                check_screen 'grub2', 60;
                wait_screen_change { send_key 'ret' };
            }
        }
    }
    else {
        diag 'nothing special needed to reconnect management console';
    }
}

=head2 show_tasks_in_blocked_state

 show_tasks_in_blocked_state();

Dumps tasks that are in uninterruptable (blocked) state and wait for headline
of dump.

See L<https://github.com/torvalds/linux/blob/master/Documentation/admin-guide/sysrq.rst>.

=cut

sub show_tasks_in_blocked_state {
    # sending sysrqs doesn't work for svirt
    if (has_ttys) {
        my $has_logger = script_run('test -x /usr/bin/logger') == 0;
        script_run('logger "### Beginning of show_tasks_in_blocked_state"') if $has_logger;
        # Avoid alt-sysrq-t/w keypresses: on some backends they can log out
        # every tty, breaking a later select_console('root-console').
        my $can_use_sysrq_trigger = eval { script_run('test -w /proc/sysrq-trigger', timeout => 30) == 0 };
        if ($can_use_sysrq_trigger) {
            script_run('echo t > /proc/sysrq-trigger');
            # The kernel writes the w dump to the serial console. script_run()
            # would consume it while waiting for the shell prompt, so the
            # wait_serial() below could no longer match the headline. Type the
            # command and let wait_serial() read the dump instead.
            enter_cmd('echo w > /proc/sysrq-trigger');
        }
        else {
            send_key 'alt-sysrq-t';
            send_key 'alt-sysrq-w';
        }
        # info will be sent to serial tty
        wait_serial(qr/sysrq\s*:\s+show\s+blocked\s+state/i);
        # Always leave the shell idle, independent of logger availability.
        script_run('true');
        script_run('logger "### End of show_tasks_in_blocked_state"') if $has_logger;

        # If the 'An error occured during the installation.' OK popup has popped up,
        # do not press the 'return' key, because it will result in all ttys logging out.
        send_key 'ret' unless (check_screen 'linuxrc-install-fail');

    }
}

=head2 show_oom_info

 show_oom_info

Show logs about an out of memory process kill.

=cut

sub show_oom_info {
    if (script_run('dmesg | grep "Out of memory"') == 0) {
        my $oom = script_output('dmesg | grep "Out of memory"', proceed_on_failure => 1);
        if (has_ttys) {
            send_key 'alt-sysrq-m';
            $oom .= "\n\n" . script_output('journalctl -kb | tac | grep -F -m1 -B1000 "sysrq: Show Memory" | tac', proceed_on_failure => 1);
            $oom .= "\n\n% free -h\n" . script_output('free -h', proceed_on_failure => 1);
        }
        record_info('OOM KILL', $oom, result => 'fail');
    }
}

=head2 svirt_host_basedir

 svirt_host_basedir();

Return C<VIRSH_OPENQA_BASEDIR> or fall back to C</var/lib>.

=cut

sub svirt_host_basedir {
    return get_var('VIRSH_OPENQA_BASEDIR', '/var/lib');
}

=head2 script_retry

 script_retry($cmd, [expect => $expect], [retry => $retry], [delay => $delay], [timeout => $timeout], [die => $die], [kill_timeout => $kill_timeout], [retry_grace => $retry_grace]);

Repeat a command until the expected result is found or the retries are exhausted.

The command is run through C<script_run> wrapped in C<timeout -k>, so each
attempt can end in one of two ways, both of which are retried:

=over

=item * The command returns quickly with an exit code different from C<$expect>
(a genuine command failure). C<script_retry> waits C<$delay> seconds and tries again.

=item * The command does not finish within C<$timeout> seconds and is killed by
C<timeout>. In this case C<script_run> returns C<undef>; C<script_retry> waits
C<$delay> seconds and tries again.

=back

C<$expect> refers to the expected command exit code and defaults to C<0>.

C<$retry> refers to the number of retries and defaults to C<10>.

C<$delay> is the time between retries and defaults to C<30>.

C<$fail_message> is an optional error message in case of failure. Defaults to "Waiting for Godot".

The command must return within C<$timeout> seconds (default: 30).

C<$kill_timeout> is the number of seconds passed to C<timeout -k> (SIGKILL grace period after SIGTERM). Defaults to C<5>.

C<$retry_grace> is the number of extra seconds C<script_run> waits beyond C<$timeout> to allow the shell to report the exit code after SIGKILL. Defaults to C<10>.

If the command doesn't return C<$expect> after C<$retry> retries,
this function will die.
This default behavior can be disabled by setting C<$die> to C<0>.

Returns the exit code of the last executed command.

Example:

 script_retry('ping -c1 -W1 machine', retry => 5);

=cut

sub script_retry {
    my ($cmd, %args) = @_;
    my $ecode = $args{expect} // 0;
    my $retry = $args{retry} // 10;
    my $delay = $args{delay} // 30;
    my $timeout = $args{timeout} // 30;
    my $option = $args{option} // '';
    my $die = $args{die} // 1;
    my $fail_msg = $args{fail_message} // "Waiting for Godot: $cmd";
    my $kill_timeout = $args{kill_timeout} // 5;
    my $retry_grace = $args{retry_grace} // 10;
    my $negate;
    # Exclamation mark needs to be moved before the timeout command, if present
    if (substr($cmd, 0, 1) eq "!") {
        $cmd = substr($cmd, 1);
        $cmd =~ s/^\s+//;    # left trim spaces after the exclamation mark
        $negate = '!';
    }
    my $exec = join ' ', grep { defined && length } ($negate, "timeout -k $kill_timeout", $option, $timeout, $cmd);
    my $ret;
    for (1 .. $retry) {
        # timeout for script_run must be larger than for the 'timeout ...' command  to give the shell more headroom to report the exit code after SIGKILL.
        # to give the shell more headroom to report the exit code after SIGKILL
        $ret = script_run($exec, ($timeout + $retry_grace));
        last if defined($ret) && $ret == $ecode;

        die($fail_msg) if $retry == $_ && $die == 1;
        sleep $delay if ($delay > 0);
    }

    return $ret;
}

=head2 script_output_retry

 script_output_retry($cmd, [retry => $retry], [delay => $delay], [timeout => $timeout], [die => $die]);

Repeat command until expected result or timeout. Return the output of the command on success.

C<$retry> refers to the number of retries and defaults to C<10>.

C<$delay> is the time between retries and defaults to C<30>.

C<$fail_message> is an optional error message in case of failure. Defaults to "Waiting for Godot".

The command must return within C<$timeout> seconds (default: 25).

If the command doesn't return C<$expect> after C<$retry> retries,
this function will die, if C<$die> is set.

Example:

 script_output_retry('ping -c1 -W1 machine', retry => 5);

=cut

sub script_output_retry {
    my ($cmd, %args) = @_;
    my $retry = $args{retry} // 10;
    my $delay = $args{delay} // 30;
    my $timeout = $args{timeout} // 30;
    my $die = $args{die} // 1;
    my $fail_msg = $args{fail_message} // "Waiting for Godot: $cmd";

    my $exec = "timeout --foreground " . ($timeout - 3) . " $cmd";
    for (1 .. $retry) {
        my $ret = eval { script_output($exec, timeout => $timeout, proceed_on_failure => 0, type_command => $args{type_command}); };
        return $ret if ($ret);
        sleep $delay;
        record_info("Retry", "Command:\n$cmd\nfailed, retrying.");
    }
    die($fail_msg) if $die;
}


=head2 validate_script_output_retry

 validate_script_output_retry($cmd, $check, [retry => $retry], [delay => $delay], [timeout => $timeout]);

Repeat command until validate_script_output succeeds or die. Return the output of the command on success.

C<$retry> refers to the number of retries and defaults to C<10>.

C<$delay> is the time between retries and defaults to C<30>.

C<$fail_message> is an optional error message in case of failure. Defaults to "Can't validate output after $retry retries".

If the command doesn't succeed after C<$retry> retries,
this function will die.

Example:

 validate_script_output_retry('ping -c1 -W1 machine', m/1 packets transmitted/, retry => 5, delay => 60);

=cut

sub validate_script_output_retry {
    my ($cmd, $check, %args) = @_;
    $args{retry} //= 10;
    $args{delay} //= 30;
    $args{timeout} //= 90;
    $args{proceed_on_failure} //= 1;
    my $retry = delete $args{retry};
    my $delay = delete $args{delay};
    my $timeout = delete $args{timeout};
    my $ret;
    my $exec = "timeout --foreground --kill-after 5s ${timeout}s";
    my $fail_msg = $args{fail_message} // "Can't validate output after $retry retries";
    # Exclamation mark needs to be moved before the timeout command, if present
    if (substr($cmd, 0, 1) eq "!") {
        $cmd = substr($cmd, 1);
        $cmd =~ s/^\s+//;    # left trim spaces after the exclamation mark
        $exec = "! $exec";
    }
    $exec = "$exec $cmd";
    $timeout += 8;    # timeout for script_run must be larger than for the 'timeout ...' command

    for (1 .. $retry) {
        eval { $ret = validate_script_output($exec, $check, $timeout, %args); };
        return $ret if (defined($ret));
        record_info("Retry", "validate_script_output failed or timed out. Retrying...");
        sleep $delay;
    }
    die($fail_msg);
}


=head2 script_run_interactive

 script_run_interactive($cmd, $prompt, $timeout);

For interactive command, input strings or keys according to the prompt message
in the run time. Pass arrayref C<$prompt> which contains the prompt message to
be matched (regex) and the answer with string or key to be typed. for example:

    [{
        prompt => qr/\(A\)llow/m,
        key    => 'a',
      },
      {
        prompt => qr/Enter Password or Pin/m,
        string => "testpasspw\n",
      },]

A "EOS~~~" message followed by return value will be printed as a mark
for the end of interaction after the command finished running.

If the first argument is C<undef>, only the sencond part will be processed - to
match output and react. If the second argument is undef, the first part will
be processed - to run the command without interaction with terminal output.
This is useful for some situation when you want to do more between inputing
command and the following interaction, eg. switch TTYs or detach the screen.
=cut

sub script_run_interactive {
    my ($cmd, $scan, $timeout) = @_;
    my $output;
    my $err_ret;
    my @words;
    my $endmark = 'EOS~~~';    # EOS == "End of Script"
    $timeout //= 180;

    if ($cmd) {
        # util-linux >= 2.42 rejects a positional typescript file together
        # with -c, so use -O to specify the output file instead.
        my $ul_ver = script_output("rpm -q --qf '%{version}' util-linux");
        my $script_opts = package_version_cmp($ul_ver, '2.42') >= 0 ? '-qe -O /dev/null' : '-qe -a /dev/null';
        script_run("(script $script_opts -c \'", 0);
        script_run($cmd, 0);
        # Can not get return value from script_run, so we have to do it in
        # the shell with $? following the endmark.
        script_run("\'; echo $endmark\$?) |& tee /dev/$serialdev", 0);
    }

    return if (!$scan);

    for my $k (@$scan) {
        push(@words, $k->{prompt});
    }

    # Hack: '$' doesn't match '\r\n' line endings, so use '\s' instead
    my $exitre = qr/${endmark}\d+\s/m;
    push(@words, $exitre);

    {
        do {
            $output = wait_serial(\@words, $timeout) || die "No message matched!";

            last if ($output =~ /${endmark}0\s/m);    # return value is 0
            die if ($output =~ $exitre);    # other return values

            for my $i (@$scan) {
                next if ($output !~ $i->{prompt});
                if ($i->{string}) {
                    type_string $i->{string};
                    last;
                }
                elsif ($i->{key}) {
                    send_key $i->{key};
                    last;
                }
                else {
                    die "$i->{prompt} - No flags specified";
                }
            }
        } while ($output);
    }
}

=head2 download_script

 download_script($srcfile, [$destfile]);

Download C<$srcfile> script from worker data directory to the SUT and save it
as C<$destfile>, with executable bit set. If C<$destfile> is not set,
the default is to save the script file under the same name in the current
directory.
=cut

sub download_script {
    my $srcfile = shift || die 'Script filename required';
    my $destfile = shift || basename($srcfile);

    if (get_var('OFFLINE_SUT')) {
        my $data = get_test_data($srcfile);
        my $eof = hashed_string("DS$data");

        script_start_io("cat >$destfile <<'$eof'");
        type_string("$data\n$eof\n");
        # Flush the script contents from console to avoid confusing
        # script_finish_io()
        wait_serial(qr/\Q$eof\E$/) if is_serial_terminal;
        script_finish_io();
    }
    else {
        assert_script_run("curl -v -o $destfile " . data_url($srcfile));
    }

    assert_script_run("chmod a+x $destfile");
}

=head2 create_btrfs_subvolume

 create_btrfs_subvolume();

Create btrfs subvolume for C</boot/grub2/arm64-efi> before migration.
ref:bsc#1122591

=cut

sub create_btrfs_subvolume {
    my $fstype;
    $fstype = script_output("df -PT /boot/grub2/arm64-efi/ | grep -v \"Filesystem\" | awk '{print \$2}'", 120);
    return if ('btrfs' ne chomp($fstype));
    my @sub_list = split(/\n/, script_output("btrfs subvolume list /boot/grub2/arm64-efi/", 120));
    foreach my $line (@sub_list) {
        return if ($line =~ /\/boot\/grub2\/arm64-efi/);
    }
    record_soft_failure 'bsc#1122591 - Create subvolume for aarch64 to make snapper rollback works';
    assert_script_run("mkdir -p /tmp/arm64-efi/");
    assert_script_run("cp -r /boot/grub2/arm64-efi/* /tmp/arm64-efi/");
    assert_script_run("rm -fr /boot/grub2/arm64-efi");
    assert_script_run("btrfs subvolume create /boot/grub2/arm64-efi");
    assert_script_run("cp -r /tmp/arm64-efi/* /boot/grub2/arm64-efi/");
    assert_script_run("rm -fr /tmp/arm64-efi/");
}

=head2 create_raid_loop_device

 create_raid_loop_device([raid_type => $raid_type], [device_num => $device_num], [file_size => $file_size]);

Create a raid array over loop devices.
Raid type is C<$raid_type>, using C<$device_num> number of loop device,
with the size of each device being C<$file_size> megabytes.

Example to create a RAID C<5> array over C<3> loop devices, C<200> Mb each:
    create_raid_loop_device(raid_type => 5, device_num => 3, file_size => 200)

=cut

sub create_raid_loop_device {
    my %args = @_;
    my $raid_type = $args{raid_type} // 1;
    my $device_num = $args{device_num} // 2;
    my $file_size = $args{file_size} // 100;
    my $loop_devices = "";

    for my $num (1 .. $device_num) {
        my $raid_file = "raid_file" . $num;
        assert_script_run("fallocate -l ${file_size}M $raid_file");

        my $loop_device = script_output("losetup -f");
        assert_script_run("losetup $loop_device $raid_file");

        $loop_devices .= $loop_device . " ";
    }

    assert_script_run("yes|mdadm --create /dev/md/raid_over_loop --level=$raid_type --raid-devices=$device_num $loop_devices");
}

=head2 file_content_replace

 file_content_replace("filename",
       regex_to_find => text_to_replace,
       '--sed-modifier' => 'g',
       'another^&&*(textToFind' => "replacement")

Generify sed usage as config file modification tool.
allow to modify several items in one function call
by providing  C<regex_to_find> / C<text_to_replace> as hash key/value pairs

Special key C<--sed-modifier> allowing to add modifiers to expression.

Special key C<--debug> allow to output full file content into serial.
Disabled by default.

=cut

sub file_content_replace {
    my ($filename, %to_replace) = @_;
    $to_replace{'--sed-modifier'} //= '';
    $to_replace{'--debug'} //= 0;
    my $sed_modifier = delete $to_replace{'--sed-modifier'};
    my $debug = delete $to_replace{'--debug'};
    foreach my $key (keys %to_replace) {
        my $value = $to_replace{$key};
        $value =~ s/'/'"'"'/g;
        $value =~ s'/'\/'g;
        $key =~ s/'/'"'"'/g;
        $key =~ s'/'\/'g;
        assert_script_run(sprintf("sed -E 's/%s/%s/%s' -i %s", $key, $value, $sed_modifier, $filename));
    }
    script_run("cat $filename") if $debug;
}

sub handle_patch_11sp4_zvm {
    my $zypper_patch_conflict = qr/^Choose from above solutions by number[\s\S,]* \[1/m;
    my $zypper_continue = qr/^Continue\? \[y/m;
    my $zypper_patch_done = qr/^ZYPPER-DONE/m;
    my $zypper_patch_notification = qr/^View the notifications now\? \[y/m;
    my $zypper_error = qr/^Abort, retry, ignore\? \[a/m;
    my $timeout = 6000;
    my $patch_checks = [
        $zypper_patch_conflict, $zypper_continue, $zypper_patch_done, $zypper_patch_notification, $zypper_error
    ];
    script_run("(zypper patch --with-interactive -l;echo ZYPPER-DONE) | tee /dev/$serialdev", 0);
    my $out = wait_serial($patch_checks, $timeout);
    while ($out) {
        if ($out =~ $zypper_patch_conflict) {
            save_screenshot;
            if (check_var("BREAK_DEPS", '1')) {
                send_key "3";
                send_key "ret";
            }
            elsif (check_var("WORKAROUND_DEPS", '1')) {
                send_key "2";
                send_key "ret";
            }
            else {
                die 'Dependency problems';
            }
        }
        elsif ($out =~ $zypper_continue) {
            save_screenshot;
            send_key "y";
            send_key "ret";
        }
        elsif ($out =~ $zypper_patch_notification) {
            save_screenshot;
            send_key "n";
            send_key "ret";
        }
        elsif ($out =~ $zypper_patch_done) {
            save_screenshot;
            last;
        }
        elsif ($out =~ $zypper_error) {
            die "zypper patch error";
            save_screenshot;
        }
        $out = wait_serial($patch_checks, $timeout);
    }
}

=head2 assert_file_content
    assert_file_content( "path", value );

It could check a file be point to 'path' whether include 'value'.

=cut

sub assert_file_content {
    my ($param, $value) = @_;
    assert_script_run("cat $param | grep $value");
}

=head2 ensure_ca_certificates_suse_installed
    ensure_ca_certificates_suse_installed();

This functions checks if ca-certificates-suse is installed and if it is not it adds the repository and installs it.

=cut

sub ensure_ca_certificates_suse_installed {
    return unless is_sle || is_sle_micro;
    if (script_run('rpm -qi ca-certificates-suse') == 1) {
        my $version = "openSUSE_Tumbleweed";
        # Given that our primary need was simply to install certificates, we decided to abandon
        # the complex logic that determined which package version to select for each run.
        # Our new approach is to install the TW package universally. Regrettably,
        # this has presented a challenge with SLE 12 SP5, as the TW package utilizes an unsupported compression method.
        # For more details, please see https://forums.opensuse.org/t/error-rpm-failed-error-unpacking-of-archive-failed-cpio-bad-magic/142434
        $version = "SLE_12_SP5" if (is_sle('=12-SP5'));
        zypper_call("ar --refresh https://download.opensuse.org/repositories/SUSE:/CA/$version/SUSE:CA.repo");
        if (is_sle_micro) {
            transactional::trup_call("--continue run zypper --gpg-auto-import-keys refresh");
            transactional::trup_call('--continue pkg install ca-certificates-suse');
        } else {
            zypper_call("--gpg-auto-import-keys in ca-certificates-suse");
        }
    }
}

# non empty */sys/firmware/efi/* must exist in UEFI mode
sub is_efi_boot {
    return !!script_output('test -d /sys/firmware/efi/ && ls -A /sys/firmware/efi/', proceed_on_failure => 1);
}

#   Function: parse the output from script_output to get the pattern list
#   Reason  : sometimes script_output with 'zypper pt -u' will cost a lot of time to return,
#   which cause the console have some system message in the output. we need filt out these
#   info before we process the result.
#   parameters:
#   $cmd   : the command line
#   $start : the line that start with $start, which is we want
#   return :  an array of pattern list
sub get_pattern_list {
    my ($cmd, $start) = @_;

    my $pkg_name;
    my @column = ();
    my @pkg_list = ();
    my %seen = ();
    my @unique = ();

    my @pkg_lines = split(/\n/, script_output($cmd, 120));

    foreach my $line (@pkg_lines) {
        $line =~ s/^\s+|\s+$//g;
        # In a regular expression, all chars between the \Q and \E are escaped.
        next if ($line !~ m/^\Q$start\E/);
        # filter out the spaces in each filed
        @column = map { s/^\s*|\s*$//gr } split(/\|/, $line);
        # pkg_name is the 2nd field seperated by '|'
        $pkg_name = $column[1];
        push @pkg_list, $pkg_name;
    }

    if (@pkg_list) {
        # unique and sort the @pkg_list
        %seen = map { $_ => 1 } @pkg_list;
        @unique = sort keys %seen;
    }

    return @unique;
}

=head2 install_patterns
    install_patterns();

This functions install extra patterns if var PATTERNS is set.

=cut

sub install_patterns {
    my $pcm = 0;
    my @pt_list;
    my @pt_list_un;
    my @pt_list_in;
    my $pcm_list = 0;
    my $cf_selected = 0;

    if (is_sle('15+')) {
        $pcm_list = 'Amazon_Web_Services|Google_Cloud_Platform|Microsoft_Azure';
    }
    else {
        $pcm_list = 'Amazon-Web-Services|Google-Cloud-Platform|Microsoft-Azure';
    }
    @pt_list_in = get_pattern_list "zypper pt -i", "i";
    # install all patterns from product.
    if (check_var('PATTERNS', 'all')) {
        @pt_list_un = get_pattern_list "zypper pt -u", "|";
    }
    # install certain pattern from parameter.
    else {
        @pt_list_un = split(/,/, get_var('PATTERNS'));
    }

    my %installed_pt = ();
    foreach (@pt_list_in) {
        # Remove pattern common-criteria if already installed, poo#73645
        if ($_ =~ /common-criteria/) {
            zypper_call("remove -t pattern $_");
            next;
        }
        $installed_pt{$_} = 1;
    }
    @pt_list = sort grep(!$installed_pt{$_}, @pt_list_un);
    $pcm = grep /$pcm_list/, @pt_list_in;

    for my $pt (@pt_list) {
        # if pattern is set default, skip
        next if ($pt =~ /default/);
        # For Public cloud module test we need skip Instance pattern if outside of public cloud images.
        next if (($pt =~ /Instance/) && !is_public_cloud);
        # Cloud patterns are conflict by each other, only install cloud pattern from single vender.
        if ($pt =~ /$pcm_list/) {
            next unless $pcm == 0;
            # For Public cloud module test we need install 'Tools' but not 'Instance' pattern if outside of public cloud images.
            next if (($pt !~ /Tools/) && !is_public_cloud);
            $pt .= '*' if (is_public_cloud);
            $pcm = 1;
        }
        # Only one CFEngine pattern can be installed
        if ($pt =~ /CFEngine|CFEngien/) {
            if ($cf_selected == 0) {
                $cf_selected = 1;
            }
            elsif ($cf_selected == 1) {
                next;
            }
        }
        # skip the installation of "SAP Application Server Base", poo#75058.
        if (($pt =~ /sap_server/) && is_sle('=11-SP4')) {
            next;
        }
        # skip the installation of Amazon-Web-Service due to bsc#1202478
        if (($pt =~ /Amazon-Web-Service/) && is_aarch64) {
            record_soft_failure('bsc#1202478 - skip pattern Amazon-Web-Service');
            next;
        }
        # skip installation of wsl_base, wsl_gui and wsl_systemd patterns due to bsc#1226314.
        next if (($pt =~ /wsl_base|wsl_gui|wsl_systemd/) && check_var('PATTERNS', 'all'));
        # if pattern is common-criteria and PATTERNS is all, skip, poo#73645
        next if (($pt =~ /common-criteria/) && check_var('PATTERNS', 'all'));
        # if pattern is fips or fips-certified and PATTERNS is all, skip
        next if (($pt =~ /fips|fips-certified/) && check_var('PATTERNS', 'all'));
        # if pattern is x11_raspberrypi and PATTERNS is all for aarch64, skip
        next if (($pt =~ /x11_raspberrypi/) && check_var('PATTERNS', 'all') && is_aarch64);
        zypper_call("in -t pattern $pt", timeout => 1800);
    }
}

sub common_service_action {
    my ($service, $type, $action) = @_;

    if ($type eq 'SystemV') {
        if ($action eq 'enable') {
            assert_script_run 'chkconfig ' . $service . ' on';
        } elsif ($action eq 'is-enabled') {
            assert_script_run 'chkconfig ' . $service . ' | grep on';
        } elsif ($action eq 'is-active') {
            assert_script_run '/etc/init.d/' . $service . ' status | grep running';
        } else {
            assert_script_run '/etc/init.d/' . $service . ' ' . $action;
        }
    } elsif ($type eq 'Systemd') {
        systemctl $action . ' ' . $service;
    } else {
        die "Unsupported service type, please check it again.";
    }
}

=head2 ensure_service_disabled
    ensure_service_disabled();

Make sure service is disabled before test.

=cut

sub ensure_service_disabled {
    my ($service) = @_;
    unless (systemctl "is-active " . $service, ignore_failure => 1) {    # 0 if active, unless to revert
        systemctl "disable --now " . $service;
        record_info $service, "disabled";
    }
}

sub get_secureboot_status {
    my $sbvar = '8be4df61-93ca-11d2-aa0d-00e098032b8c-SecureBoot';
    my $ret;

    if (is_sle('<12-SP3')) {
        $ret = script_output("efivar -pn $sbvar");

        if ($ret =~ m/^Value:\s*^\d+\s+(\d+)/ms) {
            $ret = $1;
        }
    } else {
        $ret = script_output("efivar -dn $sbvar");
    }

    die "Efivar returned invalid SecureBoot state $ret" if $ret !~ m/^[0-9]+/i;
    return $ret != 0;
}

sub assert_secureboot_status {
    my $expected = shift;

    my $state = get_secureboot_status;
    my $statestr = $state ? 'on' : 'off';
    die "Error: SecureBoot is $statestr" if $state xor $expected;
}

sub susefirewall2_to_firewalld {
    my $timeout = 360;
    $timeout = 1200 if is_aarch64;
    assert_script_run('susefirewall2-to-firewalld -c', timeout => $timeout);
    assert_script_run('firewall-cmd --permanent --zone=external --add-service=vnc-server', timeout => 60);
    # On some platforms such as Aarch64, the 'firewalld restart'
    # can't finish in the default timeout.

    systemctl 'restart firewalld', timeout => $timeout;
    script_run('iptables -S', timeout => $timeout);
    set_var('SUSEFIREWALL2_SERVICE_CHECK', 1);
}

=head2 permit_root_ssh
    permit_root_ssh();

Due to bsc#1173067, openssh now no longer allows RootLogin
using password auth on Tumbleweed, the latest SLE16 and
Leap16 will sync with Tumbleweed as well.

=cut

sub permit_root_ssh {
    if (is_sle('<16') || is_leap('<16.0')) {
        my $results = script_run("grep 'PermitRootLogin yes' /etc/ssh/sshd_config");
        if (!$results) {
            assert_script_run("sed -i 's/^PermitRootLogin.*\$/PermitRootLogin yes/' /etc/ssh/sshd_config");
            assert_script_run("systemctl restart sshd");
        }
    }
    else {
        assert_script_run("echo 'PermitRootLogin yes' > /etc/ssh/sshd_config.d/root.conf");
        assert_script_run("systemctl restart sshd");
    }
}

=head2 permit_root_ssh_in_sol
    permit_root_ssh_in_sol();

for ipmi backend, PermitRootLogin has to be set in sol console
however, assert_script_run and script_run is not stable in sole console
enter_cmd or type_string are acceptable

=cut

sub permit_root_ssh_in_sol {
    my $sshd_config_file = shift;

    $sshd_config_file //= "/etc/ssh/sshd_config";
    enter_cmd("[ `grep \"^PermitRootLogin *yes\" $sshd_config_file | wc -l` -gt 0 ] || (echo 'PermitRootLogin yes' >>$sshd_config_file; systemctl restart sshd)", wait_still_screen => 5);
}

=head2 cleanup_disk_space
    cleanup_disk_space();

In fully_patch_system and minimal_patch_system, we'll create so many
snapshots. which will cost large part of the disk space. We need to
delete these snapshots before the migration only if the available space
is less than DISK_LOW_WATERMARK.

=cut

sub cleanup_disk_space {
    # we just do the disk clean up only if the available disk space is
    # less than DISK_LOW_WATERMARK
    return unless get_var("DISK_LOW_WATERMARK");
    my $avail = script_output('findmnt -n -D -r -o avail / | awk \'{print $1+0}\'', timeout => 120);
    diag "available space = $avail GB";
    return if ($avail > get_var("DISK_LOW_WATERMARK"));
    my $ret = script_run("snapper --help | grep disable-used-space");
    my $disable = $ret ? '' : '--disable-used-space';
    my @snap_lists = split /\n/, script_output("snapper list $disable | grep important= | grep -v single | awk \'{print \$1}\'");
    foreach my $snapid (@snap_lists) {
        assert_script_run("snapper delete -s $snapid", timeout => 120) if ($snapid > 3);
    }

    # set the snapshot number to 5-10
    assert_script_run('snapper -croot set-config NUMBER_LIMIT=5-10');
}


=head2 package_upgrade_check
    package_upgrade_check();

This function is used for checking if the package
is upgraded to the required version

Sample config of parameter of the function below:
my $pkg_list = {ibmtss => '1.6.0'};
here, 'libmtss' is the package name, and '1.6.0'
is target version which needs to be upgrated to

=cut

sub package_upgrade_check {
    my ($pkg_list, $fail_flag) = @_;
    foreach my $pkg_name (keys %$pkg_list) {
        my $current_ver = script_output("rpm -q --qf '%{version}\n' $pkg_name");
        record_info("Package $pkg_name version", "Current version is $current_ver, target version is $pkg_list->{$pkg_name}");
        next if (package_version_cmp($current_ver, $pkg_list->{$pkg_name}) >= 0);
        if ($fail_flag) {
            die "Error: package $pkg_name is not upgraded yet, please check with developer";
        }
        else {
            record_info('Softfail', "Warning: package $pkg_name is not upgraded yet", result => 'softfail');
        }
    }
}

=head2 remount_tmp_if_ro

 remount_tmp_if_ro();

Mounts /tmp to shared memory if not possible to write to tmp.
For example, save_y2logs creates temporary files there.

=cut

sub remount_tmp_if_ro {
    script_run 'touch /tmp/test_ro || mount -t tmpfs /dev/shm /tmp';
}

=head2 detect_bsc_1063638

 detect_bsc_1063638();

Btrfs maintenance jobs lead to the system being unresponsive and affects SUT's performance.
Not to waste time during investigation of the failures, we would like to detect
if such jobs are running, providing a hint why test timed out.
This method will create a softfail if such a problem is detected.

=cut

sub detect_bsc_1063638 {
    # Detect bsc#1063638
    record_soft_failure 'bsc#1063638' if (script_run('ps x | grep "btrfs-\(scrub\|balance\|trim\)"') == 0);
}

=head2 script_start_io

  script_start_io($cmd [, %args]);

Start program C<$cmd> in console for interactive input and output. Call
C<script_finish_io()> after sending the appropriate exit command
to the program. Example usage:

  script_start_io('python3');
  enter_cmd('int("123")');
  wait_serial(qr/^123/m) or die 'Wrong output';
  enter_cmd('int("123", 16)');
  wait_serial(qr/^291/m) or die 'Wrong output';
  enter_cmd('exit(12)');
  script_finish_io(exitcode => [12]);

Set C<$quiet> to avoid recording serial result for the initial command.

=cut

sub script_start_io {
    my ($cmd, %args) = @_;

    my $marker = '; echo sioresult-$?-';

    if (is_serial_terminal) {
        wait_serial(serial_terminal::serial_term_prompt(), no_regex => 1,
            quiet => $args{quiet});
    }
    else {
        $cmd .= " >/dev/$serialdev";
        $marker .= " >/dev/$serialdev";
    }

    type_string($cmd . $marker);
    wait_serial($cmd . $marker, no_regex => 1, quiet => $args{quiet})
      if is_serial_terminal;
    type_string("\n");
}

=head2 script_finish_io

  script_finish_io([timeout => $timeout] [, exitcode => undef]);

Finish interactive session started by C<script_start_io()> and return
command exit code. If C<$exitcodes> is set, the command exit code must
match one of the values in the given array, otherwise the current test
will fail. C<$timeout> controls how long to wait for the interactive
command to exit. See C<script_start_io()> for example usage.

=cut

sub script_finish_io {
    my %args = @_;
    my $exit_codes = $args{exitcodes};

    $args{timeout} //= $bmwqemu::default_timeout;

    my $res = wait_serial(qr/sioresult-\d+-/, timeout => $args{timeout},
        quiet => $args{quiet});
    return if !defined($exit_codes) && !defined($res);
    die 'Interactive command failed to exit' unless defined($res);

    $res =~ m/sioresult-(\d+)-/;
    my $ret = $1;
    die "Interactive command returned unexpected value $ret"
      if defined($exit_codes) && !grep { $_ == $ret } @$exit_codes;
    return $ret;
}

=head2 handle_screen
    handle_screen($needles, $handler_map [, assert => $assert] [, max_loops => $max_loops] [...]);

Wait for C<$needles> to appear on screen and then execute the appropriate
handler function from C<$handler_map> hash. C<$needles> can be any value
accepted by C<assert_screen()> or C<check_screen()>. C<$assert> controls
whether failed needle match should trigger test failure (when true, default)
or just silently return (when false). C<$max_loops> limits how many needle
checks and handler calls can be done (default: count of C<$needles>). Negative
C<$max_loops> means unlimited loop count. Any additional keyword arguments
will be passed to C<assert_screen()> or C<check_screen()>.

C<$handler_map> is a hashref in the format C<{"needle-tag" =E<gt> $handler}>.
After a successful needle match, all needle tags in C<$handler_map> will be
checked and the matching needle must have exactly one of them. It is an error
if the needle does not have exactly one handler in C<$handler_map>.

C<handle_screen()> will return after C<$max_loops> iterations, or if a handler
function returns any value that evaluates to true, or if needle match fails
when C<$assert> is false. The return value is the last value returned by
a handler function, or undefined if needle match failed.

Note that you may need to set C<timeout> keyword argument if you set C<$assert>
to false because C<check_screen()> has C<$timeout=0> by default.
=cut

sub handle_screen {
    my ($needles, $handler_map, %args) = @_;
    my $assert = $args{assert} // 1;
    my $max_loops = $args{max_loops} // ref($needles) eq 'ARRAY' ? scalar @$needles : 1;
    my $exit;

    for my $key (qw(assert max_loops)) {
        delete $args{$key};
    }

    while ($max_loops != 0) {
        $max_loops-- if $max_loops > 0;

        if ($assert) {
            assert_screen($needles, %args);
        }
        else {
            return unless check_screen($needles, %args);
        }

        my @callbacks;

        while (my ($key, $handler) = each(%$handler_map)) {
            push @callbacks, $handler if match_has_tag($key);
        }

        die 'No handler for matched needle' if !scalar @callbacks;
        die 'Multiple handlers for matched needle' if 1 < scalar @callbacks;
        $exit = &{$callbacks[0]}();
        last if $exit;
    }

    return $exit;
}

=head2 define_secret_variable
    define_secret_variable($var_name, $var_value);
define_secret_variable sets a hidden environment variable without exposing it to openQA.
This function is useful to hide secrets from openQA by setting them as an accessible
environment variable, but without any traces in the output terminals.
e.g. define_secret_variable('SECRET', get_var('_SECRET_VARIABLE')) would store the
openQA variable '_SECRET_VARIABLE' into the '$SECRET' environment variable, which can be
used afterwards by using $SECRET.
=cut

sub define_secret_variable {
    my ($var_name, $var_value) = @_;
    @_ = ($var_name, "==== MASKED VALUE ====");    # Mask the value for traceback

    script_run("set -a");
    script_run("read -sp '$var_name: ' $var_name", 0);
    type_password($var_value . "\n");
    script_run("set +a");
}

=head2 ping_size_check
    ping_size_check($target, $size);
ping_size_check will ping the defined target with different and increasing sizes with
disabled packet fragmentation. If a size is specified, it will do single ping check with
one size.

Mandatory parameter: C<target> destination of ping target.

Optional parameter: C<size> ping size for single ping test.
=cut

sub ping_size_check {
    my $target = shift;
    my $size = shift;
    # Check connectivity with different packet size to target
    assert_script_run('command -v ping >/dev/null', fail_message => 'ping application not found. Needed for ping_size_check');
    assert_script_run("ping -M do -s 0 -c 1 $target", fail_message => "ping failed trying to reach target '$target'. Check network configuration on worker host'");
    # Fragmentation is disabled, maximum size is 1352 to fit in 1380 MTU in GRE tunel
    my $max_mtu = get_var('MM_MTU', 1380);
    my @sizes = $size ? $size : (100, 1000, 1252, 1350, 1352, 1400, 1430);
    for my $size (@sizes) {
        last if ($size + 28) > $max_mtu;    # ping adds 8 Bytes ICMP header and 20 Bytes IPv4 header = 28 Bytes
        script_retry("ping -M do -s $size -c 1 $target", retry => 3, delay => 5, fail_message => "ping with packet size $size failed, problems with MTU size are expected. If it is multi-machine job, it can be GRE tunnel setup issue.");
    }
}

=head2 write_sut_file

  write_sut_file($path, $contents)

Write C<$contents> to a file C<$path> on the SUT. The directories in C<$path>
must already exist.
=cut

sub write_sut_file {
    my ($path, $contents) = @_;

    save_tmp_file($path, $contents);
    my $url = join('/', (autoinst_url, 'files', $path));
    # AppArmor's curl profile only allows curl to write within $HOME, /tmp,
    # /var/tmp, etc. so fetch into /tmp first and move it into place
    # afterwards, since mv is not confined by that profile.
    my $tmp_path = '/tmp/' . basename($path);
    assert_script_run("curl -v -o $tmp_path $url");
    assert_script_run("mv -Zf $tmp_path $path") unless $tmp_path eq $path;
}

=head2 is_ipxe_boot

Returns true if the current instance is in IPXE boot mode

=cut

sub is_ipxe_boot {

    if (check_var('IPXE', '1') or check_var('IPXE_UEFI', '1')) {
        return 1;
    }
    return 0;
}

=head2 is_uefi_boot

Returns true if the current instance is in UEFI boot mode

=cut

sub is_uefi_boot {

    if (check_var('UEFI', '1') or check_var('IPXE_UEFI', '1')) {
        return 1;
    }
    return 0;
}

=head2 is_usb_boot

 is_usb_boot();

This will return C<1> if the env variables suggest
that it boots from USB.

=cut

sub is_usb_boot {
    return 1 if get_var('USB_BOOT', '');
    return 0;
}

=head2 is_systemd_boot

  is_systemd_boot(dst_machine => 'fqdn or ip address')

Detect whether systemd-boot being used on system with 'bootctl status' command.
This subroutine only has one argument dst_machine which is the host on which
operations will be performed.
=cut

sub is_systemd_boot {
    my %args = @_;
    $args{dst_machine} //= 'localhost';

    my $cmd = "bootctl status 2>/dev/null | grep -E \"Product.*systemd-boot\"";
    $cmd = "ssh root\@$args{dst_machine} " . "\"$cmd\"" if ($args{dst_machine} ne 'localhost');
    return (script_run($cmd) == 0 ? 1 : 0);
}

=head2 is_esp_system

  is_esp_system(dst_machine => 'fqdn or ip address')

Detect whether system has ESP(EFI System Partition). This subroutine only has
one argument dst_machine which is the host on which operations will be performed.
=cut

sub is_esp_system {
    my %args = @_;
    $args{dst_machine} //= 'localhost';

    my $cmd = "[ -d /sys/firmware/efi ]";
    $cmd = "ssh root\@$args{dst_machine} " . "\"$cmd\"" if ($args{dst_machine} ne 'localhost');
    return (script_run($cmd) == 0 ? 1 : 0);
}

=head2 find_esp_mount_point

  find_esp_mount_point()

Find out the physical partition to which ESP(EFI System Partition) is mounted.
This subroutine only has one argument dst_machine which is the host on which
operations will be performed.
=cut

sub find_esp_mount_point {
    my %args = @_;
    $args{dst_machine} //= 'localhost';

    croak('System has no ESP(EFI System Partition)') if !is_esp_system(dst_machine => $args{dst_machine});

    my $cmd = "bootctl --print-esp-path";
    $cmd = "ssh root\@$args{dst_machine} " . "\"$cmd\"" if ($args{dst_machine} ne 'localhost');
    return script_output($cmd);
}

=head2 remove_efiboot_entry

 remove_efiboot_entry(boot_entry => 'entry');

Remove provided efiboot entry name by its corresponding boot number.
All entries with this name will be removed.

=cut

sub remove_efiboot_entry {
    my %args = @_;
    $args{boot_entry} //= '';

    if ($args{boot_entry}) {
        my $output = script_output("efibootmgr");
        if ($output =~ /$args{boot_entry}/) {
            my @matches = ($output =~ /Boot([0-9A-F]+)\*?\s*$args{boot_entry}/gm);
            foreach my $match (@matches) {
                assert_script_run("efibootmgr -B -b $match");
                save_screenshot;
                record_info("efiboot entry $args{boot_entry} deleted", script_output('efibootmgr -v'));
            }
        }
        else {
            record_info("efiboot entry $args{boot_entry} does not exist", script_output('efibootmgr -v'));
        }
    }
    else {
        record_info("No efiboot entry provided", script_output('efibootmgr -v'));
    }
}

=head2 empty_usb_disks

 empty_usb_disks(usb_disks => 'disk1 disk2');

Empty contents of all plugged-in usb disks by formatting them. Passed argument
usb_disks takes value if the form of "usb_disk1 usb_disk2 usb_disk3". Remove all
plugged-in usb disks if usb_disks is empty.

=cut

sub empty_usb_disks {
    my %args = @_;
    $args{usb_disks} //= '';

    my $usb_disk_filter = get_var('USB_DISK_FILTER') ? get_var('USB_DISK_FILTER') : "grep -i usb | grep -i -v -E 'generic|part|Virtual'";
    my $filter_cmd = "ls -l /dev/disk/by-id/ | " . $usb_disk_filter . " | sed 's#^.*\\/##'";
    my @usb_disks = $args{usb_disks} ? split(' ', $args{usb_disks}) : split('\n', script_output($filter_cmd));
    record_info("USB disks to be emptied are @usb_disks", "All plugged-in usb disks are " . script_output("ls /dev/disk/by-id/ -l; fdisk -l"));
    foreach (@usb_disks) {
        assert_script_run("echo y | mkfs.ext4 /dev/$_", timeout => 120);
        record_info("USB disk /dev/$_ emptied");
    }
}

=head2 upload_y2logs

  upload_y2logs(file => '/tmp/y2logs123.tar.bz2', failok => 1);

No arguments are required, y2logs can be created and uploaded with custom C<file>
name, upload_logs can fail and continue with failok C<failok> set to 1

=cut

sub upload_y2logs {
    my (%args) = @_;
    $args{file} //= '/tmp/y2logs.tar.xz';
    $args{failok} //= 0;
    # Create and Upload y2log for analysis
    script_retry("save_y2logs $args{file}", timeout => 180, retry => 3);
    upload_logs($args{file}, failok => $args{failok});
    save_screenshot;
}

=head2 enable_persistent_kernel_log

  enable_persistent_kernel_log(service => 'log_service_name',
      config => 'config_file_path', log => 'log_file_path');

For system that uses rsyslog to manage log facility, kernel log by default is not
stored on persistent storage. In order to enable persistent kernel log, loading
imklog.so module and specifying desired log file in config file /etc/rsyslog.conf
should be performed. Arguments service, config and log provide flexibility to use
different log management appliances. 
=cut

sub enable_persistent_kernel_log {
    my %args = @_;
    $args{service} //= 'rsyslog';
    $args{config} //= '/etc/rsyslog.conf';
    $args{log} //= '/var/log/kern.log';

    assert_script_run("ls $args{config}");
    if (script_run("grep -e \"^\\\$ModLoad imklog.so\$\" /etc/rsyslog.conf") != 0) {
        assert_script_run("echo \"\\\$ModLoad imklog.so\" >> /etc/rsyslog.conf");
    }

    if (script_run("grep -e \"^kern.*\$\" /etc/rsyslog.conf") != 0) {
        assert_script_run("rm -f -r $args{log}");
        assert_script_run("echo \"kern.*                                  $args{log}\" >> /etc/rsyslog.conf");
    }
    record_info("Content of log config file $args{config}", script_output("cat $args{config}"));
    systemctl("enable $args{service}.service");
    systemctl("restart $args{service}.service");
}

=head2 enable_console_kernel_log

 enable_console_kernel_log;

By default only those kernel logs level of which is lower than default value will
be printed out onto serial console. If user prefers to have all kernel messages
printed out onto serial console, ignore_loglevel, loglvl or guest_loglvl setting
should be put onto kernel command line and setting /proc/sys/kernel/printk should
have value like 8 which is greater than the highest kernel log level. 
=cut

sub enable_console_kernel_log {
    if (virt_autotest::utils::is_kvm_host()) {
        assert_script_run("sed -i -r \'/linux\\s*.*boot/ s/\$/ ignore_loglevel/;\' /boot/grub2/grub.cfg");
    }
    elsif (virt_autotest::utils::is_xen_host()) {
        assert_script_run("sed -i -r \'/module\\s*.*vmlinuz/ s/(loglvl|guest_loglvl)=[^ ]*//g;\' /boot/grub2/grub.cfg");
        assert_script_run("sed -i -r \'/module\\s*.*vmlinuz/ s/\$/ loglvl=all guest_loglvl=all/;\' /boot/grub2/grub.cfg");
    }
    record_info("Content of /boot/grub2/grub.cfg", script_output("cat /boot/grub2/grub.cfg"));
    assert_script_run("echo 8 > /proc/sys/kernel/printk");
    record_info("Content of /proc/sys/kernel/printk", script_output("cat /proc/sys/kernel/printk"));
}

=head2 is_disk_image

 is_disk_image;

Identify whether test runs with linux disk image built by kiwi or similar programs.
HDD_1 is usually used if disk image is available on openQA server. Test run attempts
downloading HDD_1, failure of which leads to failed test run. INSTALL_HDD_IMAGE is
introduced for installation with disk image which might be located somewhere else
and also more flexibility.
=cut

sub is_disk_image {
    return 1 if ((get_var('HDD_1') or get_var('INSTALL_HDD_IMAGE')) and get_var('BOOT_HDD_IMAGE'));
    return 0;
}

=head2 is_ipxe_with_disk_image

 is_ipxe_with_disk_image;

Identify whether test runs boots from ipxe and deploy linux disk image built by kiwi or similar programs
=cut

sub is_ipxe_with_disk_image {
    return 1 if (is_ipxe_boot and is_disk_image);
    return 0;
}

=head2 is_reboot_needed

 is_reboot_needed(username => 'name', address => 'address');

Identify whether rebooting needed after system being changed. Arguments username
and address can be used to specify remote user and host if operation is not local.
=cut

sub is_reboot_needed {
    my %args = @_;
    $args{username} //= 'root';
    $args{address} //= 'localhost';

    my $check_reboot_needed = "zypper needs-rebooting";
    $check_reboot_needed = "ssh $args{username}\@$args{address} \"$check_reboot_needed\"" if ($args{address} ne 'localhost');
    if (script_run("$check_reboot_needed") == 102 or get_var('_NEEDS_REBOOTING')) {
        set_var('_NEEDS_REBOOTING', 0);
        return 1;
    }
    return 0;
}

=head2 install_extra_packages

 install_extra_packages(repos => 'repositories', packages => 'packages');

Install extra packages that are only available in extra repositories. User may
need to install some useful utilities from other repositories to facilitate test
run. At the same time, it also needs to ensure such operations will not alter
existing system. Althought user should not be prevented from installing legitimate
tools and utilities, it is expected that use of additional packages should be
limited to the minimum and their impact should be paid attention to. User can
specify required repositories and pacakges via arguments, repos and packages or
settings INSTALL_OTHER_REPOS and INSTALL_OTHER_PACKAGES.
=cut

sub install_extra_packages {
    my %args = @_;
    $args{repos} //= get_var('INSTALL_OTHER_REPOS', '');
    $args{packages} //= get_var('INSTALL_OTHER_PACKAGES', '');

    if (!$args{repos} or !$args{packages}) {
        record_info("No repositories/packags to be installed", "Specify arguments repos/packages or settings INSTALL_OTHER_REPOS/INSTALL_OTHER_PACKAGES");
        return;
    }

    my @repos_to_install = split(/,/, $args{repos});
    my @repos_names = ();
    my $repo_name = "";
    foreach (@repos_to_install) {
        $repo_name = (split(/\//, $_))[-1] . "-" . bmwqemu::random_string(8);
        push(@repos_names, $repo_name);
        zypper_call("--gpg-auto-import-keys ar --enable --refresh $_ $repo_name");
        save_screenshot;
    }
    zypper_call("--gpg-auto-import-keys refresh", retry_on_timeout => 1);
    save_screenshot;
    my $cmd = "install --no-allow-downgrade --no-allow-name-change --no-allow-vendor-change";
    $cmd = $cmd . " $_" foreach (split(/,/, $args{packages}));
    zypper_call($cmd);
    save_screenshot;
    $cmd = "rr";
    $cmd = $cmd . " $_" foreach (@repos_names);
    zypper_call($cmd);
    save_screenshot;
}

=head2 remove_installed_packages

 remove_installed_packages(packages => 'packages');

Remove installed packages on demand. User may need to remove some packages for
different purposes, for example, restoring environment or unsupported scenario.
User can specify pacakges to be removed via named argument packages which support
multiple packages separated by comma. 
=cut

sub remove_installed_packages {
    my %args = @_;
    $args{packages} //= '';
    if (!$args{packages}) {
        record_info('No packages to be removed', 'Specify arguments packages');
        return;
    }

    my $cmd = "remove --clean-deps --no-confirm";
    my $packages = '';
    foreach (split(/,/, $args{packages})) {
        next if script_run("rpm -q $_");
        $packages .= " $_";
    }
    zypper_call($cmd . $packages) if ($packages);
    save_screenshot;
}

=head2 render_autoinst_url

 render_autoinst_url(url => 'openQA url');

In order to avoid downloading resources directly from openQA instance, rendering
autoinst url from given openQA url is necessary. Argument url accetps legal HTTP
url addresses, but it will be returned directly without rendering if it is not an
openQA url.
=cut

sub render_autoinst_url {
    my %args = @_;
    $args{url} //= '';

    croak("Can not render autoinst url from empty url") if (!$args{url});
    if ($args{url} =~ /^(http|https)\:\/\/openqa\./im) {
        if ($args{url} =~ /^(http|https)\:\/\/openqa\.[^\s]+\/assets\/repo\//im) {
            record_info("Can not render autoinst url for repo assets", "openQA only syncs iso/hdd assets.Return original $args{url}");
            return $args{url};
        }
        my $openqa_instance = get_required_var('OPENQA_HOSTNAME');
        $openqa_instance =~ s/\./\\\./g;
        if ($args{url} !~ /(http|https)\:\/\/$openqa_instance\//im) {
            record_info("Not url on running openQA $openqa_instance", "Can not render running openQA autoinst url from $args{url}", result => 'fail');
            return $args{url};
        }
        my $autoinst_url = autoinst_url('/' . join('/', (split('/', $args{url}, -1))[3 .. (scalar split('/', $args{url}, -1)) - 1]));
        record_info("Rendered autoinst url from running openQA instance", "Rendered url $autoinst_url from $args{url}");
        return $autoinst_url;
    }
    else {
        record_info("Can not render autoinst url from non-openQA url", "Return original url $args{url}", result => 'fail');
        return $args{url};
    }
}

=head2 is_agama_guest

 is_agama_guest(guest => 'guest or domain name');

Determine whether virtual machine under test uses Agama installer. Must provide
virtual machine or domain name to argument guest to judge whether agama string
is present.
=cut

sub is_agama_guest {
    my %args = @_;
    $args{guest} //= '';

    croak("Guest or domain name must be given") if (!$args{guest});
    return $args{guest} =~ /agama/img;
}

=head2 upload_folders

 upload_folders(folders => 'absolute path to folder separated by commas');

Compress folders to files and call upload_logs to upload. The arguments are folders
which accept absolute path to folders and store which indicates the absolute path to
a folder that stores compressed files
=cut

sub upload_folders {
    my %args = @_;
    $args{folders} //= '';
    $args{store} //= '/var/log';
    $args{failok} //= 1;
    $args{cleanup} //= 1;

    croak("Absolute path to folders must be given") if (!$args{folders});
    foreach my $folder (split(/,/, $args{folders})) {
        my $file = $folder;
        $file =~ s|/$|| if ($file ne '/');
        $file =~ s/\//_/g;
        $file =~ s/^_+//g if ($file ne '_');
        $args{store} =~ s|/$|| if ($args{store} ne '/');
        script_run("tar -I 'gzip -9' -cvf $args{store}/$file.tar.gz $folder");
        upload_logs("$args{store}/$file.tar.gz", failok => $args{failok});
        script_run("rm -f -r $args{store}/$file.tar.gz") if ($args{cleanup});
    }
}

sub _flush_console {
    my $buf;
    my $ret = '';

    while ($buf = wait_serial(qr/.+/s, timeout => 1, quiet => 1, record_output => 1)) {
        $ret .= $buf;
    }

    return $ret;
}

sub _cmd_run_impl {
    my ($cmd, %args) = @_;

    $args{timeout} //= $bmwqemu::default_timeout;
    die "Terminator '&' found in cmd_run call. cmd_run can not check script success. Use 'background_script_run' instead."
      if $cmd =~ m/(?<!\\)&\s*$/;

    if (is_serial_terminal()) {
        wait_serial(serial_terminal::serial_term_prompt(), no_regex => 1, quiet => 1, timeout => 5) or die 'Terminal not ready';
    }

    my $marker = hashed_string("CR" . $cmd . $args{timeout});
    my $preface = "echo $marker";
    my $delim = "echo $marker-\$?-";

    unless (is_serial_terminal()) {
        $preface .= " >/dev/$testapi::serialdev";
        $cmd = "( $cmd ) | tee /dev/$testapi::serialdev";
        $delim = "echo $marker-\${PIPESTATUS[0]}- >/dev/$testapi::serialdev";
    }

    $cmd = "$preface; $cmd; $delim";
    type_string($cmd);
    my $starttime = time;

    if (is_serial_terminal()) {
        wait_serial($cmd, no_regex => 1, timeout => 1, quiet => 1, buffer_size => length($cmd) + 64) or die 'Terminal echo mismatch';
        type_string("\n");
    }
    else {
        send_key('ret');
    }

    my $output = wait_serial("$marker-\\d+-", timeout => $args{timeout}, quiet => 1, record_output => 1);
    my $endtime = time;
    $autotest::current_test->take_screenshot() unless is_serial_terminal();

    unless ($output) {
        wait_serial(qr/$marker\r?\n/s, timeout => 1, quiet => 1);
        die 'Command timed out';
    }

    $output =~ m/$marker\n(.*)$marker-(\d+)-/s;
    return ($2, $1, $endtime - $starttime);
}

=head2 cmd_run

 cmd_run($cmd [, timeout => $timeout])

Run I<$cmd> in console and wait for its completion. In scalar context, return
command exit code. In array context, return tuple (exit code, console output).

=cut

sub cmd_run {
    my ($cmd, %args) = @_;
    my $output = "Command: $cmd\n";
    my @ret;
    my $time = time;

    eval {
        @ret = _cmd_run_impl($cmd, %args);
    };

    if ($@) {
        $time = time - $time;
        my $log = _flush_console();

        $output .= "Run time: ${time}s\nError: $@\n\nConsole output:\n$log";
        $autotest::current_test->record_resultfile($cmd, $output, result => 'fail');
        return wantarray ? (undef, undef) : undef;
    }

    $output .= "Exit code: ${ret[0]}\n";
    $output .= "Run time: ${ret[2]}s\n\nConsole output:\n${ret[1]}";
    $autotest::current_test->record_resultfile($cmd, $output, result => ($args{assert} && $ret[0] != 0) ? 'fail' : 'ok');
    return wantarray ? @ret[0 .. 1] : $ret[0];
}

sub assert_cmd_run {
    my ($cmd, %args) = @_;
    $args{assert} = 1;
    my @ret = cmd_run($cmd, %args);

    die "Command '$cmd' timed out" unless defined $ret[0];
    die "Command '$cmd' failed" unless $ret[0] == 0;
    return wantarray ? @ret : $ret[0];
}

=head2 parse_json

  parse_json(json => 'raw json structure reference', visisted => 'visited data
      structure reference')

Iterate raw json data structure recursively, skip visited data by referring to
visited data structure and return handled json data reference. Any keys start 
with underscore will be ignored in iteration, which can be used for comment or
example. Argument json takes reference of the raw json data structure generate
by decode_json, visited takes referecne of data structure which records data
already visited to ensure no indefinite loop in iteration.

=cut

sub parse_json {
    my %args = @_;
    $args{json} //= '';
    $args{visited} //= {};
    die('JSON structure must be given') if (!$args{json});

    if (ref $args{json}) {
        my $addr = refaddr($args{json});
        return if $args{visited}->{$addr};
        $args{visited}->{$addr} = 1;
        if (ref $args{json} eq 'HASH') {
            my %next_hash;
            while (my ($key, $value) = each(%{$args{json}})) {
                next if $key =~ /^_/;
                $next_hash{$key} = parse_json(json => $value, visited => {%{$args{visited}}});
            }
            return \%next_hash;
        }
        elsif (ref $args{json} eq 'ARRAY') {
            my @next_array;
            foreach my $element (@{$args{json}}) {
                push(@next_array, parse_json(json => $element, visited => {%{$args{visited}}}));
            }
            return \@next_array;
        }
    }
    return $args{json};
}

=head2 inspect_existing_issue

  inspect_existing_issue(issuefile => 'relative path of json files to data folder,
      issue => 'issues to be inspected separated by double hash ##', distri => 
      'comma separated issue distri', version => 'comma separated issue version',
      mode => 'comma separted issue mode')

Inspect whether concerned issues are bug, feature or can be ignore. Only record
bug as soft failure. Argument issuefile can take mulitple json files separated by
comma which are used as reference to compare, issue takes issues to be inspected
separated by double hash ##. User can also use setting JSON_REFERRAL_FILE to pass
in comma separated json file path. Settings ISSUE_DISTRI, ISSUE_VERSION and
ISSUE_MODE can also be used to specify the real distri, version and mode with which
inspected issue is associated, they are separated by comma if multiple values are
provided, for example, ISSUE_MODE=('transactional', 'traditional'). Key 'modes'
is not mandatory in reference file data/virt_autotest/existing_issues_referral.json,
if it does not exist or empty, any mode is matched. User can also pass in by using
arguments distri, version and mode. Generally speaking, first find a distri match
in all products of an issue by iteraing disris in ISSUE_DISTRI, second find a
version match in all versions of a product by iterating versions in ISSUE_VERSION
if there is a distri match(namley @existing_issue_version is not empty), at the
last find a mode match in all modes of an issue by iteraing modes in ISSUE_MODE
(empty @existing_issue_mode means any mode will be matched). There will be a final
successful match if issue matches description, distri/version and mode all matched. 

=cut

sub inspect_existing_issue {
    my %args = @_;
    $args{issuefile} //= get_var('ISSUE_REFERRAL_FILE', 'virt_autotest/existing_issues_referral.json');
    $args{issue} //= '';
    $args{distri} //= get_var('ISSUE_DISTRI', get_required_var('DISTRI'));
    $args{version} //= get_var('ISSUE_VERSION', get_required_var('VERSION'));
    $args{mode} //= get_var('ISSUE_MODE', (is_transactional ? 'transactional' : 'traditional'));
    die('Issue file in json and issue to be inspected must be given') if (!$args{issuefile} or !$args{issue});

    my @issuefile = split(',', $args{issuefile});

    my $ret = 0;
    while (my ($index, $file) = each(@issuefile)) {
        my $parsed_json_file = parse_json(json => decode_json(LWP::Simple::get(data_url($file))));
        diag("JSON file $file content:\n" . Dumper($parsed_json_file));

        my @issue_distri = split(',', $args{distri});
        my @issue_version = split(',', $args{version});
        my @issue_mode = split(',', $args{mode});
        my @issues = split('##', $args{issue});
        my @matched_issues = ();
        foreach my $existing_issue (keys %$parsed_json_file) {
            my $buffer = '';
            foreach my $issue (@issues) {
                my $existing_issue_description = $parsed_json_file->{$existing_issue}->{description};
                my @existing_issue_distri = (keys %{$parsed_json_file->{$existing_issue}->{products}});
                my @existing_issue_version = ();
                my $version_matched = 0;
                foreach my $distri (@issue_distri) {
                    @existing_issue_version = @{$parsed_json_file->{$existing_issue}->{products}->{$distri}} if (grep { $_ eq $distri } @existing_issue_distri);
                }
                foreach my $version (@issue_version) {
                    $version_matched = 1 if (grep { $_ eq $version } @existing_issue_version);
                }
                my @existing_issue_mode = ((exists $parsed_json_file->{$existing_issue}->{modes}) ? @{$parsed_json_file->{$existing_issue}->{modes}} : ());
                my $mode_matched = 0;
                foreach my $mode (@issue_mode) {
                    $mode_matched = 1 if (grep { $_ eq $mode } @existing_issue_mode);
                }
                $mode_matched = 1 if (!@existing_issue_mode);
                if (($issue =~ m#$existing_issue_description#img or $existing_issue_description =~ m#$issue#img) and $version_matched and $mode_matched) {
                    $buffer .= $issue . "\n";
                    push(@matched_issues, $existing_issue);
                }
            }
            if ($buffer) {
                if ($parsed_json_file->{$existing_issue}->{type} eq 'feature') {
                    $ret += 1;
                    record_info($existing_issue, $buffer);
                } elsif ($parsed_json_file->{$existing_issue}->{type} eq 'ignore') {
                    record_info("Ignoring issue:\n$buffer\n");
                } else {
                    $ret += 1;
                    my $reference = "$existing_issue\n$buffer";
                    record_soft_failure($reference);
                }
            }
        }
    }
    return $ret;
}

=head2 dump_tasktrace

dump_tasktrace triggers SysRq key combinations to:

- Show a stack backtrace for all active CPUs.
- Dump a list of current tasks and their information to your console.
- Dump tasks that are in uninterruptible (blocked) state.

See https://docs.kernel.org/admin-guide/sysrq.html

=cut

sub dump_tasktrace {
    my $old_console = current_console();

    select_console('root-console', await_console => 0);
    send_key('alt-sysrq-l');
    send_key('alt-sysrq-t');
    send_key('alt-sysrq-w');
    wait_serial(qr/sysrq: .*Show Blocked State/, timeout => 300);
    send_key('ret');
    select_console($old_console, await_console => 0);
}

=head2 show_all_disks

Output information about all disks on system to facilitate convenient and quick
information lookup on the fly without manual intervention.
=cut

sub show_all_disks {
    record_info('Disk info', script_output('lsblk -p -o NAME,SIZE,FSTYPE,TYPE,MOUNTPOINT,WWN;ls -ahl /dev/disk/by-id;df -ah', proceed_on_failure => 1));
}

=head2 render_scc_url

The SCC_URL is always generated from BUILD which might raise issue for image testing
which has different BUILD number but still uses the same software repositories used
by media from fresh installation. So registration url for image testing needs to be
tweaked a bit to also use the same BUILD number as fresh installation, for example,
starting from SLES 16.1 which provides transactional pre-built images, these images
have different BUILD number but still use SLES 16.1 repositories build of which are
reflected in BUILD_SLE.
=cut

sub render_scc_url {
    my $test_build = get_required_var('BUILD');
    my $main_build = (is_sle ? get_var('BUILD_SLE', get_required_var('BUILD')) : get_required_var('BUILD'));
    my $scc_url = get_var('SCC_URL', 'https://scc.suse.com');
    $scc_url =~ s/$test_build/$main_build/g if is_disk_image;
    return $scc_url;
}

=head2 query_installed_packages

  query_installed_packages(packages => 'package1,package2,package3')

Query whether provided packages are all installed by using 'rpm -q'. Return 1 if
all packages are already installed or 0 if any of them is not installed. The only
argument is packages which accepts list of package names separated by comma.
=cut

sub query_installed_packages {
    my %args = @_;
    $args{packages} //= '';

    croak('No packages to be checked') if (!$args{packages});
    my $ret = 0;
    $ret |= script_run("rpm -q $_") foreach (split(/,/, $args{packages}));
    return ($ret ? 0 : 1);
}

1;
