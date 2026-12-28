# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP

# Packages: helm
# Summary: Upstream helm e2e tests
# Maintainer: QE-C team <qa-c@suse.de>

use Mojo::Base 'containers::basetest', -signatures;
use testapi;
use serial_terminal qw(select_serial_terminal);
use version_utils;
use utils;
use containers::bats;
use containers::k8s qw(install_k3s);

my $version;
my $registry_dir = "/var/tmp/helm-registry";

sub setup {
    my $self = shift;
    my @pkgs = qw(apache2-utils distribution-registry go1.27 helm);
    $self->setup_pkgs(@pkgs);
    install_gotestsum;
    # The Kubernetes test installs charts into the current kubecontext
    install_k3s;

    record_info "helm package info", script_output("rpm -qi helm");
    record_info "helm go version", script_output("go version -m \$(command -v helm)");

    $version = script_output q(helm version --template '{{.Version}}');
    $version =~ s/\+.*//;
    record_info "helm version", $version;

    # The e2e tests are not in the release tags yet, so use the main branch
    patch_sources "helm", "main", "test/e2e";
}

sub run_e2e_tests {
    # Local registry with basic authentication so that the invalid credentials test runs. See test/e2e/README.md
    assert_script_run "htpasswd -Bbn user pass > $registry_dir.htpasswd";
    run_command "mkdir -p $registry_dir";
    run_command "printf '%s\\n' 'version: 0.1' 'storage:' '  filesystem:' '    rootdirectory: $registry_dir' 'http:' '  addr: 127.0.0.1:5000' 'auth:' '  htpasswd:' '    realm: basic-realm' '    path: $registry_dir.htpasswd' > $registry_dir.yml";
    background_script_run "registry serve $registry_dir.yml &> registry.txt";
    script_retry "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:5000/v2/ | grep -q 401", retry => 10, delay => 3;

    my %env = (
        HELM_E2E_BIN => "/usr/bin/helm",
        HELM_E2E_KUBERNETES => 1,
        HELM_E2E_PASSWORD => "pass",
        HELM_E2E_PLAIN_HTTP => "true",
        HELM_E2E_REGISTRY => "localhost:5000/charts",
        HELM_E2E_USERNAME => "user",
    );
    my $env = join " ", map { "$_=\"$env{$_}\"" } sort keys %env;

    run_timeout_command "$env gotestsum --junitfile helm-e2e.xml --format standard-verbose --packages='./test/e2e/...' -- -v -count=1 -tags e2e &> helm-e2e.txt", no_assert => 1, timeout => 600;
    upload_logs "registry.txt", failok => 1;
    upload_logs "helm-e2e.txt", failok => 1;
    die "E2E testsuite failed" if script_run("test -s helm-e2e.xml");
    my @xfails = ();
    patch_junit "helm-e2e", $version, "helm-e2e.xml", @xfails;
    parse_extra_log(XUnit => "helm-e2e.xml", timeout => 180);
}

sub run {
    my $self = shift;
    select_serial_terminal;
    $self->setup;
    select_serial_terminal;

    run_e2e_tests;
}

sub cleanup {
    script_run "pkill -x registry";
    script_run "/usr/local/bin/k3s-uninstall.sh";
    script_run "rm -rf $registry_dir $registry_dir.yml $registry_dir.htpasswd";
    bats_post_hook;
}

sub post_fail_hook {
    cleanup;
}

sub post_run_hook {
    cleanup;
}

1;
