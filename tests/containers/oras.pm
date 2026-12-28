# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: curl docker git go1.27 openssl oras
# Summary: Upstream oras e2e tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use containers::bats;

my $version;
my $oras_bin = "/usr/bin/oras";
my $src_dir = "/var/tmp/oras";
my $e2e_dir = "$src_dir/test/e2e";
my $data_dir = "$e2e_dir/testdata";
my $junit_dir = "/var/tmp/oras-junit";
my $cert_dir = "/etc/oras-e2e/certs";
my $zot_dir = "/zot-data";

# The suite uses the names of the Kubernetes services, and some of its test data has them.
# We can't use localhost because oras uses plain HTTP for it, which breaks the TLS tests.
my $domain = "oras-e2e-tests.svc.cluster.local";

# Each registry listens on port 5000 of its own address, as in Kubernetes.
# The suite expects the "docker" registry on 127.0.0.1:5000.
my %addresses = (
    docker => "127.0.0.1",
    fallback => "127.0.0.2",
    mtls => "127.0.0.5",
    tls => "127.0.0.4",
    zot => "127.0.0.3",
);

# Same images as test/e2e/k8s
my $distribution_image = "ghcr.io/oras-project/registry:v1.0.0-rc.4";
my $registry_image = "registry:2.8.1";
my $zot_image = "ghcr.io/project-zot/zot:v2.1.11";

sub hostname ($name) {
    return "$name-registry.$domain";
}

sub host ($name) {
    return hostname($name) . ":5000";
}

sub create_certs {
    run_command "mkdir -p $cert_dir";
    run_command "cd $cert_dir";
    run_command q(openssl req -x509 -newkey rsa:3096 -nodes -days 2 -subj /CN=oras-e2e-ca -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -keyout ca.key -out ca.crt);
    my %extensions = (
        client => 'extendedKeyUsage=clientAuth\\nkeyUsage=digitalSignature',
        server => "subjectAltName=DNS:" . hostname("tls") . ",DNS:" . hostname("mtls") . "\\nextendedKeyUsage=serverAuth\\nkeyUsage=digitalSignature,keyEncipherment",
    );
    foreach my $name (sort keys %extensions) {
        run_command "openssl req -newkey rsa:3096 -nodes -subj /CN=oras-e2e-$name -keyout $name.key -out $name.csr";
        run_command "openssl x509 -req -days 2 -in $name.csr -extfile <(printf '$extensions{$name}\\n') -CA ca.crt -CAkey ca.key -CAcreateserial -out $name.crt";
    }
}

sub run_registry ($name, $image, @options) {
    run_command "docker run -d --name oras-$name -p $addresses{$name}:5000:5000 @options $image", timeout => 600;
}

sub run_distribution ($name, $image, $source) {
    my $storage = "/var/tmp/oras-$name-registry";
    run_command "mkdir -p $storage";
    run_command "for layer in $source/*.tar.gz; do tar -xzf \$layer -C $storage; done";
    my @options = (
        "-e REGISTRY_AUTH_HTPASSWD_PATH=/etc/docker/registry/passwd",
        "-e REGISTRY_AUTH_HTPASSWD_REALM=test-basic",
        "-e REGISTRY_STORAGE_DELETE_ENABLED=true",
        "-v $source/passwd_bcrypt:/etc/docker/registry/passwd:ro,z",
        "-v $storage:/var/lib/registry:z",
    );
    run_registry $name, $image, @options;
}

sub run_tls_registry ($name, @options) {
    run_registry $name, $registry_image, "-e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/server.crt", "-e REGISTRY_HTTP_TLS_KEY=/certs/server.key", "-v $cert_dir:/certs:ro,z", @options;
}

sub run_registries {
    my $hosts = join " ", map { "'$addresses{$_} " . hostname($_) . "'" } sort keys %addresses;
    run_command "printf '%s\\n' $hosts >> /etc/hosts";

    create_certs;

    run_distribution "docker", $distribution_image, "$data_dir/distribution/mount";
    run_distribution "fallback", $registry_image, "$data_dir/distribution/mount_fallback";
    run_tls_registry "tls";
    # The registry reads list settings only as YAML
    run_tls_registry "mtls", "-e 'REGISTRY_HTTP_TLS_CLIENTCAS=[/certs/ca.crt]'";

    # The tar pipe preserves hard links
    run_command "mkdir -p $zot_dir";
    run_command "(cd $data_dir/zot && tar cf - .) | (cd $zot_dir && tar xf -)";
    run_registry "zot", "$zot_image serve /etc/zot/config.json", "-v $zot_dir:/etc/zot:z";

    my $retry = "--retry 30 --retry-all-errors --retry-delay 1";
    foreach my $name (qw(docker fallback zot)) {
        run_command "curl -fsS $retry -o /dev/null -u hello:oras-test http://" . host($name) . "/v2/";
    }
    run_command "curl -fsS $retry -o /dev/null --cacert $cert_dir/ca.crt https://" . host("tls") . "/v2/";
    run_command "curl -fsS $retry -o /dev/null --cacert $cert_dir/ca.crt --cert $cert_dir/client.crt --key $cert_dir/client.key https://" . host("mtls") . "/v2/";
}

sub setup {
    my $self = shift;

    my @pkgs = qw(curl docker git go1.27 openssl oras);
    $self->setup_pkgs(@pkgs);

    configure_docker;

    record_info "oras go version", script_output("go version -m $oras_bin");
    $version = script_output "$oras_bin version | awk '/^Version:/ { print \$2 }'";
    $version = "v$version" if ($version !~ /^v/);
    record_info "oras version", $version;

    patch_sources "oras", $version, "test/e2e";

    run_registries;
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;

    my %env = (
        DOCKER_CONFIG => "/var/tmp/oras-docker-config",
        MTLS_REGISTRY_HOST => host("mtls"),
        ORAS_E2E_PLAIN_HTTP => "true",
        ORAS_PATH => $oras_bin,
        ORAS_REGISTRY_FALLBACK_HOST => host("fallback"),
        ORAS_REGISTRY_HOST => host("docker"),
        TLS_REGISTRY_HOST => host("tls"),
        ZOT_REGISTRY_HOST => host("zot"),
    );
    my $env = join " ", map { "$_=$env{$_}" } sort keys %env;

    my @xfails = ();

    run_command "mkdir -p $env{DOCKER_CONFIG}";
    run_command "cd $e2e_dir";
    run_timeout_command "$env go run github.com/onsi/ginkgo/v2/ginkgo -r -p --keep-going --keep-separate-reports --output-dir=$junit_dir --junit-report=junit.xml suite &> oras.txt", no_assert => 1, timeout => 1800;
    upload_logs "oras.txt", failok => 1;

    # patch_junit names each testsuite after its file, so each suite needs its own file
    foreach my $suite (qw(auth command scenario)) {
        my $xml = "/var/tmp/oras-$suite.xml";
        assert_script_run "cp $junit_dir/suite_${suite}_junit.xml $xml";
        patch_junit "oras", $version, $xml, @xfails;
        parse_extra_log(XUnit => $xml, timeout => 180);
    }
}

sub cleanup {
    script_run "sed -i '/$domain/d' /etc/hosts";
    script_run "rm -rf $zot_dir /etc/oras-e2e /var/tmp/oras-docker-config /var/tmp/oras-docker-registry /var/tmp/oras-fallback-registry";
    cleanup_docker;
}

sub post_fail_hook {
    bats_post_hook;
    cleanup;
}

sub post_run_hook {
    bats_post_hook;
    cleanup;
}

1;
