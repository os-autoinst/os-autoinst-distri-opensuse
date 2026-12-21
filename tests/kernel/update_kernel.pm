# SUSE's openQA tests
#
# Copyright 2017-2022 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Package: kernel-azure kernel-devel dracut kmod-compat kernel-default
# Summary: This module installs maint update under test for kernel/kgraft to ltp work image
# Maintainer: QE Kernel <kernel-qa@suse.de>

package update_kernel;
use 5.018;
use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use utils;
use version_utils qw(is_sle is_sle_micro is_transactional package_version_cmp is_opensuse);
use bootloader_setup 'add_grub_cmdline_settings';
use qam;
use kernel;
use klp;
use power_action_utils 'power_action';
use repo_tools qw(add_qa_head_repo);
use registration qw(cleanup_registration register_product register_addons_cmd);
use Utils::Architectures 'is_zvm';
use Utils::Backends;
use LTP::utils;
use transactional;
use package_utils;
use nvidia_utils;

# kernel-azure is never released in pool, first release is in updates.
# Fix the chicken & egg problem manually.
sub first_azure_release {
    my ($self, $repo) = @_;

    fully_patch_system;
    remove_kernel_packages();
    $self->add_update_repos($repo);
    zypper_call("ref");
    zypper_call("in -l kernel-azure", exitcode => [0, 100, 101, 102, 103], timeout => 700);
    zypper_call('in kernel-devel');
}

sub first_nvidia_release {
    my ($self, $repo) = @_;

    fully_patch_system;
    $self->add_update_repos($repo);
    install_package(nvidia_utils::get_nvidia_driver(variant => 'cuda'));
}

sub prepare_kernel {
    my ($self, $kernel_name) = @_;

    fully_patch_system;
    remove_kernel_packages();
    zypper_call("in -l ${kernel_name}", exitcode => [0, 100, 101, 102, 103], timeout => 700);
    check_kernel_package($kernel_name);
    power_action('reboot', textmode => 1);
    reconnect_mgmt_console if is_pvm;
    boot_to_console($self);
}

sub update_kernel {
    my ($self, $repo, $incident_id) = @_;
    my $devel_pack = get_kernel_devel_flavor;

    fully_patch_system;
    install_package("--recommends $devel_pack", trup_reboot => 1)
      if (!is_sle('<12') && !(check_var('SLE_PRODUCT', 'slert') &&
            is_sle_micro('<6.2')) && !is_sle_micro('<6.0'));

    $self->add_update_repos($repo);
    zypper_call("ref");

    #Get patch list related to incident
    my $patches = '';
    $patches = get_patches($incident_id, $repo);

    if (!$patches) {
        if (get_var('FLAVOR') =~ /-Increments|-Updates$/) {
            $self->record_soft_failure_result('There are no relevant updates.');
            return;
        }

        die "Patch isn't needed";
    }
    else {
        # Use single patch or patch list
        if (is_transactional) {
            # Proceed with transactional-update patch. Also handle zypper
            # updates which may require running patch twice.
            fully_patch_system;
        } else {
            zypper_call("in -l -t patch $patches", exitcode => [0, 102, 103], log => 'zypper.log', timeout => 1400);
        }
    }
}

sub mod_rpm_info {
    my $module = shift;
    script_output("rpm -qf /$module");
    script_output("modinfo /$module");
}

sub kgraft_state {
    script_run("ls -lt /boot >/tmp/lsboot");
    upload_logs("/tmp/lsboot");
    script_run("cat /tmp/lsboot");

    my $kver = script_output("uname -r");
    my $module;

    chomp $kver;
    script_run("lsinitrd /boot/initrd-$kver | grep patch");
    $module = script_output("lsinitrd /boot/initrd-$kver | awk '/-patch-.*ko\$/ || /livepatch-.*ko\$/ {print \$NF}'");

    if (check_var('REMOVE_KGRAFT', '1')) {
        die 'Kgraft module exists when it should have been removed' if $module;
    }
    else {
        mod_rpm_info($module);
    }

    script_run("uname -a");
}

