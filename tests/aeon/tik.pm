# SUSE's openQA tests
#
# Copyright SUSE LLC and contributors
# SPDX-License-Identifier: FSFAP

# Summary: Test Aeon installation with tik

# Maintainer: Jan-Willem Harmannij <jwharmannij at gmail com>

use Mojo::Base 'basetest';
use testapi;

sub run {
    my $encryption_mode = get_var('AEON_ENCRYPTION_MODE', 'low');

    # Use the common password as passphrase
    my $encryption_passphrase = $testapi::password;

    # wait for welcome screen to appear, this can take a while
    assert_screen 'tik-welcome', 600;

    # close GNOME Overview
    send_key 'esc';

    # press "Install Now"
    assert_and_click 'tik-welcome-2';

    # select encryption mode
    assert_and_click('tik-select-encryption-mode', point_id => $encryption_mode);

    # confirm disk erasure
    assert_and_click 'tik-confirm-erase-disk';

    # deploy
    assert_screen 'tik-deploying-image';

    # setup passphrase in medium encryption mode
    if ($encryption_mode eq 'medium') {
        assert_screen 'tik-set-encryption-passphrase-1', 600;
        send_key 'ret';

        # input a passphrase
        assert_screen 'tik-set-encryption-passphrase-2';
        type_string $encryption_passphrase;
        send_key 'ret';
        assert_screen 'tik-set-encryption-passphrase-3';

        # repeat the passphrase
        type_string $encryption_passphrase;
        send_key 'ret';
    }

    # confirm the encryption recovery key
    assert_screen 'tik-encryption-recovery-key', 600;
    send_key 'ret';

    # confirm reboot
    assert_screen 'tik-installation-complete';
    send_key 'ret';
}

1;
