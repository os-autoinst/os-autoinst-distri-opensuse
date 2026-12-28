# Copyright 2019-2022 SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package x11utils;

use base Exporter;
use Exporter;

use strict;
use warnings;
use testapi;
use version_utils qw(is_sle is_leap is_plasma6);
use utils qw(assert_and_click_until_screen_change type_string_slow);
use Utils::Architectures;
use Utils::Backends qw(is_pvm is_qemu);
use Utils::Logging 'read_ulog';

our @EXPORT = qw(
  desktop_runner_hotkey
  ensure_unlocked_desktop
  ensure_fullscreen
  update_x11_vt
  handle_additional_polkit_windows
  handle_login
  handle_logout
  handle_relogin
  handle_welcome_screen
  select_user_gnome
  turn_off_screensaver
  turn_off_kde_screensaver
  turn_off_plasma_tooltips
  turn_off_plasma_screen_energysaver
  turn_off_plasma_screenlocker
  turn_off_gnome_screensaver
  turn_off_gnome_screensaver_for_gdm
  turn_off_gnome_screensaver_for_running_gdm
  turn_off_gnome_suspend
  turn_off_gnome_show_banner
  untick_welcome_on_next_startup
  start_root_shell_in_xterm
  x11_start_program_xterm
  default_gui_terminal
  close_gui_terminal
  handle_gnome_activities
  save_print_file
);

=head1 NAME

x11utils - Collection of helper methods for X11 tests


=head1 SYNOPSIS

  use x11utils;

Collection of helper methods for X11 tests, including login/logout, screen locking and unlocking, and desktop runner hotkey.

=cut

=head2 desktop_runner_hotkey

 desktop_runner_hotkey();

Returns the hotkey for the desktop runner according to the used
desktop

=cut

sub desktop_runner_hotkey { check_var('DESKTOP', 'minimalx') ? 'ctrl-alt-spc' : 'alt-f2' }


=head2 ensure_unlocked_desktop

 ensure_unlocked_desktop();

if stay under tty console for long time, then check
screen lock is necessary when switch back to x11
all possible options should be handled within loop to get unlocked desktop

=cut

