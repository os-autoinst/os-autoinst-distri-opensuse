# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Run openQA-agnostic python3-libnbd functional tests against a
# local qemu-nbd server, once for each python3 interpreter with a libnbd
# binding
# Package: python3-libnbd qemu-img
# Maintainer: QE Core <qe-core@suse.de>

use Mojo::Base 'opensusebasetest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use agnosticTestRunner;

# Return the libnbd Python binding packages in the repositories, for example
# ('python3-libnbd'). libnbd builds only for the default python3 today, a
# later python3XX-libnbd flavor is installed and tested without a change here.
sub libnbd_packages {
    my $out = script_output(q{zypper -n se -t package '/^python3[0-9]*-libnbd$/'}, proceed_on_failure => 1);
    my %seen;
    my @packages = grep { !$seen{$_}++ } $out =~ /\b(python3\d*-libnbd)\b/g;
    die 'No python3*-libnbd package available in the repositories' unless @packages;
    return @packages;
}

sub run {
    select_serial_terminal;
    my @packages = libnbd_packages();
    # qemu-img ships the qemu-img and qemu-nbd commands
    install_package("qemu-img @packages", trup_apply => 1);
    record_info('packages', script_output("rpm -q libnbd0 qemu-img @packages"));

    my $test = agnosticTestRunner->new({
            language => 'shell',
            name => 'testPythonLibnbd',
            domain => 'console',
            run_timeout => 300,
        }
    );
    $test->setup()->run_test()->parse_results()->cleanup();
}

1;
