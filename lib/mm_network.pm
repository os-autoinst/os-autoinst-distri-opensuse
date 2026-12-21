package mm_network;

use strict;
use warnings;

use base 'Exporter';
use Exporter;

use testapi;
use version_utils 'is_opensuse';
use Utils::Architectures 'is_aarch64';
use Utils::Systemd qw(systemctl);
use utils qw(script_retry);

our @EXPORT = qw(configure_hostname get_host_resolv_conf is_networkmanager restart_networking
  configure_static_ip configure_dhcp configure_default_gateway configure_static_dns
  parse_network_configuration ip_in_subnet check_ip_in_subnet setup_static_mm_network);

sub configure_hostname {
    my ($hostname) = @_;
    if (get_var('VERSION') =~ /^11/) {
        enter_cmd "echo '$hostname' > /etc/HOSTNAME";
        enter_cmd "echo '$hostname' > /etc/hostname";
        enter_cmd "hostname '$hostname'";
    }
    else {
        enter_cmd "hostnamectl set-hostname '$hostname'";
    }
}

sub get_host_resolv_conf {
    my %conf;
    open(my $fh, '<', "/etc/resolv.conf");
    while (my $line = <$fh>) {
        if ($line =~ /^nameserver\s+([0-9.]+)\s*$/) {
            $conf{nameserver} //= [];
            diag('mm_network::get_host_resolv_conf nameserver ' . $1);
            push @{$conf{nameserver}}, $1;
        }
        if ($line =~ /search\s+(.+)\s*$/) {
            diag('mm_network::get_host_resolv_conf search ' . $1);
            $conf{search} = $1;
        }
    }
    if (scalar @{$conf{nameserver}} == 0) {
        # If we don't get the name server from openQA worker we try to use the worker IP address
        push(@{$conf{nameserver}}, script_output("ip route show | awk '/default/ { print \$3 }'"));
    }
    close($fh);
    return \%conf;
}

# For a test run with only one version of operating system, the network backend
# does not change during a run, so probing it once is reasonable. But for those
# with multiple versions, probing it only once leads to error, for example, old
# 15-SP7 uses wicked which will be upgraded to 16.1 which uses NetworkManager in
# upgrade scenario. Introducing argument 'probe' to indicate whether detection
# should be done anyway and NetworkManager availability can be refreshed also.
my $networkmanager;
sub is_networkmanager {
    my (%args) = @_;
    $args{probe} //= 0;
    return $networkmanager if (defined $networkmanager and !$args{probe});
    my $is_nm = (script_run('readlink /etc/systemd/system/network.service | grep NetworkManager') == 0);
    record_info('NetworkManager', (($is_nm) ? 'NetworkManager has been detected.' : 'NetworkManager has not been detected.'));
    return $networkmanager = $is_nm;
}

# Return the device and the NetworkManager connection id to configure.
# Prefer an active, non-loopback connection. If no device is connected yet,
# fall back to the first non-loopback connection profile and return an empty
# device, so callers do not bind the profile to a bogus interface name.
sub get_nm_connection {
    my (%args) = @_;
    my $wanted = $args{device};
    my $retry = $args{retry} // 6;
    my $delay = $args{delay} // 2;

    for my $attempt (1 .. $retry) {
        my $out = script_output('nmcli -t -f DEVICE,NAME connection show',
            type_command => 1, proceed_on_failure => 1) // '';
        my (@active, @all);
        for my $line (grep { /\S/ } split /\n/, $out) {
            my ($device, $name) = split /:/, $line, 2;
            $device //= '';
            next unless defined $name && length $name;
            next if $name eq 'lo';
            next if defined $wanted && $device ne $wanted;
            my $entry = [$device, $name];
            push @all, $entry;
            push @active, $entry if length $device && $device ne 'lo';
        }
        my $pick = $active[0] // $all[0];
        return @$pick if $pick;
        sleep $delay if $attempt < $retry;
    }
    die "No NetworkManager connection found" . (defined $wanted ? " for device '$wanted'" : '');
}