sub ensure_unlocked_desktop {
    my $counter = 10;

    # press key to update screen, wait shortly before and after to not match cached screen
    my $wait_time = get_var('UPGRADE') ? 10 : 3;
    wait_still_screen($wait_time, timeout => 15);
    send_key 'ctrl';
    wait_still_screen($wait_time, timeout => 15);
    while ($counter--) {
        my @tags = qw(displaymanager displaymanager-password-prompt generic-desktop screenlock screenlock-password authentication-required-user-settings authentication-required-modify-system guest-disabled-display oh-no-something-has-gone-wrong);
        push(@tags, 'blackscreen') if get_var("DESKTOP") =~ /minimalx|xfce/;    # Only xscreensaver and xfce have a blackscreen as screenlock
        push(@tags, 'gnome-activities') if check_var('DESKTOP', 'gnome');
        push(@tags, 'gnome-activities') if (!check_var('DESKTOP', 'gnome') && get_var("FIPS_ENABLED") && is_pvm);
        # For PowerVM x11 access in FIPS mode, we can connect it via vnc even in textmode
        # Add some wait time for PowerVM due to performance issue
        my $timeout = is_pvm ? '120' : '30';
        assert_screen(\@tags, timeout => $timeout, no_wait => 1);
        # Starting with GNOME 40, upon login, the activities screen is open (assuming the
        # user will want to start something. For openQA, we simply press 'esc' to close
        # it again and really end up on the desktop
        if (match_has_tag('gnome-activities')) {
            send_key 'esc';
            # Send the key 'esc' again on PowerVM setup to make sure it can switch to generic desktop
            if (get_var("FIPS_ENABLED") && is_pvm) {
                send_key 'esc';
                wait_still_screen 5;
            }
            @tags = grep { !/gnome-activities/ } @tags;
        }
        if (match_has_tag 'oh-no-something-has-gone-wrong') {
            # bsc#1159950 - gnome-session-failed is detected
            # Note: usually happens on *big* hardware with lot of cpus/memory
            record_soft_failure 'bsc#1159950 - [Build 108.1] openQA test fails in first_boot - gnome-session-failed is detected';
            select_console 'root-console';    # Workaround command should be executed on a root console
            script_run 'kill $(ps -ef | awk \'/[g]nome-session-failed/ { print $2 }\')';
            select_console 'x11', await_console => 0;    # Go back to X11
        }
        if (match_has_tag 'displaymanager') {
            if (check_var('DESKTOP', 'minimalx')) {
                type_string "$username";
                save_screenshot;
            }
            # Always select user if DM_NEEDS_USERNAME is set
            if ((!check_var('DESKTOP', 'gnome') || (is_sle('<15') || is_leap('<15.0'))) && !get_var('DM_NEEDS_USERNAME')) {
                send_key 'ret';
            }
            # On gnome, user may not be selected and using 'ret' is not enough in this case
            else {
                select_user_gnome($username);
            }
        }
        if (match_has_tag('guest-disabled-display')) {
            wait_screen_change(sub {
                    send_key 'shift';
            }, 10);
            record_info('Guest disabled display', 'Might be consequence of bsc#1168979');
        }
        if (match_has_tag('authentication-required-user-settings') || match_has_tag('authentication-required-modify-system')) {
            wait_still_screen;    # Check again as the pop-up may be just a glitch, see bsc#1168979
            if (check_screen([qw(authentication-required-user-settings authentication-required-modify-system)])) {
                if (is_sle('>=15-SP4') || is_leap('>=15.4')) {
                    # auth window needs focus before typing passoword for GNOME40+
                    assert_and_click('auth-window-password-prompt');
                }
                type_password;
                assert_and_click "authenticate";
            } else {
                record_soft_failure "bsc#1168979 - screenbuffer not updated after screen is locked";
                next;
            }
        }
        if ((match_has_tag 'displaymanager-password-prompt') || (match_has_tag 'screenlock-password')) {
            if ($password ne '') {
                type_password;
                # poo#97556
                if (check_var('DESKTOP', 'minimalx') || check_var('DESKTOP', 'lxde')) {
                    send_key 'ret';
                    wait_still_screen;
                }
                # poo#199100
                if (check_screen([qw(locked_screen-typed_password login_screen-typed_password generic-desktop)], timeout => 150)) {
                    next if match_has_tag 'generic-desktop';
                } else {
                    # First try to unlock did not succeed, so let's retry
                    next;
                }
            }
            send_key 'ret';
            if (is_s390x && is_sle('<15-sp3')) {
                # on s390x after login can the screen be black poo#125930
                wait_still_screen;
                mouse_set(600, 600);
                mouse_click;
                mouse_hide(1);
            }
        }
        if (match_has_tag 'generic-desktop') {
            send_key 'esc';
            unless (get_var('DESKTOP', '') =~ m/awesome|enlightenment|lxqt/) {
                # gnome/mate/minimalx might show the old 'generic desktop' screen although that is
                # just a left over in the framebuffer but actually the screen is
                # already locked so we have to try something else to check
                # responsiveness.
                # open run command prompt (if screen isn't locked)
                mouse_hide(1);
                send_key desktop_runner_hotkey;
                if (check_screen 'desktop-runner', 30) {
                    send_key 'esc';
                    assert_screen 'generic-desktop';
                }
                else {
                    diag("Next loop ($counter), Generic desktop didn't match");
                    record_info('Screen seems frozen', 'Might be consequence of bsc#1168979') if is_aarch64;
                    next;    # most probably screen is locked
                }
            }
            last;    # desktop is unlocked, mission accomplished
        }
        die 'ensure_unlocked_desktop repeated too much. Check for X-server crash.' if ($counter eq 1);    # die loop when generic-desktop not matched
        if (match_has_tag('screenlock') || match_has_tag('blackscreen')) {
            wait_screen_change {
                if (is_qemu && (is_sle('=15-sp3') || is_sle('=15-sp2'))) {
                    # sometimes screensaver can't be unlocked with key presses poo#125930
                    mouse_set(600, 600);
                    mouse_click;
                    mouse_hide(1);
                }
                else {
                    # ESC of KDE turns the monitor off and CTRL does not work on older SLES versions to unlock the screen
                    send_key(is_sle("<15-SP4") ? 'esc' : 'ctrl');    # end screenlock
                }
                diag("Screen lock present");
            };
            next;    # Go directly to assert_screen, skip wait_still_screen (and don't collect $200)
        }
        wait_still_screen 1;    # slow down loop
    }
}

