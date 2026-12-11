#!/bin/sh
# DNS diagnostics for the OSD container DNS incident (2026-12-10).
# Usage: network_debug.sh host|container
# Prints plain text sections and machine-readable RESULT lines.

MODE="${1:-host}"
NAMES="scc.suse.com registry.suse.de openqa.suse.de"

now_ms() {
    if date +%s%3N 2>/dev/null | grep -qE '^[0-9]+$'; then
        date +%s%3N
    else
        echo $(($(date +%s) * 1000))
    fi
}

section() {
    echo
    echo "##### $1"
}

tool_for() {
    if [ -n "$1" ]; then
        if command -v dig >/dev/null 2>&1; then echo dig
        elif command -v nslookup >/dev/null 2>&1; then echo nslookup
        else echo none
        fi
    elif command -v getent >/dev/null 2>&1; then echo getent
    elif command -v nslookup >/dev/null 2>&1; then echo nslookup
    elif command -v ping >/dev/null 2>&1; then echo ping
    else echo none
    fi
}

probe() {
    name="$1"
    ns="$2"
    tool=$(tool_for "$ns")
    if [ "$tool" = none ]; then
        echo "RESULT name=$name ns=${ns:-default} rc=skip ms=0 tool=none"
        return
    fi
    case "$tool:$ns" in
        dig:*) cmd="dig +time=2 +tries=1 +short @$ns $name" ;;
        nslookup:?*) cmd="nslookup $name $ns" ;;
        getent:*) cmd="getent hosts $name" ;;
        nslookup:) cmd="nslookup $name" ;;
        ping:) cmd="ping -c 1 -W 2 $name" ;;
    esac
    start=$(now_ms)
    out=$(eval "$cmd" 2>&1)
    rc=$?
    end=$(now_ms)
    echo "----- $name @ ${ns:-default} via $tool"
    echo "$out"
    echo "RESULT name=$name ns=${ns:-default} rc=$rc ms=$((end - start)) tool=$tool"
}

section "meta"
echo "mode=$MODE"
echo "date=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
uname -a 2>&1

section "resolv.conf"
cat /etc/resolv.conf 2>&1

section "hosts"
cat /etc/hosts 2>&1

section "addresses"
ip -4 addr 2>&1
echo "----- routes"
ip route 2>&1

section "link_stats_before"
ip -s link show 2>&1

section "default_resolution"
i=1
while [ $i -le 5 ]; do
    for name in $NAMES; do
        probe "$name" ""
    done
    i=$((i + 1))
done

section "explicit_nameservers"
for ns in $(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null); do
    for name in $NAMES; do
        probe "$name" "$ns"
    done
done

if [ "$MODE" = container ]; then
    section "slirp_dns"
    for ns in 10.0.2.3 10.0.2.4; do
        for name in $NAMES; do
            probe "$name" "$ns"
        done
    done
fi

section "udp_stats"
cat /proc/net/snmp 2>&1
echo "----- netstat"
cat /proc/net/netstat 2>&1
echo "----- ss_udp"
ss -uanp 2>&1 | head -50
echo "----- ss_summary"
ss -s 2>&1

section "firewall"
if command -v nft >/dev/null 2>&1; then
    nft list ruleset 2>&1
elif command -v iptables-save >/dev/null 2>&1; then
    iptables-save 2>&1
else
    echo "nft and iptables-save not available"
fi

section "conntrack"
sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max 2>&1
if command -v conntrack >/dev/null 2>&1; then
    conntrack -S 2>&1
else
    echo "conntrack not available"
fi

section "dmesg"
dmesg -T 2>/dev/null | grep -iE 'conntrack|table full|nf_conntrack' | tail -50
echo "----- dmesg tail"
dmesg -T 2>/dev/null | tail -30

section "link_stats_after"
ip -s link show 2>&1
