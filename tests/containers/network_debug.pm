# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Collect DNS diagnostics for the OSD container DNS incident
#   (2026-12-10). Runs the same probes on the SUT, in a container on the
#   default network, with --network=host and with --dns 10.0.2.3, then
#   uploads the results. Gated by NETWORK_DEBUG=1, never fatal.
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'consoletest';
use testapi;
use serial_terminal 'select_serial_terminal';

my $script = '/tmp/network_debug.sh';

sub _run {
    my ($cmd, $timeout) = @_;
    return script_run($cmd, timeout => $timeout // 120);
}

sub _meta {
    my ($dir, $runtime) = @_;
    my @lines = (
        "worker_id=" . get_var('WORKER_ID', 'unknown'),
        "worker_hostname=" . get_var('WORKER_HOSTNAME', 'unknown'),
        "runtime=$runtime",
        "image=" . get_var('CONTAINER_IMAGE_TO_TEST', 'none'),
    );
    my $printf = join(' ', map { "'$_'" } @lines);
    _run("printf '%s\\n' $printf > $dir/meta.txt");
    _run("hostname >> $dir/meta.txt; cat /etc/os-release >> $dir/meta.txt 2>&1");
}

sub _engine_info {
    my ($dir, $runtime) = @_;
    _run("$runtime --version > $dir/engine.txt 2>&1");
    _run("$runtime info >> $dir/engine.txt 2>&1");
    _run("$runtime network ls >> $dir/engine.txt 2>&1");
    _run("ps aux | grep -E 'aardvark|dnsmasq' >> $dir/engine.txt 2>&1");
    _run("rpm -q netavark aardvark-dns podman docker >> $dir/engine.txt 2>&1");
}

sub _container_run {
    my ($dir, $runtime, $image, $tag, $extra) = @_;
    my $cmd = "$runtime run --rm $extra -i $image sh -s container < $script > $dir/$tag.txt 2>&1";
    my $rc = _run($cmd, 600);
    record_info($tag, "rc=$rc", result => $rc ? 'fail' : 'ok');
    return $rc;
}

sub run {
    my ($self, $args) = @_;
    select_serial_terminal;

    my $runtime = ($args && $args->{runtime}) // (split(/,/, get_var('CONTAINER_RUNTIMES', 'podman')))[0];
    my $dir = "/tmp/network_debug_$runtime";
    _run("mkdir -p $dir");
    _meta($dir, $runtime);

    my $url = data_url('containers/network_debug.sh');
    if (_run("curl -fsSL $url -o $script || wget -qO $script $url")) {
        record_info('script', 'Could not download network_debug.sh', result => 'fail');
        return;
    }

    _run("bash $script host > $dir/host.txt 2>&1", 300);
    _engine_info($dir, $runtime);

    my $image = get_var('CONTAINER_IMAGE_TO_TEST', 'registry.suse.com/bci/bci-base:15.7');
    my $fallback = 'registry.suse.com/bci/bci-base:15.7';
    for my $candidate ($image, $fallback) {
        next if _run("$runtime pull -q $candidate", 300);
        next if _run("$runtime run --rm $candidate sh -c true", 120);
        $image = $candidate;
        last;
    }
    if (_run("$runtime run --rm $image sh -c true", 120)) {
        record_info('container', "No usable image for $runtime ($image)", result => 'fail');
    } else {
        _container_run($dir, $runtime, $image, "${runtime}_default", '');
        _container_run($dir, $runtime, $image, "${runtime}_hostnet", '--network=host');
        _container_run($dir, $runtime, $image, "${runtime}_dns", '--dns 10.0.2.3');
    }

    _run("grep -h '^RESULT' $dir/*.txt > $dir/results.txt 2>&1");
    _run("diff -u $dir/host.txt $dir/${runtime}_default.txt > $dir/delta.txt 2>&1");

    my @files = ('host.txt', 'meta.txt', 'engine.txt', 'results.txt', 'delta.txt', map { "${runtime}_$_.txt" } qw(default hostnet dns));
    for my $file (@files) {
        next if _run("test -s $dir/$file");
        upload_logs("$dir/$file", failok => 1);
    }
}

sub test_flags {
    return {fatal => 0, no_rollback => 1};
}

1;