=head2 ensure_fullscreen

 ensure_fullscreen($tag);

C<tag> can contain a needle name and is optional, it defaults to yast2-windowborder

=cut

sub ensure_fullscreen {
    my (%args) = @_;
    $args{tag} //= 'yast2-windowborder';
    # for ssh-X using our window manager we need to handle windows explicitly
    if (check_var('VIDEOMODE', 'ssh-x')) {
        assert_screen($args{tag});
        my $console = select_console("installation");
        $console->fullscreen({window_name => 'YaST2*'});
    }
}

=head2 _update_x11_tty

  _update_x11_tty($tty)

Validates that a tty is correct and sets it as x11 console

=cut

sub _update_x11_tty {
    my ($tty) = @_;
    die "Failed to get VT number from X11 session" unless $tty =~ /^\d+$/;
    console('x11')->set_tty(int($tty));
    record_info('XDG_VTNR', "Graphical session on VT $tty");
}

=head2 update_x11_vt

  update_x11_vt()

From a graphical session, get the value of C<$XDG_VTNR> from the SUT to update the VT of the "x11" console,
this is necessary because the VT can change during the test lifecycle; not all desktop environments guarantee the
same VT for the graphical session.

As C<$serialdev> is not guaranteed to have the right permisions so the current user can write to it, the actual
mechanism used to get the correct tty for X11 console varies depending on the value of C<OFFLINE_SUT> but hinges
on writing a temporary file C<xdgvtnr>:

=over

=item Without network (C<OFFLINE_SUT=1>)

After creating the file, uses C<testapi::script_output> to read it.

=item With network (C<OFFLINE_SUT=0> or not set)

Uploads the file to the command server, reads directly from the worker's ulog directory

=back

=cut

sub update_x11_vt {
    x11_start_program(default_gui_terminal());
    my $tty;
    if (get_var('OFFLINE_SUT', 0)) {
        enter_cmd('echo $XDG_VTNR > /tmp/xdgvtnr && exit');
        assert_screen('generic-desktop');    # since enter_cmd is used and there is no wait, we want to ensure command finished properly
        select_console('root-console');
        $tty = script_output('cat /tmp/xdgvtnr && rm /tmp/xdgvtnr');
        _update_x11_tty($tty);
        select_console('x11');
    } else {
        enter_cmd('curl --form upload=$XDG_VTNR\;filename=x ' . autoinst_url('/uploadlog/xdgvtnr') . ' && exit');
        assert_screen('generic-desktop');    # since enter_cmd is used and there is no wait, this avoids racy test code
        my $file = read_ulog('xdgvtnr');
        $tty = $file->slurp;
        $file->remove;
        _update_x11_tty($tty);
    }
}

sub handle_additional_polkit_windows {
    my $mypwd = shift // $testapi::password;
    if (match_has_tag('authentication-required-user-settings')) {
        # for S390x testing, since they are not using qemu built-in vnc, it is
        # expected that polkit authentication window can open for first time login.
        # see bsc#1177446 for more information.
        # Base latest feedback of bsc#1192992,authentication should never open if is_sle  >= 15SP4
        record_info('authentication open for first time login, for bsc#1192992, authentication should never open if is_sle>=154');
        wait_still_screen(5);
        my $counter = 5;
        while (check_screen('authentication-required-user-settings', 10) && $counter) {
            type_password($mypwd);
            send_key 'ret';
            wait_still_screen(2, 4);
            $counter--;
            if ($counter < 4) {
                record_soft_failure 'bsc#1192992 - multiple authentication due to repositories refresh on s390x';
            }
        }
    }
    if (match_has_tag('authentication-required-modify-system')) {
        type_password($mypwd);
        send_key 'ret';
        wait_still_screen(2, 4);
    }
}

=head2 handle_login

 handle_login(myuser => $myuser, user_selected => 1);

