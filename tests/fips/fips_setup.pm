# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Summary: Setup fips mode for further testing:
#          Installation check - verify the setup of FIPS after installation
#          ENV mode - selected by FIPS_ENV_MODE
#          Kernel mode - setup fips=1 in kernel command line
#
# Maintainer: QE Security <none@suse.de>
# Tags: poo#39071, poo#105591, poo#105999, poo#109133, poo#211569

use Mojo::Base 'consoletest';
use testapi;
use bootloader_setup qw(add_grub_cmdline_settings change_grub_config);
use power_action_utils 'power_action';
use transactional qw(trup_call process_reboot);
use utils qw(zypper_call reconnect_mgmt_console script_retry);
use serial_terminal 'select_serial_terminal';
use Utils::Backends 'is_pvm';
use Utils::Architectures qw(is_aarch64 is_ppc64le is_s390x);
use version_utils qw(is_jeos is_sle_micro is_sle is_tumbleweed is_transactional is_microos);
use security::vendoraffirmation;
use security::certification;

my @vars = ('OPENSSL_FIPS', 'OPENSSL_FORCE_FIPS_MODE', 'LIBGCRYPT_FORCE_FIPS_MODE', 'NSS_FIPS', 'GNUTLS_FORCE_FIPS_MODE');

sub reboot_and_login {
    my $self = shift;

    is_transactional ? process_reboot(trigger => 1) : power_action('reboot', textmode => 1, keepconsole => is_pvm);
    reconnect_mgmt_console if is_pvm;
    $self->wait_boot if !is_transactional;
    is_ppc64le() ? select_console('root-console') : select_serial_terminal();
    return;
}

sub enable_fips {
    my $self = shift;

    if ((is_sle('>=15-SP4') || is_jeos || is_tumbleweed) && !is_transactional) {
        fips_mode_setup_enable();
        $self->reboot_and_login;
    } else {
        # on SL Micro 6.0+ we only need to reboot, no need to manually change grub.
        if (is_sle_micro('<6.0')) {
            change_grub_config('=\"[^\"]*', '& fips=1 ', 'GRUB_CMDLINE_LINUX_DEFAULT');
            trup_call('--continue grub.cfg');
        } elsif (!is_transactional) {
            add_grub_cmdline_settings('fips=1', update_grub => 1) unless (is_sle_micro || is_microos);
        }
        $self->reboot_and_login;
    }
}

sub is_fips_enabled {
    if (is_sle('>=15-SP4') || is_jeos || is_tumbleweed || is_microos) {
        return script_output("fips-mode-setup --check", proceed_on_failure => 1) =~
          m/FIPS mode is enabled\.\n.*\nThe current crypto policy \(FIPS\) is based on the FIPS policy\./;
    }
    return script_run(q(grep '^1$' /proc/sys/crypto/fips_enabled)) == 0
      && script_run("grep '^GRUB_CMDLINE_LINUX_DEFAULT.*fips=1' /etc/default/grub") == 0;
}

sub ensure_fips_enabled {
    die "FIPS is not properly enabled" unless is_fips_enabled();
    return;
}

# Run a step that needs the network. A short DNS failure can make the step
# fail (poo#211569). If the step fails, wait until zypper can refresh all
# repositories and run the step again. The step gets true on the last attempt.
sub retry_on_network {
    my ($name, $step) = @_;
    my $attempts = 3;
    for my $attempt (1 .. $attempts) {
        my $last = $attempt == $attempts;
        return if $step->($last);
        die "$name failed $attempts times" if $last;
        record_info('Retry', "$name failed (attempt $attempt of $attempts).\nRefresh the repositories and try again.");
        script_retry('zypper -n ref', timeout => 300, retry => 4, delay => 30, die => 0);
    }
    return;
}

# A network failure can give these exit codes:
# - 4: a service refresh failed, or the solver fails because a repository
#   was skipped.
# - 8: a download failed.
# - 104: a package was not found, because its repository was skipped.
# - 106: a repository was skipped.
# Do not accept these codes on the last attempt, so that zypper_call shows its
# diagnostics when it fails.
sub zypper_in {
    my ($pkgs) = @_;
    retry_on_network("zypper in $pkgs", sub {
            my ($last) = @_;
            return zypper_call("in $pkgs", exitcode => $last ? [0] : [0, 4, 8, 104, 106]) == 0;
    });
    return;
}

