# SUSE's openQA tests
#
# Copyright 2026 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Package: syncthing
# Summary: Verify two local Syncthing peers establish a QUIC connection
# Maintainer: Oliver Kurz <okurz@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use utils 'script_retry';

my $dir = '/tmp/syncthing-quic-test';

sub peer_device_id {
    my ($home) = @_;
    my $id = script_output qq{perl -ne 'if (/<device id="([^"]*)"/) { print "\$1\\n"; exit }' $home/config.xml};
    die "Missing device id in $home/config.xml" unless length $id;
    return $id;
}

sub configure_peer {
    my ($home, $own_port, $remote_id, $remote_port) = @_;
    my $own_url = "quic://127.0.0.1:$own_port";
    assert_script_run "sed -i 's#<listenAddress>.*</listenAddress>#<listenAddress>$own_url</listenAddress>#' $home/config.xml";
    assert_script_run "grep -q '$own_url' $home/config.xml", fail_message => 'Setting the QUIC listen address failed';
    my $peer = qq{<device id="$remote_id" name="peer" compression="metadata" introducer="false" skipIntroductionRemovals="false" introducedBy=""><address>quic://127.0.0.1:$remote_port</address><paused>false</paused></device>};
    assert_script_run qq{sed -i 's#</configuration>#    $peer\\n</configuration>#' $home/config.xml};
}

sub run {
    select_serial_terminal;
    install_package('syncthing', trup_apply => 1) if script_run('rpm -q syncthing');
    record_info('syncthing version', script_output('syncthing --version'));

    my ($home_a, $home_b) = ("$dir/a", "$dir/b");
    my ($log_a, $log_b) = ("$dir/a.log", "$dir/b.log");
    my ($port_a, $port_b) = (22001, 22002);
    my $gui_a = '127.0.0.1:18384';
    my $gui_b = '127.0.0.1:18385';

    assert_script_run "rm -rf $dir && mkdir -p $home_a $home_b";
    assert_script_run "syncthing generate --home=$home_a";
    assert_script_run "syncthing generate --home=$home_b";

    my $id_a = peer_device_id($home_a);
    my $id_b = peer_device_id($home_b);
    configure_peer($home_a, $port_a, $id_b, $port_b);
    configure_peer($home_b, $port_b, $id_a, $port_a);

    my $serve_flags = '--no-browser --no-restart --no-upgrade';
    my $pid_a = background_script_run "HOME=$home_a syncthing serve --home=$home_a --gui-address=$gui_a $serve_flags > $log_a 2>&1";
    my $pid_b = background_script_run "HOME=$home_b syncthing serve --home=$home_b --gui-address=$gui_b $serve_flags > $log_b 2>&1";

    my $quic = 'Established secure connection.*quic-(client|server)';
    script_retry("grep -Eq '$quic' $log_a && grep -Eq '$quic' $log_b", retry => 30, delay => 2, timeout => 10, fail_message => 'Syncthing peers did not establish a QUIC connection');
    record_info('QUIC connection', script_output("grep -Em1 '$quic' $log_a $log_b"));
    assert_script_run "kill -0 $pid_a && kill -0 $pid_b", fail_message => 'Syncthing exited after QUIC handshake';
    assert_script_run "! grep -qi 'panic:' $log_a $log_b", fail_message => 'Syncthing logged a panic after the QUIC handshake';
}

sub cleanup {
    script_run 'pkill -x syncthing';
    script_run "rm -rf $dir";
}

sub post_run_hook {
    my ($self) = @_;
    cleanup();
    $self->SUPER::post_run_hook;
}

sub post_fail_hook {
    my ($self) = @_;
    $self->SUPER::post_fail_hook;
    upload_logs("$dir/a.log", failok => 1);
    upload_logs("$dir/b.log", failok => 1);
    cleanup();
}

1;