Log the user in using the displaymanager.
When C<$myuser> is set, this user will be used for login.
Otherwise the function will default to C<$username>.
For displaymanagers (like gnome) where the user needs to be selected
from a menu C<$user_selected> tells the function that the desired
user has already been selected before this function was called.

Example:

  handle_login(myuser => 'user1', user_selected => 1);

=cut

sub handle_login {
    my (%args) = @_;
    my $myuser = $args{myuser} // $username;
    my $mypwd = $args{mypwd} // $testapi::password;
    my $user_selected = $args{user_selected} // 0;

    wait_still_screen 3;
    save_screenshot();
    # wait for DM, avoid screensaver and try to login
    # ESC of KDE turns the monitor off and CTRL does not work on older SLES versions to unlock the screen
    my $mykey = is_sle("<15-SP4") ? 'esc' : 'ctrl';    # end screenlock
    if (is_qemu && (is_sle('=15-sp3') || is_sle('=15-sp2'))) {
        # sometimes screensaver can't be unlocked with key presses poo#125930
        mouse_set(600, 600);
        mouse_click;
        mouse_hide(1);
    }
    else {
        # ESC of KDE turns the monitor off and CTRL does not work on older SLES versions to unlock the screen
        send_key_until_needlematch('displaymanager', $mykey, 31, 3);
    }
    if (get_var('ROOTONLY')) {
        # we now use this tag to support login as root
        if (check_screen 'displaymanager-username-notlisted', 10) {
            record_info 'bgo#731320/boo#1047262 "not listed" Login screen for root user is not intuitive';
            assert_and_click 'displaymanager-username-notlisted';
            wait_still_screen 3;
        }
        enter_cmd "root";
    }
    elsif (match_has_tag('displaymanager-user-prompt') || get_var('DM_NEEDS_USERNAME')) {
        enter_cmd "$myuser";
    }
    elsif (check_var('DESKTOP', 'gnome')) {
        if ($user_selected || (is_sle('<15') || is_leap('<15.0'))) {
            send_key 'ret';
        }
        # DMs in condition above have to select user
        else {
            select_user_gnome($myuser);
        }
    }
    assert_screen 'displaymanager-password-prompt';
    type_password($mypwd);
    send_key 'ret';
    wait_still_screen;
    handle_additional_polkit_windows($mypwd) if check_screen([qw(authentication-required-user-settings authentication-required-modify-system)], 15);
    assert_screen([qw(generic-desktop gnome-activities opensuse-welcome)], 180);
    if (match_has_tag('gnome-activities')) {
        if ($args{custom_generic_desktop}) {
            send_key_until_needlematch $args{custom_generic_desktop}, 'esc', 5, 10;
        }
        else {
            send_key_until_needlematch [qw(generic-desktop opensuse-welcome)], 'esc', 5, 10;
        }
    }
    # Need to update the VT the session runs on.
    # In the opensuse-welcome case, that's handled afterwards.
    update_x11_vt if (get_var('DESKTOP', '') =~ /^(kde|xfce|lxde|gnome)$/ && match_has_tag('generic-desktop'));
}

=head2 handle_logout

 handle_logout();

Handles the logout from the desktop

=cut

sub handle_logout {
    # hide mouse for clean logout needles
    mouse_hide();
    # logout
    if (check_var('DESKTOP', 'gnome') || check_var('DESKTOP', 'lxde')) {
        my $command = check_var('DESKTOP', 'gnome') ? 'gnome-session-quit' : 'lxsession-logout';
        my $target_match = check_var('DESKTOP', 'gnome') ? undef : 'logoutdialog';
        x11_start_program($command, target_match => $target_match);    # opens logout dialog
    }
    else {
        my $key = check_var('DESKTOP', 'xfce') ? 'alt-f4' : 'ctrl-alt-delete';
        send_key_until_needlematch 'logoutdialog', "$key";    # opens logout dialog
    }
    assert_and_click 'logout-button';    # press logout
}

=head2 handle_relogin

 handle_relogin();

First logs out and the log in via C<handle_logout()> and C<handle_login()>

=cut

sub handle_relogin {
    my (%args) = @_;
    handle_logout;
    handle_login(%args);
}

=head2 select_user_gnome

 select_user_gnome([$myuser]);

Handle the case when user is not selected in login screen, on gnome.
C<$myuser> specifies the username to switch to.
If not set, it will default to C<$username>.

