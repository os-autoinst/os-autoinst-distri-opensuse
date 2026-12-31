# SUSE's openQA tests
#
# Copyright 2020 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

# Summary: Virtualization kernel functions
# Maintainer: qe-virt <qe-virt@suse.de>

package virt_autotest::kernel;

use base Exporter;
use Exporter;

use utils;
use strict;
use warnings;
use testapi;
use version_utils;

our @EXPORT = qw(check_virt_kernel newest_installed_build is_pkg_from_test_repo validate_mu_package);

sub check_virt_kernel {
    my %args = @_;
    my $target = $args{target} // 'localhost';
    my $suffix = $args{suffix} // '';
    my $log_file = $args{log_file} // '/tmp/virt_kernel.txt';
    my $go_to_target = $target eq 'localhost' ? '' : "ssh root\@$target";
    my $bootlog = (script_run("which journalctl") == 0) ? "journalctl -b" : "dmesg";

    record_info "KERNEL $target$suffix", "We are now checking kernel on $target$suffix.";
    assert_script_run qq(echo -e "\\n# $target$suffix:" >> $log_file);

    # Print the Welcome message containng the system version
    assert_script_run("$go_to_target grep -i ^welcome /etc/issue | tee -a $log_file");

    # Print the detected hypervisor (may be empty)
    script_run("$go_to_target $bootlog | grep -i 'Hypervisor Detected' | tee -a $log_file");

    # Print the system information
    assert_script_run("$go_to_target uname -a | tee -a $log_file");

    # Print the uptime
    assert_script_run("$go_to_target uptime | tee -a $log_file");

    # Print the list of repositories
    script_run("$go_to_target zypper lr -d");

    # Upload all the logs from the current boot
    assert_script_run("$go_to_target $bootlog | tee /tmp/bootlog-$target$suffix.txt");
    upload_logs("/tmp/bootlog-$target$suffix.txt");

    my $dmesg = "dmesg | grep -i 'fail\\|error\\|segmentation\\|stack\\|buffer' | grep -vi 'acpi\\|ERST\\|bar\\|mouse\\|vesafb\\|firmware\\|calibration\\|thermal\\|Correctable Errors\\|calibration failed\\|PM-Timer\\|dmi\\|irqstacks\\|auto-init\\|TSC ADJUST\\|xapic not enabled\\|Firmware\\|missing monitors config\\|perfctr\\|mitigation\\|vesa\\|ram buffer\\|microcode\\|frame\\|nmi\\|pci-dma\\|pm-timer\\|tsc\\|drm\\|hv_vmbus\\|floppy\\|fd0\\|nmi\\|x2apic\\|show_stack\\|dump_stack\\|pstore\\|pagetables\\|page allocation failure\\|amd64_edac_mod\\|FW version\\|Failed to check link status\\|task [0-9a-zA-Z]{4,16} task.stack: [0-9a-zA-Z]{4,16}\\|segfault at .* in libwicked.*.so'";
    if (script_run("$go_to_target $dmesg") != 1) {
        record_info('Softfail', "The $target needs to be checked manually!", result => 'softfail');
        assert_script_run("$go_to_target $dmesg | tee -a $log_file");
    }
    save_screenshot;
}

=head2 newest_installed_build

    my $build = newest_installed_build($last);

Return the newest installed build of a package as name-version-release.arch, or undef if the package
is not installed. C<$last> is the output of C<rpm -q --last E<lt>pkgE<gt>>, which lists the most
recently installed build first, one build per line followed by its install date.

=cut

sub newest_installed_build {
    my ($last) = @_;
    my ($first) = grep { /\S/ } split(/\n/, $last // '');
    return undef unless defined $first;
    my ($build) = split(/\s+/, $first =~ s/^\s+//r);
    return $build =~ /^\S+-[^-\s]+-[^-\s]+\.[^.\s]+$/ ? $build : undef;
}

=head2 is_pkg_from_test_repo

    is_pkg_from_test_repo($build, $search);

Return true if C<$build>, the newest installed build of a package, is also offered by a
C<TEST_E<lt>nE<gt>> repository. C<$search> is the output of
C<zypper search --match-exact --details E<lt>pkgE<gt>>. The check compares builds, not repository
names: a released repository may offer the same build and be the one zypper names. Older builds
that are still installed do not count.

=cut

sub is_pkg_from_test_repo {
    my ($build, $search) = @_;
    return 0 unless $build;
    foreach my $line (split(/\n/, $search)) {
        my (undef, $name, undef, $version, $arch, $repo) = map { s/^\s+|\s+$//gr } split(/\|/, $line);
        next unless defined $repo && $repo =~ /^TEST_\d+$/;
        return 1 if "$name-$version.$arch" eq $build;
    }
    return 0;
}

=head2 validate_mu_package

    validate_mu_package($pkg, target => $guest);

Verify that the newest installed build of C<$pkg> is offered by a C<TEST_E<lt>nE<gt>> repository
and that no newer build is available. Older installed builds, such as kernels kept from an earlier
update, are ignored. Run on C<localhost> or, with C<target>, over ssh on a guest.

=cut

sub validate_mu_package {
    my ($pkg, %args) = @_;
    my $target = $args{target} // 'localhost';
    my $go_to_target = $target eq 'localhost' ? '' : "ssh root\@$target";

    validate_script_output("$go_to_target zypper if $pkg", sub { m/up-to-date/ });
    my $build = newest_installed_build(script_output("$go_to_target rpm -q --last $pkg"));
    my $search = script_output("$go_to_target zypper search --match-exact --details $pkg");
    die "Newest installed build " . ($build // "of $pkg (none found)") . " on $target is not offered by any TEST repository:\n$search" unless is_pkg_from_test_repo($build, $search);
}

1;