sub override_shim {
    my $version = shift;

    my $shim_versions = {
        '12-SP2' => [['4.4.121-92.135.1', '0.9-20.3']],
        '12-SP3' => [
            ['4.4.180-94.124.1', '14-25.3.2'],
            ['4.4.180-94.138.1', '15+git47-25.11.1'],
        ],
        '12-SP4' => [
            ['4.12.14-95.54.1', '14-25.6.1'],
            ['4.12.14-95.68.1', '15+git47-25.11.1'],
        ],
        '12-SP5' => [
            ['4.12.14-122.26.1', '14-25.6.1'],
            ['4.12.14-122.60.1', '15+git47-25.11.1']
        ],
        '15' => [
            ['4.12.14-150.52.1', '14-7.10.1'],
            ['4.12.14-150.66.1', '15+git47-7.15.1'],
        ],
        '15-SP1' => [
            ['4.12.14-197.45.1', '15+git47-3.3.1'],
            ['4.12.14-197.83.1', '15+git47-3.13.1']
        ],
        '15-SP2' => [
            ['5.3.18-22.2', '15+git47-3.3.1'],
            ['5.3.18-24.49.2', '15+git47-3.13.1']
        ]
    };
    my $version_list;

    for my $sle (keys %$shim_versions) {
        if (is_sle("=$sle")) {
            $version_list = $shim_versions->{$sle};
            last;
        }
    }

    return if !defined $version_list;

    for my $pair (@$version_list) {
        if (package_version_cmp($version, $$pair[0]) <= 0) {
            my $shim = 'shim-' . $$pair[1];
            enter_trup_shell(global_options => '-c') if is_transactional;
            zypper_call("in -f $shim");
            zypper_call("al $shim");
            exit_trup_shell if is_transactional;
            return;
        }
    }
}