=cut

sub select_user_gnome {
    my ($myuser) = @_;
    $myuser //= $username;
    assert_screen [qw(displaymanager-user-selected displaymanager-user-notselected dm-nousers)];
    if (match_has_tag('displaymanager-user-notselected')) {
        assert_and_click "displaymanager-$myuser";
    }
    elsif (match_has_tag('displaymanager-user-selected')) {
        if ($myuser =~ 'bernhard') {
            send_key 'ret';
            # sometimes the system is slow, need wait several seconds for the screen to change.
            wait_still_screen 5 if is_s390x;
        }
        else {
            assert_and_click "displaymanager-$myuser";
        }
    }
    elsif (match_has_tag('dm-nousers')) {
        type_string $myuser;
        send_key 'ret';
    }
}

=head2 turn_off_plasma_screen_energysaver

 turn_off_plasma_screen_energysaver()

Turns off the Plasma desktop screen energy saving.

=cut

sub turn_off_plasma_screen_energysaver {
    my $kcmshell = is_plasma6 ? 'kcmshell6' : 'kcmshell5';
    x11_start_program("$kcmshell powerdevilprofilesconfig", target_match => [qw(kde-energysaver-enabled energysaver-disabled)]);
    # Open dropdown menu if necessary ("Turn off screen")
    click_lastmatch if match_has_tag('kde-display-timeout-menu');
    assert_and_click 'kde-disable-energysaver' if match_has_tag('kde-energysaver-enabled');
    assert_screen 'kde-energysaver-disabled';
    # Disable "Dim automatically" if necessary.
    # That option is not available on X11, there 'kde-display-dim-disabled' should match absence of the option.
    assert_screen [qw(kde-display-dim-enabled kde-display-dim-disabled)];
    if (match_has_tag('kde-display-dim-enabled')) {
        click_lastmatch;    # Open dropdown
        assert_and_click 'kde-display-dim-disable';
        assert_screen 'kde-display-dim-disabled';
    }
    # Was 'alt-o' before, but does not work in Plasma 5.17 due to kde#411758
    send_key 'ctrl-ret';
    assert_screen 'generic-desktop';
}

=head2 turn_off_plasma_screenlocker

 turn_off_plasma_screenlocker()

Turns off the Plasma desktop screenlocker.

=cut

sub turn_off_plasma_screenlocker {
    my $kcmshell = is_plasma6 ? 'kcmshell6' : 'kcmshell5';
    x11_start_program("$kcmshell screenlocker", target_match => [qw(kde-screenlock-enabled screenlock-disabled)]);
    # Open dropdown menu if necessary
    click_lastmatch if match_has_tag('kde-screenlock-timeout-menu');
    assert_and_click 'kde-disable-screenlock' if match_has_tag('kde-screenlock-enabled');
    assert_screen 'screenlock-disabled';
    # Was 'alt-o' before, but does not work in Plasma 5.17 due to kde#411758
    send_key 'ctrl-ret';
    assert_screen 'generic-desktop';
}

=head2 turn_off_plasma_tooltips

  turn_off_plasma_tooltips()

Disable Plasma tooltips, especially the one triggered by the "Peek Desktop" below the default
mouse_hide location can break needles and break or slow down matches.

=cut

sub turn_off_plasma_tooltips {
    my $kwriteconfig = is_plasma6 ? 'kwriteconfig6' : 'kwriteconfig5';
    x11_start_program("$kwriteconfig --file plasmarc --group PlasmaToolTips --key Delay -- -1",
        target_match => 'generic-desktop', no_wait => 1) if check_var('DESKTOP', 'kde');
}

=head2 turn_off_kde_screensaver

  turn_off_kde_screensaver()

Prevents screen from being locked or turning black while using the Plasma
desktop. Call before tests that are not providing input for a long time, to
prevent needles from failing.

=cut

sub turn_off_kde_screensaver {
    turn_off_plasma_screenlocker;
    turn_off_plasma_screen_energysaver;
}

=head2 turn_off_xfce_screensaver

  turn_off_xfce_screensaver()

Prevents screen from being locked or turning black while using the xfce
desktop. Call before tests that are not providing input for a long time, to
prevent needles from failing.

