# SUSE's openQA tests
#
# Copyright 2019-2024 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: openssh
# Summary: This tests will deploy the public cloud instance, create user,
#   prepare ssh config and permit password login
#
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'publiccloud::basetest';
use publiccloud::ssh_interactive qw(select_host_console);
use testapi;
use version_utils;
use utils;
use publiccloud::utils;

sub run {
    my ($self, $args) = @_;

    # If someone schedules a publiccloud run with a custom SCHEDULE this causes
    # the test to break, because we need to pass $args, so dying earlier and with clear message about root cause
    die('Note: Running publiccloud with a custom SCHEDULE is not supported') if (!defined $args);

    select_host_console();    # select console on the host, not the PC instance

    # Prevent kernel messages of the helper VM to contaminate the serial console
    # this is needed on our ext4-based helper VM to avoid kernel messages from overlayfs
    # to confuse openQA
    assert_script_run("dmesg -n emerg");

    my $additional_disk_size = get_var('PUBLIC_CLOUD_HDD2_SIZE', 0);
    my $additional_disk_type = get_var('PUBLIC_CLOUD_HDD2_TYPE', '');    # Optional variable, also if PUBLIC_CLOUD_HDD2_SIZE is set

    # Create public cloud instance
    my %instance_args;
    $instance_args{use_extra_disk} = {size => $additional_disk_size, type => $additional_disk_type} if ($additional_disk_size > 0);

    $args->{my_provider} = $self->provider_factory();
    $args->{my_instance} = $args->{my_provider}->create_instance(%instance_args);
    my $provider = $self->{my_provider} = $args->{my_provider};
    my $instance = $args->{my_instance};
    $instance->wait_for_ssh(scan_ssh_host_key => 1);

    # sshd can be reachable before first-boot provisioning granted the user sudo
    $instance->wait_for_sudo();

    $provider->initialize_logging($instance);
    # Add additional authorized_keys for human users
    add_additional_authorized_keys($instance);

    # ssh-tunnel settings
    prepare_ssh_tunnel($instance) if (is_tunneled());

    # azure images based on sle12-sp{4,5} code streams come with commented entries 'Defaults targetpw' in /etc/sudoers
    # because the Azure Linux agent creates an entry in /etc/sudoers.d for users without the NOPASSWD flag
    # this is an exception in comparision with other images
    if (is_sle('<15') && is_azure) {
        $instance->ssh_assert_script_run(q(sudo sed -i "/Defaults targetpw/s/^#//" /etc/sudoers));
    }

    # We expect that the testapi user (typically 'bernhard') is allowed to run sudo commands
    $instance->ssh_assert_script_run("echo \"$testapi::username ALL=(ALL) ALL\" | sudo tee /etc/sudoers.d/010_openqa");
}

sub test_flags {
    return {
        fatal => 1,
        milestone => 1,
        no_rollback => 1
    };
}

sub post_fail_hook {
    my ($self) = @_;

    my $last = eval { script_output('tail -n 1 /var/tmp/ssh_sut.log', proceed_on_failure => 1) } // '';
    force_soft_failure('bsc#1277324 - google-guest-agent does not write authorized_keys after the useradd/NSS race')
      if (is_gce() && $last =~ /Permission denied \(publickey/);

    $self->SUPER::post_fail_hook;
}

1;
