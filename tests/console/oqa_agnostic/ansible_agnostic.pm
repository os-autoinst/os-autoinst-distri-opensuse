# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Run openQA-agnostic ansible tests
# Maintainer: Zoltan Balogh <zbalogh@suse.com>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils qw(zypper_call systemctl ensure_testuser_present);
use version_utils qw(is_sle is_transactional is_jeos);
use registration qw(add_suseconnect_product get_addon_fullname);
use transactional qw(trup_call check_reboot_changes);
use Utils::Architectures qw(is_s390x);
use agnosticTestRunner;

# ansible comes from different modules per product (poo#181136, poo#177528)
sub enable_ansible_modules {
    if (is_sle('=15-SP7')) {
        add_suseconnect_product(get_addon_fullname('sysm'));
        zypper_call '--gpg-auto-import-keys ref', retry_on_timeout => 1;
    }
    if (is_sle('<15-SP6') && !main_common::is_updates_tests()) {
        add_suseconnect_product(get_addon_fullname('desktop'));
        add_suseconnect_product(get_addon_fullname('sdk'));
        add_suseconnect_product(get_addon_fullname('phub'));
        zypper_call '--gpg-auto-import-keys ref', retry_on_timeout => 1;
    }
    if (is_sle('<15-SP4') && main_common::is_updates_tests()) {
        add_suseconnect_product(get_addon_fullname('phub'));
        zypper_call '--gpg-auto-import-keys ref', retry_on_timeout => 1;
    }
}

sub run {
    select_serial_terminal;

    # galaxy.ansible.com is down for maintenance and answers HTTP 503.
    # ansible-galaxy then aborts before installing the role. Report a soft
    # failure and let the next module run (poo#212306)
    my $galaxy_status = script_output('curl -s -o /dev/null -w "%{http_code}" --max-time 30 https://galaxy.ansible.com',
        timeout => 60, proceed_on_failure => 1);
    if ($galaxy_status eq '503') {
        record_soft_failure('poo#212306: galaxy.ansible.com returns HTTP 503, the ansible test cannot install its role');
        return;
    }

    enable_ansible_modules();

    # ansible-test and python3-yamllint are not shipped on SLE (bsc#1210875)
    my @pkgs = qw(sudo git-core ansible);
    push @pkgs, qw(ansible-test python3-yamllint) unless is_sle;
    if (is_transactional) {
        trup_call("pkg install @pkgs");
        check_reboot_changes;
    } else {
        zypper_call "in @pkgs", retry_on_timeout => 1;
    }

    systemctl 'start sshd';

    # s390x MinimalVM with wicked takes its transient hostname from the VLAN
    assert_script_run('hostnamectl --transient hostname susetest') if is_s390x && is_jeos && is_sle('<16');

    # The agnostic test does not create the test user. Provide it with the
    # test password for this module and for the later modules that log in as it.
    ensure_testuser_present;

    # Provide the ansible collection used by the test and set the login user
    assert_script_run 'mkdir -p ~/ansible_collections/openqa';
    assert_script_run 'curl ' . data_url('console/ansible/') . ' | cpio -id';
    assert_script_run 'mv data ~/ansible_collections/openqa/ansible';
    assert_script_run "sed -i 's/ANSIBLEUSER/$testapi::username/' ~/ansible_collections/openqa/ansible/hosts";

    my $test = agnosticTestRunner->new({
            language => 'python',
            name => 'testAnsible',
            domain => 'console',
            # PackageHub is enabled above only when the product needs it
            skip_phub => 1,
            run_timeout => 600,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
