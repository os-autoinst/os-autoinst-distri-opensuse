# SUSE's openQA tests
#
# Copyright 2021 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: Utilities for setup kubevirt plugins and commands execution
# Maintainer: Nan Zhang <nan.zhang@suse.com> qe-virt@suse.de

package virt_autotest::kubevirt_utils;

use base Exporter;
use Exporter;

use base 'opensusebasetest';
use strict;
use warnings;
use Mojo::JSON qw(decode_json);
use testapi;
use utils;
use version_utils qw(is_transactional package_version_cmp);
use bootloader_setup qw(change_grub_config);

our @EXPORT = qw(
  kubevirt_image_source
  operator_image
  set_grub_timeout
  install_cni_plugins
  select_kubevirt_packages
  replace_operator_images
  get_versioned_kubevirt_release
);

sub set_grub_timeout {
    my $grub_timeout = shift // 30;

    if (is_transactional) {
        change_grub_config('=.*', '=' . $grub_timeout, 'GRUB_TIMEOUT');
        record_info('GRUB', script_output('cat /etc/default/grub'));
        assert_script_run('transactional-update grub.cfg');
    }
}

sub get_versioned_kubevirt_release {
    # The versioned kubevirt RPM names (kubevirt-<release>-*) do not Provide the
    # legacy unversioned names; KUBEVIRT_VERSIONED_PKGS selects them and defaults
    # to on for SLE 15-SP7, with the release auto-detected from BUILD
    return undef unless (get_var('KUBEVIRT_VERSIONED_PKGS', get_var('VERSION') eq '15-SP7'));
    my ($release) = (get_var('BUILD') // '') =~ /kubevirt-(\d+\.\d+)/;
    return undef unless $release;
    # Streams before 1.6 ship the unversioned RPM names, so they keep the legacy
    # layout even on SLE 15-SP7 where the versioned packages default on;
    # kubevirt-1.6 (incident 47749) is the first stream with versioned names.
    my ($major, $minor) = split(/\./, $release);
    return undef if $major < 1 || ($major == 1 && $minor < 6);
    return $release;
}

sub _versioned_packages {
    my ($query, $base, $suffix, $repo) = @_;
    # Only <base><major>.<minor>-<suffix> matches. The dot is escaped because
    # it is a literal separator, not any character.
    my $pattern = '^ *' . $base . '[0-9]+\\.[0-9]+-' . $suffix . ' *$';
    # Restrict the search to $repo when the caller gives an alias.
    my $repo_option = defined $repo && $repo ne '' ? "-r $repo " : '';
    return split(/\n/, script_output("zypper se ${repo_option}$query | awk -F'|' '\$2 ~ /$pattern/ {gsub(/ /, \"\", \$2); print \$2}' | sort -Vu || true"));
}

sub select_kubevirt_packages {
    # Select the versioned kubevirt tests package and the CDI manifests package
    # that has the same rank. The repository decides the streams, so a product
    # with higher versions needs no code change (bsc#1252126).
    my ($repo_label, $tests_repo, $manifests_repo) = @_;

    my @kubevirt_tests = _versioned_packages('kubevirt', 'kubevirt', 'tests', $tests_repo);
    my $requested = get_var('KUBEVIRT_VERSION');
    my $virt_tests_pkg;
    if (defined $requested && $requested ne '') {
        $virt_tests_pkg = "kubevirt$requested-tests";
        die "Requested KubeVirt tests package $virt_tests_pkg is not in $repo_label ('zypper se kubevirt')"
          unless grep { $_ eq $virt_tests_pkg } @kubevirt_tests;
    } else {
        die "No versioned KubeVirt tests package (kubevirt<major>.<minor>-tests) is in $repo_label ('zypper se kubevirt')"
          unless @kubevirt_tests;
        # sort -V puts the highest version last, independent of string order.
        $virt_tests_pkg = $kubevirt_tests[-1];
    }

    my @cdi_manifests = _versioned_packages('containerized-data-importer', 'containerized-data-importer', 'manifests', $manifests_repo);
    my $cdi_list = @cdi_manifests ? join(', ', @cdi_manifests) : 'none';
    my $requested_cdi = get_var('KUBEVIRT_CDI_VERSION');
    my $cdi_manifests_pkg;
    if (defined $requested_cdi && $requested_cdi ne '') {
        $cdi_manifests_pkg = "containerized-data-importer$requested_cdi-manifests";
        die "Requested CDI manifests package $cdi_manifests_pkg is not in $repo_label; available: $cdi_list"
          unless grep { $_ eq $cdi_manifests_pkg } @cdi_manifests;
    } else {
        die "No versioned CDI manifests package (containerized-data-importer<major>.<minor>-manifests) is in $repo_label ('zypper se containerized-data-importer')"
          unless @cdi_manifests;

        my ($index) = grep { $kubevirt_tests[$_] eq $virt_tests_pkg } 0 .. $#kubevirt_tests;
        # A lone KubeVirt stream pairs with the newest CDI stream even when
        # older CDI streams remain in the repository.
        my $rank = @kubevirt_tests == 1 ? 1 : $index / $#kubevirt_tests;
        my $cdi_index = int($rank * $#cdi_manifests + 0.5);
        $cdi_manifests_pkg = $cdi_manifests[$cdi_index];
    }

    record_info('KubeVirt package selection', "KubeVirt tests: $virt_tests_pkg\nCDI manifests: $cdi_manifests_pkg\nRepository: $repo_label");
    return ($virt_tests_pkg, $cdi_manifests_pkg);
}

# Operator images (virt-operator, cdi-operator) on SLE 16.x
#
# Choosing an image is two independent steps:
#   1. kubevirt_image_source() picks the source for one component (kubevirt or
#      cdi). An incident replaces only its own component (maintenance) and keeps
#      the other one released. Outside incidents KUBEVIRT_IMAGE_SOURCE=slfo-test
#      selects the pre-release BCI test registry, otherwise released.
#   2. The resolver for that source finds the registry path and tag.
# operator_image() joins both steps, so a test module asks for an image once
# and never branches on the source itself.

sub kubevirt_image_source {
    my ($component, $incident_component, $use_slfo_test) = @_;
    return $component eq $incident_component ? 'maintenance' : 'released' if $incident_component;
    return $use_slfo_test ? 'slfo-test' : 'released';
}

my $registry_curl = 'curl -fsS --retry 2 --connect-timeout 10 --max-time 30';

sub _registry_tags {
    # Fetch a registry tags/list response and return its tag names
    my ($image, $command) = @_;
    my $response = script_output($command, timeout => 120);
    my $listing = eval { decode_json($response) };
    die "Invalid tag listing for $image" unless ref $listing eq 'HASH' && exists $listing->{tags};
    my $tags = $listing->{tags} // [];
    die "Invalid tag listing for $image" unless ref $tags eq 'ARRAY';
    return grep { defined $_ && !ref $_ } @$tags;
}

sub _newest_build_tag {
    # Newest <version>-<build> tag for the exact version; registries keep only
    # current builds, so the tag is discovered rather than rebuilt from an old one
    my ($component, $image, $version, @tags) = @_;
    my @matches = grep { /^\Q$version\E-\d+(?:\.\d+)*$/ } @tags;
    die "No $component tag for $version in $image" unless @matches;
    my ($tag) = sort { package_version_cmp($b, $a) || $b cmp $a } @matches;
    return $tag;
}

sub maintenance_registry_image {
    # A kubevirt or CDI incident publishes to the maintenance registry, tagged
    # with the VERSION-RELEASE of the incident RPM (bsc#1252126)
    my (%args) = @_;
    my $incident_id = get_required_var('INCIDENT_ID');
    my $host = 'registry.suse.de';
    my $base = "suse/maintenance/$incident_id/containerfile/suse/sles/$args{os_version}";
    my $image = "$host/$base/$args{image}";
    die "No RPM VERSION-RELEASE tag for $args{image}" unless $args{rpm_tag};
    my @tags = _registry_tags($image, "$registry_curl https://$host/v2/$base/$args{image}/tags/list");
    die "$image:$args{rpm_tag} is not published; available tags: @tags" unless grep { $_ eq $args{rpm_tag} } @tags;
    return ($host, $base, $args{rpm_tag});
}

sub test_registry_image {
    # SLE 16.x pre-release images live in the SLFO BCI test tree (poo#195341,
    # bsc#1252126#c15), with the BCI build tag pinned (bsc#1252126#c17)
    my (%args) = @_;
    die "KUBEVIRT_IMAGE_SOURCE needs a version for $args{image}" unless $args{version};
    my $host = 'registry.suse.de';
    my $base = "suse/slfo/products/bci/$args{os_version}/test/containerfile/suse/sles/$args{os_version}";
    my $image = "$host/$base/$args{image}";
    my @tags = _registry_tags($image, "$registry_curl https://$host/v2/$base/$args{image}/tags/list");
    return ($host, $base, _newest_build_tag($args{image}, $image, $args{version}, @tags));
}

sub released_registry_image {
    # Released images on registry.suse.com need an SCC bearer token. The token
    # stays in a shell variable so it is not written to the test log.
    my (%args) = @_;
    my $host = 'registry.suse.com';
    my $base = "suse/sles/$args{os_version}";
    my $repo = "$base/$args{image}";
    my $image = "$host/$repo";
    my $scc_url = get_var('SCC_URL', 'https://scc.suse.com');
    my $authorize = "$scc_url/api/registry/authorize?service=SUSE%20Linux%20Docker%20Registry&scope=repository:$repo:pull";
    my @tags = _registry_tags($image,
        qq(token=\$($registry_curl "$authorize" | jq -r .token) && $registry_curl --oauth2-bearer "\$token" https://$host/v2/$repo/tags/list));
    return ($host, $base, _newest_build_tag($args{image}, $image, $args{version}, @tags));
}

my %image_resolvers = (
    maintenance => \&maintenance_registry_image,
    'slfo-test' => \&test_registry_image,
    released => \&released_registry_image,
);

sub operator_image {
    # Named arguments: component (kubevirt|cdi), image (virt-operator|cdi-operator),
    # os_version, version (RPM VERSION), rpm_tag (RPM VERSION-RELEASE),
    # incident_component and use_slfo_test
    my (%args) = @_;
    my $source = kubevirt_image_source(@args{qw(component incident_component use_slfo_test)});
    my ($host, $base, $tag) = $image_resolvers{$source}->(%args);
    record_info("$args{image} image", "Source: $source\n$host/$base/$args{image}:$tag");
    return ($host, $base, $tag);
}

sub replace_operator_images {
    # Point only the intended operator components at the SUSE build of the
    # same version, leaving other operands in the manifest unchanged.
    my ($registry_host, $repo, $tag, $component_pattern, @manifest_paths) = @_;
    my ($version) = $tag =~ /^([^-]+)/;
    my $version_re = $version;
    $version_re =~ s/\./\\./g;
    # Match the complete tag and keep its trailing separator or quote.
    my $end = q{([[:space:]\"']|$)};
    foreach my $manifest (@manifest_paths) {
        assert_script_run(qq(sed -E -i "s#quay\\.io/kubevirt/($component_pattern):v?$version_re$end#$registry_host/$repo/\\1:$tag\\2#g" $manifest));
    }
}

sub install_cni_plugins {
    # Setup cnv-bridge containernetworking plugin: one of the tests requires
    # a newer version of the Linux bridge CNI:
    #   https://github.com/kubevirt/kubevirt/commit/3fa7e2b67f9095d664e83eb1e13b587ab76b4950
    assert_script_run("curl -LO https://github.com/containernetworking/plugins/releases/download/v1.1.1/cni-plugins-linux-amd64-v1.1.1.tgz");
    assert_script_run("curl -LO https://github.com/containernetworking/plugins/releases/download/v1.1.1/cni-plugins-linux-amd64-v1.1.1.tgz.sha256");
    assert_script_run("sha256sum --check cni-plugins-linux-amd64-v1.1.1.tgz.sha256");
    assert_script_run("mkdir -p /opt/cni/bin");
    assert_script_run("tar -xOf cni-plugins-linux-amd64-v1.1.1.tgz ./bridge > /opt/cni/bin/cnv-bridge");
    assert_script_run("chmod +x /opt/cni/bin/cnv-bridge");
}

1;