sub configure_static_ip {
    my (%args) = @_;
    my $ip = $args{ip};
    my $mtu = $args{mtu} // get_var('MM_MTU', 1380);
    my $is_nm = $args{is_nm} // is_networkmanager();
    my $device = $args{device};

    if ($is_nm) {
        my $nm_id = $args{nm_id};
        ($device, $nm_id) = get_nm_connection(device => $device) unless $nm_id;

        my $ifname = (defined $device && length $device) ? " ifname '$device'" : '';
        record_info('set_ip', 'Device: ' . ($device // '') . "\n NM ID: $nm_id\nIP: $ip\nMTU: $mtu");

        assert_script_run "nmcli connection modify '$nm_id'$ifname ip4 $ip ipv4.method manual 802-3-ethernet.mtu $mtu connection.autoconnect yes";
    } else {
        # Get MAC address
        my $net_conf = parse_network_configuration();
        my $mac = $net_conf->{fixed}->{mac};

        # Get default network adapter name
        $device ||= script_output("grep $mac /sys/class/net/*/address |cut -d / -f 5");
        record_info('set_ip', "Device: $device\nIP: $ip\nMTU: $mtu");

        # Configure the static networking
        assert_script_run "echo -e \"STARTMODE='auto'\\nBOOTPROTO='static'\\nIPADDR='$ip'\\nMTU='$mtu'\" > /etc/sysconfig/network/ifcfg-$device";
    }
}

sub configure_dhcp {
    my $net_conf = parse_network_configuration();
    my @mac;
    for my $net (values %$net_conf) {
        push @mac, $net->{mac} if $net->{dhcp};
    }
    type_string "for MAC in " . join(' ', @mac) . " ; do ";
    type_string "NIC=`grep \$MAC /sys/class/net/*/address |cut -d / -f 5`;";
    type_string("echo \"STARTMODE='auto'\nBOOTPROTO='dhcp'\n\" > /etc/sysconfig/network/ifcfg-\$NIC;");
    enter_cmd 'done';
    save_screenshot;
    systemctl 'restart network';
    assert_script_run "ip addr";
    save_screenshot;
}

sub configure_default_gateway {
    my (%args) = @_;
    my $is_nm = $args{is_nm} // is_networkmanager();
    my $gw = $args{gw} // '10.0.2.2';
    my $device = $args{device};
    my $nm_id = $args{nm_id};
    if ($is_nm) {
        ($device, $nm_id) = get_nm_connection(device => $device) unless $nm_id;
        assert_script_run "nmcli connection modify '$nm_id' ipv4.gateway '$gw'";
    } else {
        wait_serial($testapi::distri->{serial_term_prompt}, timeout => 5, quiet => 1) if is_aarch64;
        enter_cmd("echo 'default $gw - -' > /etc/sysconfig/network/routes");
    }
}

sub configure_static_dns {
    my ($conf, %args) = @_;
    my $is_nm = $args{is_nm} // is_networkmanager();
    my $nm_id = $args{nm_id};
    my $silent = $args{silent} // 0;

    my $servers = join(" ", @{$conf->{nameserver} // []});

    if ($is_nm) {
        $nm_id //= (get_nm_connection())[1];
        assert_script_run "nmcli connection modify '$nm_id' ipv4.dns '$servers' ipv4.ignore-auto-dns yes";
        if (defined $conf->{search} && length $conf->{search}) {
            (my $search = $conf->{search}) =~ s/\s+$//;
            assert_script_run "nmcli connection modify '$nm_id' ipv4.dns-search '$search'";
        }
    } else {
        assert_script_run("sync", timeout => 600) if is_aarch64;    # workaround for slow virtual disk device
        assert_script_run "sed -i -e 's|^NETCONFIG_DNS_STATIC_SERVERS=.*|NETCONFIG_DNS_STATIC_SERVERS=\"$servers\"|' /etc/sysconfig/network/config";
        assert_script_run "netconfig -f update";
    }
}

sub parse_network_configuration {
    my @networks = ('fixed');
    @networks = split /\s*,\s*/, get_var("NETWORKS") if get_var("NETWORKS");
    my @mac = split /\s*,\s*/, get_var("NICMAC");
    my $net_conf = {};

    for (my $i = 0; $networks[$i]; $i++) {
        my $network = $networks[$i];
        $net_conf->{$network} = {
            mac => $mac[$i],
            num => $i,
        };
    }

    for (my $i = 0; $i < 10; $i++) {
        my $conf = get_var("NETWORK$i");
        if ($conf) {
            my ($network, @param) = split /\s*,\s*/, $conf;
            if (!defined $net_conf->{$network}) {
                print "unknown network $network\n";
                next;
            }
            for my $p (@param) {
                my ($name, $val) = split /=/, $p;
                $net_conf->{$network}->{$name} = $val;
            }
        }
    }

    $net_conf->{fixed} //= {};
    $net_conf->{fixed}->{subnet} = '10.0.2.0/24';
    $net_conf->{fixed}->{dhcp} = 'yes';
    $net_conf->{fixed}->{gateway} = '10.0.2.2';

    for my $net (values %$net_conf) {
        if ($net->{subnet}) {
            my ($ip, $mask) = split /\//, $net->{subnet};
            $net->{subnet_ip} = $ip;
            if ($mask =~ /^\d+$/) {
                my $n = 0xffffffff << (32 - $mask);
                my $n4 = $n % 256;
                $n /= 256;
                my $n3 = $n % 256;
                $n /= 256;
                my $n2 = $n % 256;
                $n /= 256;
                my $n1 = $n % 256;

                $mask = "$n1.$n2.$n3.$n4";
            }
            $net->{subnet_mask} = $mask;
        }
    }
    return $net_conf;
}
sub ip_in_subnet {
    my ($network, $num) = @_;
    my ($i1, $i2, $i3, $i4) = split /\./, $network->{subnet_ip};
    my $ip = ((($i1 * 256) + $i2) * 256 + $i3) * 256 + $i4 + $num;
    my $n4 = $ip % 256;
    $ip /= 256;
    my $n3 = $ip % 256;
    $ip /= 256;
    my $n2 = $ip % 256;
    $ip /= 256;
    my $n1 = $ip % 256;
    return join '.', ($n1, $n2, $n3, $n4);
}

sub check_ip_in_subnet {
    my ($network, $ip) = @_;

    my ($i1, $i2, $i3, $i4) = split /\./, $network->{subnet_ip};
    my $subnet_ip = ((($i1 * 256) + $i2) * 256 + $i3) * 256 + $i4;

    ($i1, $i2, $i3, $i4) = split /\./, $network->{subnet_mask};
    my $mask_ip = ((($i1 * 256) + $i2) * 256 + $i3) * 256 + $i4;

    ($i1, $i2, $i3, $i4) = split /\./, $ip;
    my $check_ip = ((($i1 * 256) + $i2) * 256 + $i3) * 256 + $i4;

    return ($check_ip & $mask_ip) == ($subnet_ip & $mask_ip);
}

sub setup_static_mm_network {
    my ($ip, %args) = @_;
    my $is_nm = $args{is_nm} // is_networkmanager();
    my ($device, $nm_id);
    ($device, $nm_id) = get_nm_connection(device => $args{device}) if $is_nm;
    configure_static_ip(ip => $ip, mtu => $args{mtu}, device => $device, nm_id => $nm_id, is_nm => $is_nm);
    configure_default_gateway(gw => $args{gw}, device => $device, nm_id => $nm_id, is_nm => $is_nm);
    configure_static_dns(get_host_resolv_conf(), nm_id => $nm_id, is_nm => $is_nm);
    restart_networking(gw => $args{gw}, nm_id => $nm_id, is_nm => $is_nm);
}

sub restart_networking {
    my (%args) = @_;
    my $is_nm = $args{is_nm} // is_networkmanager();
    my $gw = $args{gw} // '10.0.2.2';
    my $nm_id = $args{nm_id};

    if ($is_nm) {
        if ($nm_id) {
            # Re-activate only the profile that was configured. A global
            # 'nmcli networking off/on' also tears down unrelated connections.
            script_run "nmcli connection down '$nm_id'";
            if (script_run("nmcli connection up '$nm_id'") != 0) {
                record_info('NM fallback', "Could not activate '$nm_id' directly, restarting NetworkManager connectivity");
                assert_script_run 'nmcli networking off';
                assert_script_run 'nmcli networking on';
            }
            script_retry("nmcli -t -f NAME connection show --active | grep -qxF '$nm_id'", retry => 20, delay => 1, fail_message => "NetworkManager connection '$nm_id' did not become active");
        } else {
            assert_script_run 'nmcli networking off';
            assert_script_run 'nmcli networking on';
            script_retry("journalctl --lines 10 -u NetworkManager | grep -E 'CONNECTED_(LOCAL|SITE|GLOBAL)'", retry => 20, delay => 1, fail_message => "NM didn't connect");
        }
        # Wait until the connections are configured
        my $expected_nm_connectivity = get_var('EXPECTED_NM_CONNECTIVITY', 'full');
        if ($expected_nm_connectivity ne 'none') {
            my $gw_reachable = 0;
            for my $attempt (1 .. 6) {
                if (script_run("ping -c 3 -W 6 $gw") == 0) {
                    $gw_reachable = 1;
                    last;
                }
                sleep 2;
            }
            if (!$gw_reachable) {
                script_run 'ip -s link show; ip a; ip r; ip neigh show';
                die "Multimachine gateway $gw is unreachable";
            }
        }
    } else {
        systemctl 'restart network';
    }

    record_info('network cfg', script_output('ip address show; echo; ip route show; echo; grep -v "^#" /etc/resolv.conf', proceed_on_failure => 1));
}

1;