=cut

sub turn_off_xfce_screensaver {
    x11_start_program(default_gui_terminal());
    assert_script_run 'xfconf-query -c xfce4-screensaver -p /saver/enabled -s false -t bool --create';
    assert_script_run 'xfconf-query -c xfce4-power-manager -p /xfce4-power-manager/dpms-enabled -s false --create';
    script_run 'exit', 0;
}

=head2 turn_off_gnome_screensaver

  turn_off_gnome_screensaver()

Disable screensaver in gnome. To be called from a command prompt, for example an xterm window.

=cut

sub turn_off_gnome_screensaver {
    script_run 'timeout 80 gsettings set org.gnome.desktop.session idle-delay 0', timeout => 90;
}

=head2 turn_off_gnome_screensaver_for_gdm

turn_off_gnome_screensaver_for_gdm()

Disable screensaver in gnome for gdm. The function should be run under root. To be called from
a command prompt, for example an xterm window.

=cut

sub turn_off_gnome_screensaver_for_gdm {
    script_run 'sudo -u gdm dbus-launch gsettings set org.gnome.desktop.session idle-delay 0';
}

=head2 turn_off_gnome_screensaver_for_running_gdm

turn_off_gnome_screensaver_for_running_gdm()

Disable screensaver in gnome for running gdm. The function should be run under root. To be called
from a command prompt, for example an xterm window.

=cut

sub turn_off_gnome_screensaver_for_running_gdm {
    script_run 'su gdm -s /bin/bash -c "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u gdm)/bus gsettings set org.gnome.desktop.session idle-delay 0"';
}

=head2 turn_off_gnome_suspend

  turn_off_gnome_suspend()

Disable suspend in gnome. To be called from a command prompt, for example an xterm window.

=cut

sub turn_off_gnome_suspend {
    script_run 'gsettings set org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type \'nothing\'';
}

=head2 turn_off_screensaver

 turn_off_screensaver();

Turns off the screensaver depending on desktop environment

=cut

sub turn_off_screensaver {
    return turn_off_kde_screensaver if check_var('DESKTOP', 'kde');
    return turn_off_xfce_screensaver if check_var('DESKTOP', 'xfce');
    die "Unsupported desktop '" . get_var('DESKTOP', '') . "'" unless check_var('DESKTOP', 'gnome');
    x11_start_program(default_gui_terminal());
    turn_off_gnome_screensaver;
    script_run 'exit', 0;
}

# turn off the gnome deskop's notification
sub turn_off_gnome_show_banner {
    script_run 'gsettings set org.gnome.desktop.notifications show-banners false';
}

=head2 untick_welcome_on_next_startup

 untick_welcome_on_next_startup();

untick welcome page on next startup.

=cut

sub untick_welcome_on_next_startup {
    # Untick box - (Retries may be needed: poo#56024)
    for my $retry (1 .. 5) {
        assert_and_click_until_screen_change("opensuse-welcome-show-on-boot", 5, 5);
        # Moving the cursor already causes screen changes - do not fail the check
        # immediately but allow some time to reach the final state
        check_screen([qw(discover-close opensuse-welcome-show-on-boot-unselected)], timeout => 5);
        # With Plasma 6, it can happen that the "updates available" notification appears underneath
        # the cursor in between matching and clicking. Addressing this after the fact is more
        # reliable than trying to avoid it, which would be racy on its own.
        click_lastmatch if match_has_tag("discover-close");
        last if match_has_tag("opensuse-welcome-show-on-boot-unselected");
        die "Unable to untick 'Show on next startup'" if $retry == 5;
    }
    assert_and_click_until_screen_change('opensuse-welcome-close', 5, 5);
    assert_screen("generic-desktop");
}

=head2 handle_welcome_screen

 handle_welcome_screen([timeout => $timeout]);

openSUSE Welcome window should be auto-launched.
Disable auto-launch on next boot and close application (If the checkbox is present)
Also handle workarounds when needed.

=cut

