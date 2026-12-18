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
  assert_no_quay_images
  component_images
  use_plain_http_pull
  mirror_image
  replace_mirror_image
  patch_losetup_verbose
  get_versioned_kubevirt_release
  assert_cluster_images
  mount_host_disk_tmpfs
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

    my @kubevirt_streams = map { /^kubevirt([0-9.]+)-tests$/ ? $1 : () } @kubevirt_tests;
    my @cdi_manifests = _versioned_packages('containerized-data-importer', 'containerized-data-importer', 'manifests', $manifests_repo);
    my $kubevirt_list = join(', ', @kubevirt_tests);
    my $cdi_list = @cdi_manifests ? join(', ', @cdi_manifests) : 'none';
    die "No versioned CDI manifests package (containerized-data-importer<major>.<minor>-manifests) is in $repo_label ('zypper se containerized-data-importer')"
      unless @cdi_manifests;

    my $cdi_manifests_pkg;
    my $requested_cdi = get_var('KUBEVIRT_CDI_VERSION');
    if (defined $requested_cdi && $requested_cdi ne '') {
        $cdi_manifests_pkg = "containerized-data-importer$requested_cdi-manifests";
        die "Requested CDI manifests package $cdi_manifests_pkg is not in $repo_label; available: $cdi_list"
          unless grep { $_ eq $cdi_manifests_pkg } @cdi_manifests;
    } else {
        my ($kubevirt_stream) = $virt_tests_pkg =~ /^kubevirt([0-9.]+)-tests$/;
        my ($index) = grep { $kubevirt_streams[$_] eq $kubevirt_stream } 0 .. $#kubevirt_streams;
        die "KubeVirt stream $kubevirt_stream has no CDI counterpart in $repo_label; KubeVirt tests packages: $kubevirt_list; CDI manifests packages: $cdi_list"
          unless defined $index;

        # Pair by relative rank. A lone KubeVirt stream pairs with the newest CDI
        # stream even when older CDI streams remain in the repository.
        my $rank = @kubevirt_streams == 1 ? 1 : $index / $#kubevirt_streams;
        $cdi_manifests_pkg = $cdi_manifests[int($rank * $#cdi_manifests + 0.5)];
    }
    record_info('KubeVirt package selection', "KubeVirt tests: $virt_tests_pkg\nCDI manifests: $cdi_manifests_pkg\nRepository: $repo_label");
    return ($virt_tests_pkg, $cdi_manifests_pkg);
}

# Images of the KubeVirt and CDI deployments on SLE 16.x, which the node-helper
# pre-pulls. The operator derives the operand images from its own registry path
# and tag, so all of them need the tag of the operator. KubeVirt 1.8 names one
# image differently.
my %component_images = (
    'kubevirt1.8' => [qw(virt-operator virt-api virt-controller virt-handler virt-launcher virt-exportproxy virt-exportserver virt-pr-helper libguestfs-tools)],
    kubevirt => [qw(virt-operator virt-api virt-controller virt-handler virt-launcher virt-exportproxy virt-exportserver pr-helper libguestfs-tools)],
    cdi => [qw(cdi-operator cdi-apiserver cdi-cloner cdi-controller cdi-importer cdi-uploadproxy cdi-uploadserver)],
);

sub component_images {
    my ($component, $version) = @_;
    my ($minor) = $version =~ /^(\d+\.\d+)/;
    return @{$component_images{$component . ($minor // '')} // $component_images{$component}};
}

sub kubevirt_image_source {
    # An incident replaces its own component only (maintenance) and leaves the
    # other one released. Otherwise KUBEVIRT_IMAGE_SOURCE=slfo-test selects the
    # pre-release BCI test registry.
    my ($component, $incident_component, $use_slfo_test) = @_;
    return $component eq $incident_component ? 'maintenance' : 'released' if $incident_component;
    return $use_slfo_test ? 'slfo-test' : 'released';
}

my $registry_curl = 'curl -fsS --retry 2 --connect-timeout 10 --max-time 30';

sub _image_tags {
    # Tags of one image. registry.suse.com needs an SCC bearer token, which
    # stays in a shell variable so it is not written to the test log.
    my ($source, $host, $base, $image) = @_;
    my $repo = "$base/$image";
    my $list = "https://$host/v2/$repo/tags/list";
    my $command = "$registry_curl $list";
    if ($source eq 'released') {
        my $scc_url = get_var('SCC_URL', 'https://scc.suse.com');
        my $authorize = "$scc_url/api/registry/authorize?service=SUSE%20Linux%20Docker%20Registry&scope=repository:$repo:pull";
        $command = qq(token=\$($registry_curl "$authorize" | jq -r .token) && $registry_curl --oauth2-bearer "\$token" $list);
    }
    return @{decode_json(script_output($command, timeout => 120))->{tags} // []};
}

sub _newest_first {
    return sort { package_version_cmp($b, $a) } @_;
}

sub _newest_common_tag {
    # Newest <version>-<build> tag that every image has. BCI tags all images of
    # a build together, but releases each after its own tests (poo#206682), so
    # the newest tag can differ per image (bsc#1252126#c3).
    my ($source, $host, $base, $version, @images) = @_;
    my (%count, %newest);
    foreach my $image (@images) {
        my %tags = map { $_ => 1 } grep { /^\Q$version\E-\d+(?:\.\d+)*$/ } _image_tags($source, $host, $base, $image);
        $count{$_}++ foreach keys %tags;
        $newest{$image} = (_newest_first(keys %tags))[0] // 'none';
    }
    my @common = grep { $count{$_} == @images } keys %count;
    die "No $version tag is common to all images in $host/$base; newest tags: " . join(', ', map { "$_ $newest{$_}" } @images) unless @common;
    return (_newest_first(@common))[0];
}

sub operator_image {
    # Named arguments: component (kubevirt|cdi), image (virt-operator|cdi-operator),
    # os_version, version (RPM VERSION), rpm_tag (RPM VERSION-RELEASE),
    # incident_component and use_slfo_test. Returns the registry host, the path
    # below it and the tag of the operator and of all images of the component.
    my (%args) = @_;
    my $source = kubevirt_image_source(@args{qw(component incident_component use_slfo_test)});
    my ($host, $base, $tag);
    if ($source eq 'maintenance') {
        # An incident publishes the VERSION-RELEASE of its RPM (bsc#1252126)
        $host = 'registry.suse.de';
        $base = 'suse/maintenance/' . get_required_var('INCIDENT_ID') . "/containerfile/suse/sles/$args{os_version}";
        $tag = $args{rpm_tag} or die "No RPM VERSION-RELEASE tag for $args{image}";
        my @tags = _image_tags($source, $host, $base, $args{image});
        die "$host/$base/$args{image}:$tag is not published; available tags: @tags" unless grep { $_ eq $tag } @tags;
    } else {
        # Released images, or the SLE 16.x pre-release images of the BCI test
        # registry (poo#195341, bsc#1252126#c15), with the pinned BCI tag
        # (bsc#1252126#c17)
        my $v = $args{os_version};
        ($host, $base) = $source eq 'slfo-test'
          ? ('registry.suse.de', "suse/slfo/products/bci/$v/test/containerfile/suse/sles/$v")
          : ('registry.suse.com', "suse/sles/$v");
        $tag = _newest_common_tag($source, $host, $base, $args{version}, component_images(@args{qw(component version)}));
    }
    record_info("$args{image} image", "Source: $source\n$host/$base/$args{image}:$tag");
    return ($host, $base, $tag);
}

sub replace_operator_images {
    # Point the intended components at the SUSE build of the same version,
    # leaving other operands in the manifest unchanged. The image prefix depends
    # on the manifest source: upstream quay.io/kubevirt, the SUSE manifests RPMs
    # registry.suse.com/alp/kubevirt (tag VERSION-RELEASE) or
    # registry.suse.com/suse/sles/<os version> (tag VERSION).
    my ($registry_host, $repo, $tag, $component_pattern, @manifest_paths) = @_;
    my ($version) = $tag =~ /^([^-]+)/;
    my $version_re = $version =~ s/\./\\./gr;
    my $source = q{quay\.io/kubevirt|registry\.suse\.com/alp/kubevirt|registry\.suse\.com/suse/sles/[0-9.]+};
    # Match the complete tag, with an optional numeric RPM release, and keep its
    # trailing separator or quote
    my $release = q{(-[0-9][0-9.]*)?};
    my $end = q{([[:space:]\"']|$)};
    foreach my $manifest (@manifest_paths) {
        assert_script_run(qq(sed -E -i "s#($source)/($component_pattern):v?$version_re$release$end#$registry_host/$repo/\\2:$tag\\4#g" $manifest));
    }
}

sub assert_no_quay_images {
    # The 16.x smoke must not pull from quay.io (poo#195341)
    assert_script_run(qq(! grep -Hn 'quay\\.io' $_)) foreach @_;
}

sub assert_cluster_images {
    # Every container and init container image of the namespace must come from
    # the registry path with the tag
    my ($namespace, $prefix, $tag) = @_;
    my $jsonpath = q({range .items[*]}{range .spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.containers[*]}{.image}{"\n"}{end}{end});
    my %seen;
    my @foreign = sort grep { $_ ne '' && !$seen{$_}++ && $_ !~ m{^\Q$prefix\E/[^/:@]+:\Q$tag\E$} }
      split(/\n/, script_output("kubectl get pods -n $namespace -o jsonpath='$jsonpath'"));
    die "Pod images in $namespace outside $prefix with tag $tag:\n" . join("\n", @foreign) if @foreign;
}

sub use_plain_http_pull {
    # The node-helper pulls the demo image with ctr, which ignores the rke2
    # registries.yaml, and the private mirror serves plain HTTP (poo#195341)
    my ($manifest) = @_;
    assert_script_run(q(sed -i -E 's#i pull -k( --local)? \$\{IMAGE1\}#i pull --plain-http\1 ${IMAGE1}#' ) . $manifest);
    assert_script_run(q(grep -Eq 'i pull --plain-http( --local)? \$\{IMAGE1\}' ) . $manifest);
}

# The 16.x smoke takes the demo and disks-images-provider images from the
# private mirror (poo#195341), tagged with the x.y.z version without a v.

sub mirror_image {
    my ($registry, $image, $version) = @_;
    return "$registry:5000/$image:$version";
}

sub replace_mirror_image {
    my ($registry, $image, $version, $manifest) = @_;
    my $mirror = mirror_image($registry, $image, $version);
    my $version_re = $version =~ s/\./\\./gr;
    assert_script_run(qq(sed -E -i "s#quay\\.io/kubevirt/$image:v?$version_re([[:space:]\\"']|\$)#$mirror\\1#g" $manifest));
    assert_script_run("grep -Fq '$mirror' $manifest");
}

sub patch_losetup_verbose {
    # util-linux 2.42 (SLES 16.1) dropped "losetup --verbose", which the
    # disks-images-provider entrypoint calls through chroot /host. When the host
    # losetup lacks it, the container runs a copy of the entrypoint without it.
    # The sed script is a data file, as a heredoc never ends in assert_script_run.
    my ($manifest) = @_;
    return if script_run("losetup --help | grep -q -- '--verbose'") == 0;
    assert_script_run("curl -sSf " . data_url('virt_autotest/kubevirt_tests/losetup-verbose.sed') . " -o losetup-verbose.sed");
    assert_script_run("sed -E -i -f losetup-verbose.sed $manifest");
    assert_script_run("grep -Fq 'exec /bin/bash /tmp/entrypoint.sh' $manifest");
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

sub mount_host_disk_tmpfs {
    # bsc#1210856: the host-disk tests need a tmpfs, mounted now and at boot.
    # container_file_t lets qemu open the HostDisk images on it (test_id:851),
    # but a host without SELinux rejects the option.
    my $dir = '/var/provision/kubevirt.io/tests';
    my $context = script_run('selinuxenabled') == 0 ? 'context=system_u:object_r:container_file_t:s0' : '';
    assert_script_run("mkdir -p $dir && mount -t tmpfs " . ($context ? "-o $context " : '') . "tmpfs $dir");
    assert_script_run("echo 'tmpfs $dir tmpfs " . join(',', 'rw', $context || ()) . " 0 0' >> /etc/fstab");
}

1;
