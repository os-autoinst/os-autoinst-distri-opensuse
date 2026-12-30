# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: uuidd util-linux
# Summary: Test uuidd daemon and UUID generation
# Maintainer: QE Core <qe-core@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use utils 'systemctl';

sub run {
    select_serial_terminal;

    # Install uuidd daemon package using package_utils
    install_package('uuidd', trup_apply => 1);

    # Start and check uuidd service is active
    systemctl('start uuidd.service');
    systemctl('is-active uuidd.service');

    # Validate UUID generation via uuidd and uuidgen: random UUIDs are
    # version 4, time-based ones version 1, both of the RFC 4122 variant
    my $random = qr/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
    my $time = qr/^[0-9a-f]{8}-[0-9a-f]{4}-1[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
    validate_script_output('uuidd -r', $random);
    validate_script_output('uuidd -t', $time);
    validate_script_output('uuidgen --random', $random);
    validate_script_output('uuidgen --time', $time);
    # Repeated calls give distinct UUIDs, and time-based ones increasing timestamps
    validate_script_output('for i in $(seq 10); do uuidd -r; uuidgen --random; done | sort -u | wc -l', qr/^20$/);
    assert_script_run(q(for i in $(seq 10); do uuidd -t; done | awk -F- '{print substr($3, 2) $2 $1}' | sort -c -u));
}


sub test_flags {
    return {fatal => 1};
}

1;