sub install_lock_kernel {
    my $kernel_version = shift;
    my $src_version = shift;
    my $kernel_package = get_kernel_flavor;

    # Pre-Boothole (CVE 2020-10713) kernel compatibility workaround.
    # Machines with SecureBoot enabled will refuse to boot old kernels
    # with latest shim. Downgrade shim to allow livepatch tests to boot.
    if (get_var('SECUREBOOT') && get_var('KGRAFT')) {
        override_shim($kernel_version);
    }

    # remove all kernel related packages from system
    my @lpackages = remove_kernel_packages();
    my %packver = (
        'kernel-devel' => $src_version,
        'kernel-devel-rt' => $src_version,
        'kernel-macros' => $src_version,
        'kernel-source' => $src_version,
        'kernel-source-rt' => $src_version
    );

    my @packages = ($kernel_package, get_kernel_devel_flavor,
        get_kernel_devel_libs, get_kernel_source_flavor);

    push @packages, 'kernel-macros' if $kernel_package eq 'kernel-default';
    push @lpackages, @packages;

    # add explicit version to each package
    foreach my $package (@packages) {
        $package .= '-' . ($packver{$package} // $kernel_version);
    }

    # Workaround for kgraft installation issue due to Retbleed mitigations
    push @packages, 'crash-kmp-default-7.2.1_k4.12.14_122.124'
      if is_sle('=12-SP5') && !check_var('SLE_PRODUCT', 'slert');

    # install and lock needed kernel
    enter_trup_shell(global_options => '-c') if is_transactional;
    zypper_call("in " . join(' ', @packages), exitcode => [0, 102, 103, 104], timeout => 1400);
    zypper_call("al " . join(' ', @lpackages));
    exit_trup_shell if is_transactional;
}

sub add_update_repos {
    my ($self, $repo) = @_;

    my @repos = split(",", $repo);
    while (my ($i, $val) = each(@repos)) {
        my $cur_repo = "kernel-update-$i";
        zypper_call("ar -G $val $cur_repo");
        my $pkgs = zypper_search("-s -t package -r $cur_repo");
        $self->{repos}->{$cur_repo} = $pkgs;
    }
}

sub enable_update_repos {
    my ($self, $enable) = @_;
    my $arg = ($enable // 1) ? '-e' : '-d';

    for my $repo (keys %{$self->{repos}}) {
        zypper_call("mr $arg $repo");
    }
}

sub prepare_increment_livepatch {
    my ($self, $kflavor, $kver) = @_;

    my $klp_pkg;
    while (my ($cur_repo, $pkgs) = each(%{$self->{repos}})) {
        foreach my $pkg (@$pkgs) {
            my $cur_pkg = is_klp_pkg($pkg);
            if ($cur_pkg && $$cur_pkg{kflavor} eq $kflavor && $$cur_pkg{kver} eq $kver && (!defined($klp_pkg) || $$cur_pkg{version} > $$klp_pkg{version})) {
                $klp_pkg = $cur_pkg;
            }
        }
    }

    die "No kernel livepatch package found" unless $klp_pkg;
    $kver = find_version("kernel-$kflavor", $kver);
    install_klp_product($kver);
    return $klp_pkg;
}

sub prepare_kgraft {
    my ($self, $repo, $incident_id) = @_;

    #add repository with tested patch
    my $incident_klp_pkg;
    my @all_pkgs;

    $self->add_update_repos($repo);
    $self->enable_update_repos(0) unless get_var('NO_DISABLE_REPOS');

    while (my ($cur_repo, $pkgs) = each(%{$self->{repos}})) {
        foreach my $pkg (@$pkgs) {
            my $cur_klp_pkg = is_klp_pkg($pkg);
            if ($cur_klp_pkg) {
                if ($incident_klp_pkg) {
                    die "Multiple kernel live patch packages found: \"$$incident_klp_pkg{name}-$$incident_klp_pkg{version}\" and \"$$cur_klp_pkg{name}-$$cur_klp_pkg{version}\"";
                }
                else {
                    $incident_klp_pkg = $cur_klp_pkg;
                }
            }
        }

        push @all_pkgs, @$pkgs;
    }

    if (!$incident_klp_pkg) {
        die "No kernel livepatch package found";
    }

    fully_patch_system;

    my $kernel_name = 'kernel-' . $$incident_klp_pkg{kflavor};
    my $src_name = get_kernel_source_flavor;

    $self->enable_update_repos(1) if get_var('FLAVOR') =~ /-Updates-Staging/ && !get_var('NO_DISABLE_REPOS');
    my $kernel_version = find_version($kernel_name, $$incident_klp_pkg{kver});
    my $src_version = find_version($src_name, $$incident_klp_pkg{kver});
    install_lock_kernel($kernel_version, $src_version);
    $self->enable_update_repos(0) if get_var('FLAVOR') =~ /-Updates-Staging/ && !get_var('NO_DISABLE_REPOS');

    install_klp_product($kernel_version);

    if (check_var('REMOVE_KGRAFT', '1') && @all_pkgs) {
        my $pversion = join(' ', map { $$_{name} } @all_pkgs);
        zypper_call("rm " . $pversion);
    }

    check_kernel_package($kernel_name);
    power_action('reboot', textmode => 1);
    reconnect_mgmt_console if is_pvm || get_var('LTP_BAREMETAL');

    return $incident_klp_pkg;
}

sub downgrade_kernel {
    my $kver = shift;
    my $kernel_package = get_kernel_flavor;
    my $src_package = get_kernel_source_flavor;

    fully_patch_system;

    my $kernel_version = find_version($kernel_package, $kver);
    my $src_version = find_version($src_package, $kver);
    install_lock_kernel($kernel_version, $src_version);
}

sub find_version {
    my ($packname, $version_fragment) = @_;
    my $verlist = zypper_search("-s --match-exact -t package $packname");
    my $version_arg = $version_fragment;

    $version_fragment =~ s/\./\\./g;

    for my $item (@$verlist) {
        if ($$item{version} =~ qr/^$version_fragment\./) {
            die "$packname-$version_arg is retracted."
              if $$item{status} =~ m/^.R/;
            return $$item{version};
        }
    }

    die "$packname-$version_arg not found in repositories.";
}

sub start_heavy_load {
    my @pids;
    my $root = get_ltproot;

    script_run("grep -v 'module\\|add_key' $root/runtest/syscalls >$root/runtest/syscalls.klp");

    for my $runfile (qw(syscalls.klp ltp-aiodio.part4)) {
        push @pids, background_script_run("yes | $root/runltp -f $runfile &>/dev/null");
    }

    return \@pids;
}

sub update_kgraft {
    my ($self, $incident_klp_pkg, $repo, $incident_id) = @_;
    my $args;

    $self->enable_update_repos(1);

    # Get patch list related to incident
    $args = '--issue="live patch"'
      if (is_sle('>=16.0') || is_sle_micro('>=6.0')) && get_var('FLAVOR') !~ m/-Updates-Staging$/;
    my $patches = get_patches($incident_id, $repo, $args);

    if ($incident_id && !($patches)) {
        die "Patch isn't needed";
    }
    else {
        script_run(qq{rpm -qa --qf "%{NAME}-%{VERSION}-%{RELEASE} (%{INSTALLTIME:date})\\n" | sort -t '-' > /tmp/rpmlist.before});
        upload_logs('/tmp/rpmlist.before');

        my $pids = start_heavy_load;

        # warm up system
        sleep 15;

        if (is_sle || is_sle_micro('6.2+')) {
            install_package("-t patch $patches", timeout => 2100);
        } elsif (is_sle_micro) {
            trup_call('pkg in kernel-livepatch-$(uname -r | sed s/\\\./_/g)');
        } else {
            die "The current distribution does not support kernel live patching.";
        }

        #kill HEAVY-LOAD scripts
        script_run("kill -s INT -- " . join(' ', map { "-$_" } @$pids));

        script_run(qq{rpm -qa --qf "%{NAME}-%{VERSION}-%{RELEASE} (%{INSTALLTIME:date})\\n" | sort -t '-' > /tmp/rpmlist.after});
        upload_logs('/tmp/rpmlist.after');

        reboot_on_changes if is_sle_micro;

        my $installed_klp_pkg =
          find_installed_klp_pkg($$incident_klp_pkg{kver},
            $$incident_klp_pkg{kflavor});
        if (!$installed_klp_pkg) {
            die "No kernel livepatch package installed after update";
        }
        elsif (!klp_pkg_eq($installed_klp_pkg, $incident_klp_pkg)) {
            die "Unexpected kernel livepatch package installed after update";
        }

        verify_klp_pkg_patch_is_active($incident_klp_pkg);
        verify_klp_pkg_installation($incident_klp_pkg);
    }
}

sub install_kotd {
    my $repo = shift;
    my $kernel_flavor = get_kernel_flavor;
    my $devel_flavor = get_kernel_devel_flavor;
    my $src_flavor = get_kernel_source_flavor;
    fully_patch_system;
    remove_kernel_packages;
    zypper_ar($repo, name => 'KOTD', priority => 90, no_gpg_check => 1);
    install_package("-r KOTD $kernel_flavor", trup_continue => 1);
    install_available_packages("$kernel_flavor-extra $kernel_flavor-optional", repo => 'KOTD');
    my $kver = script_output("rpm -q --qf '%{VERSION}-%{RELEASE}' $kernel_flavor");
    install_package("$src_flavor=$kver kernel-syms=$kver", trup_continue => 1);
    install_package("--recommends $devel_flavor", trup_continue => 1);
}

sub cleanup_kernel_repos {
    # Detect leftover kernel update repositories by name (present when this
    # image already went through a kernel update, e.g. a published KOTD
    # image). If none exist, there is nothing to clean up.
    my @stale = grep { /^(KOTD|kernel-update-\d+)$/ } map { $$_{alias} } @{zypper_repos()};
    return unless @stale;

    # Remove locks on all installed kernel packages, otherwise
    # remove_kernel_packages() fails in the install branches.
    my @kpkgs = grep { m/^kernel-(?!firmware)/ }
      map { $_->{name} } @{zypper_search('-i kernel')};
    zypper_call('rl ' . join(' ', @kpkgs)) if @kpkgs;

    # Remove the stale repositories so a new KOTD_REPO takes effect.
    zypper_call('rr ' . join(' ', @stale));

    # Remove LTP to avoid conflicts with the following install_ltp
    zypper_call('rm ltp ltp-stable', exitcode => [0, 104]);
    script_run('rm -rf ' . get_ltproot(0) . ' ' . get_ltproot(1));
}

sub update_kgraft_under_load {
    my ($self, $incident_klp_pkg, $repo, $incident_id) = @_;

    # dependencies for heavy load script
    add_qa_head_repo;
    install_package("ltp-stable", trup_reboot => 1);

    # update kgraft patch under heavy load
    $self->update_kgraft($incident_klp_pkg, $repo, $incident_id);

    enter_trup_shell if is_transactional;
    zypper_call("rr qa-head");
    zypper_call("rm ltp-stable");
    exit_trup_shell if is_transactional;

    verify_klp_pkg_patch_is_active($incident_klp_pkg);
}

sub boot_to_console {
    my ($self) = @_;

    select_console('sol', await_console => 0) if is_ipmi;
    $self->wait_boot;
    select_serial_terminal;
    setup_kernel_logging;
}

sub finish_update {
    my ($self) = @_;

    if (is_transactional) {
        reboot_on_changes;
    } elsif (!get_var('KGRAFT')) {
        power_action('reboot', textmode => 1);
        reconnect_mgmt_console if is_pvm || is_ipmi;
        $self->wait_boot if get_var('LTP_BAREMETAL');
    }
}

sub install_requirements {
    my @requirements;
    my $flavor = get_var('FLAVOR');

    if ($flavor =~ /Utils/) {
        @requirements = qw(
          rasdaemon
          libnvme1
          nvme-cli
          rdma-core
          rdma-ndd
          librdmacm1
          blktrace
          bpftrace
          bcc-tools
          libbcc0
          tcpdump
          kdump
          crash
          makedumpfile
          nfs-client
          nfs-kernel-server
          open-iscsi
          multipath-tools
          liburing2
          net-tools
        );
    } elsif ($flavor =~ /Nvidia(?!64kb)/) {
        # Nvidia driver flavors only, not kernel-nvidia64kb
        return if get_var('NVIDIA_FIRST_RELEASE');
        @requirements = nvidia_utils::get_nvidia_driver(variant => 'cuda');
    } elsif ($flavor =~ /Base/) {
        @requirements = qw(kdump);
    } elsif ($flavor =~ /Immutable/) {
        @requirements = qw(
          rasdaemon
          kdump
          crash
          makedumpfile
        );
    } else {
        record_info("Requirements", "There are no special requirements for $flavor");
        return;
    }
    record_info("Requirements", "Installing requirements for $flavor");
    install_package(join(' ', @requirements), trup_apply => 1);
}

sub run {
    my $self = shift;
    my $kernel_package = get_kernel_flavor;

    $self->{repos} = {};

    if (((is_ipmi || is_pvm || is_zvm) && get_var('LTP_BAREMETAL')) || (is_transactional && (get_var('FLAVOR', '') !~ /Immutable/))) {
        # System is already booted after installation, just switch terminal
        select_serial_terminal;
    } else {
        boot_to_console($self);
    }

    # Mask all scheduled systemd timers, they interfere with long-running tests (poo#211946)
    disable_all_timers() if is_sle_micro('>=6.0') || is_sle('>=16.0');

    # Re-register the system if its SCC registration is invalid
    if (is_sle && get_var('SCC_REGCODE')) {
        my $status = script_output('SUSEConnect --status-text', proceed_on_failure => 1);
        if ($status =~ /Invalid system credentials/) {
            record_info('Registration status', $status . "\n\nRe-registering the system.");
            enter_trup_shell(global_options => '-c') if is_transactional;
            cleanup_registration();
            register_product();
            exit_trup_shell if is_transactional;
            register_addons_cmd() if get_var('SCC_ADDONS');
            reboot_on_changes if is_transactional;
        }
    }

    # Install requirements for SLE 16 staging tests
    install_requirements if get_var('FLAVOR') =~ /Updates-Staging/;

    # Clean up leftover kernel update repositories, locks and LTP from a
    # previous kernel update (e.g. a republished KOTD image) so the
    # installation below can proceed with fresh settings.
    cleanup_kernel_repos;

    my $repo = get_var('KOTD_REPO');
    $repo = get_var('OS_TEST_REPOS') if (!defined($repo) && (is_sle_micro('>=6.0') || (is_sle('16+'))));
    my $incident_id = undef;
    my $grub_param = get_var('APPEND_GRUB_PARAMS');

    add_grub_cmdline_settings($grub_param) if defined $grub_param;
    add_extra_customer_repositories;
    zypper_call('al kernel-rt_debug') if check_var('SLE_PRODUCT', 'slert');

    if (get_var('KERNEL_VERSION')) {
        my $kver = get_var('KERNEL_VERSION');

        if ($repo) {
            $self->add_update_repos($repo);
            $self->enable_update_repos(0) unless get_var('NO_DISABLE_REPOS');
        }

        downgrade_kernel($kver);
        check_kernel_package($kernel_package);
        power_action('reboot', textmode => 1);

        if (get_var('KGRAFT')) {
            my $kflavor = $kernel_package =~ s/^kernel-//r;

            boot_to_console($self);
            my $klp_pkg = $self->prepare_increment_livepatch($kflavor, $kver);
            $self->update_kgraft_under_load($klp_pkg, $repo);
            kgraft_state;
            reboot_on_changes if is_transactional;
        }
        else {
            $self->wait_boot if get_var('LTP_BAREMETAL') || is_transactional;
        }

        return;
    }

    if (is_kernel_validation_flavor || check_var('FLAVOR', 'Server-DVD-Updates') || (is_opensuse && !$repo)) {
        record_info('Kernel flavor', $kernel_package);
        $self->prepare_kernel($kernel_package) if $kernel_package ne get_initial_kernel_flavor;
        check_kernel_package($kernel_package);
        $self->finish_update;
        return;
    }

    unless ($repo) {
        $repo = get_required_var('INCIDENT_REPO');
        $incident_id = get_required_var('INCIDENT_ID');
    }

    if (get_var('KGRAFT')) {
        my $incident_klp_pkg = $self->prepare_kgraft($repo, $incident_id);
        boot_to_console($self);

        if (!check_var('REMOVE_KGRAFT', '1')) {
            $self->update_kgraft_under_load($incident_klp_pkg, $repo, $incident_id);
        }

        kgraft_state;
    }
    elsif (get_var('AZURE_FIRST_RELEASE')) {
        $self->first_azure_release($repo);
    }
    elsif (get_var('NVIDIA_FIRST_RELEASE')) {
        $self->first_nvidia_release($repo);
    }
    elsif (get_var('KOTD_REPO')) {
        install_kotd($repo);
    }
    elsif ($kernel_package ne get_initial_kernel_flavor) {
        $self->prepare_kernel($kernel_package);
        $self->update_kernel($repo, $incident_id);
    }
    else {
        $self->update_kernel($repo, $incident_id);
    }

    check_kernel_package($kernel_package);
    $self->finish_update;
}

sub test_flags {
    return {fatal => 1};
}
1;

=head1 Configuration

=head2 INCIDENT_REPO

Comma-separated repository URL list with packages to be tested. Used together
with KGRAFT, AZURE or in the default case. Mutually exclusive with KOTD_REPO.
INCIDENT_ID variable must be set to maintenance incident number.

=head2 KGRAFT

When KGRAFT variable evaluates to true, the incident is a kgraft/livepatch
test. Install one of the older released kernels and apply kgraft/livepatch
from incident repository to it.

=head2 AZURE

When AZURE variable evaluates to true, the incident is a public cloud kernel
test. Uninstall kernel-default and install kernel-azure instead. Then update
kernel as in the default case.

=head3 AZURE_FIRST_RELEASE

When AZURE_FIRST_RELEASE evaluates to true, install kernel-azure directly
from incident repository and update system. This is a chicken&egg workaround
because there is never any kernel-azure package in the pool repository.

=head2 KERNEL_BASE

When KERNEL_BASE variable evaluates to true, the job should test the
alternative minimal kernel. Uninstall kernel-default and install
kernel-default-base instead. Then update kernel as in the default case.

=head2 COCO

When COCO variable evaluates to true, the job should test the kernel-coco from
Confidential Computing Module. Uninstall kernel-default and install kernel-coco
instead. Then update kernel as in the default case.

=head2 KERNEL_64KB

When KERNEL_64KB variable evaluates to true, the job should test the kernel-64kb.
Uninstall kernel-default and install kernel-64kb instead. Then update kernel as
in the default case.

=head2 KERNEL_VERSION

Install the kernel version set in this variable instead of the latest update.

=head2 KOTD_REPO

Repository URL for installing kernel of the day packages. Update system and
install new kernel using the simplified installation method.

=head2 NO_DISABLE_REPOS

Skip temporarily disabling update repos after they have been added. This
means that they will be used during preparatory system update.

=head3 NVIDIA_FIRST_RELEASE

When NVIDIA_FIRST_RELEASE evaluates to true, install nvidia driver directly
from incident repository and update system.