sub handle_welcome_screen {
    my (%args) = @_;
    assert_screen([qw(opensuse-welcome opensuse-welcome-gnome40-activities)], $args{timeout});
    if (match_has_tag('opensuse-welcome-gnome40-activities')) {
        if (!wait_screen_change { send_key 'esc' }) {
            # On aarch64 Tumbleweed, 'esc' key has no effect anynore, so use 'super' key - boo#1289464
            record_soft_failure('boo#1289464 - Use "super" key instead of "esc" key');
            send_key "super";
        }
    }
    # The checkbox to start on boot is now dropped, but we need to care for it
    # in the case of older installs where the autostart is still there.
    check_screen('opensuse-welcome-show-on-boot');
    if (match_has_tag('opensuse-welcome-show-on-boot')) {
        untick_welcome_on_next_startup;
    } else {
        assert_and_click_until_screen_change('opensuse-welcome-close', 5, 5);
        assert_screen("generic-desktop");
    }
}

=head2 start_root_shell_in_xterm

    start_root_shell_in_xterm()

Start a root shell in xterm.

=cut

sub start_root_shell_in_xterm {
    select_console 'x11';
    x11_start_program("xterm -geometry 155x50+5+5", target_match => 'xterm');
    # Verification runs for poo#102557 showed that the terminal window does not get focus,
    # so we click into it.
    mouse_set(400, 400);
    mouse_click(['left']);
    become_root;
}

=head2 x11_start_program_xterm

    x11_start_program_xterm()

Start xterm, if it is not focused, record a soft-failure and focus the xterm window.

=cut

sub x11_start_program_xterm {
    x11_start_program('xterm', target_match => [qw(xterm xterm-without-focus)]);
    if (match_has_tag 'xterm-without-focus') {
        record_soft_failure('poo#111752: xterm is not focused');
        click_lastmatch;
        assert_screen 'xterm';
    }
}

=head2 default_gui_terminal {

    default_gui_terminal()

Returns the default console to be used by test modules, defaults to xterm

=cut

sub default_gui_terminal {
    return "gnome-terminal" if check_var('DESKTOP', 'gnome') && (is_leap("<16")) || check_var('SLE_PRODUCT', 'sled');
    # Let SLE decide if they want to change to new behavior
    return "xterm" if check_var('DESKTOP', 'gnome') && (is_sle("<16"));
    return "kgx" if check_var('DESKTOP', 'gnome');
    return "konsole" if check_var('DESKTOP', 'kde');
    return "xfce4-terminal" if check_var('DESKTOP', 'xfce');
    return "xterm";
}

=head2 close_gui_terminal

    close_gui_terminal()

Closes the currently focused window, if its a terminal like kgx, it would handle the close window prompt

=cut

sub close_gui_terminal {
    my $counter = 5;
    my @tags = ("terminal-unfocused", "terminal-close-window", "generic-desktop");
    while ($counter--) {
        send_key_until_needlematch(\@tags, 'alt-f4', 5, 10);
        if (match_has_tag('terminal-close-window')) {
            click_lastmatch;
            next;
        }
        if (match_has_tag("terminal-unfocused")) {
            click_lastmatch;
            next;
        }
        last if match_has_tag('generic-desktop');
    }
}

=head2 handle_gnome_activities

    handle_gnome_activities()

handle_gnome_activities
=cut

sub handle_gnome_activities {
    my @tags = 'generic-desktop';
    my $timeout = 600;

    push(@tags, 'gnome-activities') if check_var('DESKTOP', 'gnome');

    assert_screen \@tags, $timeout;
    # Starting with GNOME 40, upon login, the activities screen is open (assuming the
    # user will want to start something. For openQA, we simply press 'esc' to close
    # it again and really end up on the desktop
    if (match_has_tag('gnome-activities')) {
        send_key 'esc';
        @tags = grep { !/gnome-activities/ } @tags;
        assert_screen \@tags, $timeout;
    }
}

=head2 save_print_file

 save_print_file($filename)

Run save_print_file in x11: Smoke test of GTK interfacing with CUPS

=cut

sub save_print_file {
    my ($filename) = @_;
    send_key "ctrl-p";
    assert_screen 'gtk-print-dialog';

    # Select 'Print to File' and set PDF format
    send_key "ret";    # Confirm print

    assert_screen 'pdf_name';
    send_key 'ctrl-a';
    send_key 'delete';
    type_string_slow($filename);
    send_key "ret";
}

1;