# fips-mode-setup installs packages with zypper, but it does not try again
# when the network fails. Run it again only when its zypper step failed:
# - "Installation of FIPS modules could not be completed": exit code 1.
# - "The pbl command or the fips pattern are missing": exit code 0, but the
#   boot loader does not get fips=1, so FIPS is off after the reboot.
sub fips_mode_setup_enable {
    my $log = '/tmp/fips-mode-setup.log';
    my $pattern = 'Installation of FIPS modules could not be completed|The pbl command or the fips pattern are missing';
    retry_on_network('fips-mode-setup --enable', sub {
            my $ret = script_run("fips-mode-setup --enable &> $log; rc=\$?; cat $log; (exit \$rc)", timeout => 300);
            my $zypper_error = script_run("grep -qE '$pattern' $log") == 0;
            die "fips-mode-setup --enable failed with exit code $ret" if $ret && !$zypper_error;
            return !$zypper_error;
    });
    return;
}

sub install_fips {
    if (is_transactional) {
        if (is_sle_micro('<6.0')) {
            trup_call("pkg install -t pattern microos-fips");
        } else {
            trup_call("setup-fips");
        }
        # crypto-policies script reports Cannot handle transactional systems.
    } elsif (((is_sle('>=15-SP4') || is_jeos || is_tumbleweed)) && !get_var("FIPS_ENV_MODE")) {
        zypper_in("crypto-policies-scripts");
        # Explicitly install openssl-3 on s390x SLE16 https://bugzilla.suse.com/show_bug.cgi?id=1247463
        zypper_in("openssl-3") if (is_s390x && is_sle('>=16'));
        install_vendor_affirmation_pkgs if (check_var('FIPS_USE_CERT_MODULE', '1') && is_sle('=15-SP7'));
    } elsif (is_sle('<=15-SP3') || get_var("FIPS_ENV_MODE")) {
        # No crypto-policies in older SLE
        zypper_in("-t pattern fips");
        # When using FIPS in env mode on >= 15-SP6, we need the command
        # update-crypto-policies, otherwise some tests will fail.
        zypper_in("crypto-policies-scripts") if is_sle('>=15-SP6');
        # Test Certification module on 15-SP7 only
        if (check_var('FIPS_USE_CERT_MODULE', '1') && is_sle('=15-SP7')) {
            install_certification_pkgs;
            check_installed_certification_pkgs;
        }
    }
    return;
}

sub run {
    my ($self) = @_;

    is_ppc64le() ? select_console('root-console') : select_serial_terminal();

    # For installation only. FIPS has already been setup during installation
    # (DVD installer booted with fips=1), so we only do verification here.
    if (get_var("FIPS_INSTALLATION")) {
        install_fips;
        ensure_fips_enabled;
        record_info 'Kernel Mode', 'FIPS kernel mode (for global) configured!';
        return;
    }

    if (get_var("FIPS_ENV_MODE")) {
        die 'FIPS kernel mode is required for this test!' if check_var('SECURITY_TEST', 'crypt_kernel');
        install_fips;

        env_bashrc();

        if (is_sle('>=15-SP6')) {
            env_systemd();
            assert_script_run "update-crypto-policies --set FIPS";
        }

        $self->reboot_and_login;
        record_info 'ENV Mode', 'FIPS environment mode (for single modules) configured!';
    } elsif (is_fips_enabled()) {
        record_info 'FIPS already enabled', 'Skipping FIPS setup';
    } else {
        install_fips;
        $self->enable_fips;
        ensure_fips_enabled;
    }
    return;
}

sub test_flags {
    return {milestone => 1, fatal => 1};
}

# create a systemd config file for env vars
sub env_systemd {
    my $cfg_file = '/etc/systemd/system.conf.d/enable-fips-mode.conf';
    my $content = "[Manager]\\n";
    $content .= "DefaultEnvironment=";
    foreach my $var (@vars) {
        $content .= "\"$var=1\" ";
    }
    $content .= "\\n";
    assert_script_run qq(echo -e "$content" > $cfg_file);
    return;
}

# add env vars to bashrc
sub env_bashrc {
    my $content = '';
    foreach my $var (@vars) {
        $content .= "export $var=1\\n";
    }
    assert_script_run qq(echo -e "$content" >> /etc/bash.bashrc);
    return;
}

1;
