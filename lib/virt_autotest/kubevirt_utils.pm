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
use Utils::Logging 'save_and_upload_log';

our @EXPORT = qw(
  kubevirt_image_source
  operator_image
  set_grub_timeout
  install_cni_plugins
  select_kubevirt_packages
  replace_operator_images
  assert_manifest_images
  assert_no_quay_images
  use_plain_http_pull
  use_virt_pr_helper_image
  mirror_image
  assert_mirror_image_tags
  replace_mirror_image
  patch_losetup_verbose
  assert_losetup_workaround
  packaged_testing_manifests
  get_versioned_kubevirt_release
  manifest_image_names
  assert_registry_image_tags
  assert_cluster_images
  assert_no_quay_pod_images
  upload_node_logs
  upload_host_selinux_report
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
    # The image prefix depends on where the manifest comes from: upstream uses
    # quay.io/kubevirt, the SUSE manifests RPMs use registry.suse.com/alp/kubevirt
    # (tag VERSION-RELEASE) or registry.suse.com/suse/sles/<os version> (tag VERSION).
    my $source = q{quay\.io/kubevirt|registry\.suse\.com/alp/kubevirt|registry\.suse\.com/suse/sles/[0-9.]+};
    # An optional numeric RPM release is part of the tag. Match the complete tag
    # and keep its trailing separator or quote.
    my $release = q{(-[0-9][0-9.]*)?};
    my $end = q{([[:space:]\"']|$)};
    foreach my $manifest (@manifest_paths) {
        assert_script_run(qq(sed -E -i "s#($source)/($component_pattern):v?$version_re$release$end#$registry_host/$repo/\\2:$tag\\4#g" $manifest));
    }
}

sub assert_manifest_images {
    # Check the manifests after the image rewrite: every virt-* and cdi-* image
    # must come from the selected registry path, and no quay.io reference may
    # remain. sed exits 0 when it replaces nothing, so the rewrite alone proves
    # nothing.
    my ($registry_path, @manifest_paths) = @_;
    foreach my $manifest (@manifest_paths) {
        assert_script_run(qq(! grep -E '/(virt|cdi)-[a-z-]+:[^[:space:]]' $manifest | grep -qvF '$registry_path/'));
        assert_script_run(qq(! grep -n 'quay\\.io' $manifest));
    }
}

sub assert_no_quay_images {
    # No applied or rendered content may reference quay.io (poo#195341): the
    # 16.x smoke must not pull from there. Name the offending lines.
    my (@paths) = @_;
    assert_script_run(qq(! grep -Hn 'quay\\.io' $_)) foreach @paths;
}

sub manifest_image_names {
    # Names of the virt-* and cdi-* images that the manifests reference under
    # the selected registry path, so that each of them can be checked
    my ($registry_path, @manifest_paths) = @_;
    my $path_re = $registry_path =~ s/\./\\./gr;
    my $output = script_output(qq(grep -hoE '$path_re/(virt|cdi)-[a-z-]+:' @manifest_paths | sed -e 's#.*/##' -e 's#:\$##' | sort -u || true));
    return grep { $_ ne '' } split(/\n/, $output);
}

sub assert_registry_image_tags {
    # Die with the image and tag when the registry lacks the pinned tag for one
    # of the images, so a missing tag is not left to show up as an
    # ImagePullBackOff later (bsc#1252126#c3). The operator tag was picked from
    # the tags of the operator image only.
    my ($host, $base, $tag, @images) = @_;
    my %seen;
    foreach my $image (grep { !$seen{$_}++ } @images) {
        my $name = "$host/$base/$image";
        my @tags = eval { _registry_tags($name, "$registry_curl https://$host/v2/$base/$image/tags/list") };
        die "Cannot list the tags of $name: $@" if $@;
        die "$name:$tag is not published; available tags: @tags" unless grep { $_ eq $tag } @tags;
    }
}

sub _pod_images {
    # One line per image of the containers and init containers of all pods
    my ($scope) = @_;
    my $jsonpath = q({range .items[*]}{range .spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.containers[*]}{.image}{"\n"}{end}{end});
    my %seen;
    return sort grep { $_ ne '' && !$seen{$_}++ } split(/\n/, script_output("kubectl get pods $scope -o jsonpath='$jsonpath'"));
}

sub assert_cluster_images {
    # After the operator reports Available, every pod image of the namespace
    # must come from the selected registry path with the selected tag
    my (%args) = @_;
    my ($namespace, $prefix, $tag) = @args{qw(namespace prefix tag)};
    die 'assert_cluster_images needs a namespace, a registry path and a tag' unless $namespace && $prefix && $tag;
    my @images = _pod_images("-n $namespace");
    record_info("Images in $namespace", @images ? join("\n", @images) : 'none');
    die "No pod runs in the namespace $namespace" unless @images;
    my @foreign = grep { $_ !~ m{^\Q$prefix\E/[^/:@]+:\Q$tag\E$} } @images;
    die "Pod images in $namespace outside $prefix with tag $tag:\n" . join("\n", @foreign) if @foreign;
}

sub assert_no_quay_pod_images {
    # No pod of any namespace may run an image from quay.io (poo#195341)
    my @images = _pod_images('-A');
    my @quay = grep { m{(^|/)quay\.io/} } @images;
    record_info('Images of all pods', @images ? join("\n", @images) : 'none');
    die "Pods run images from quay.io:\n" . join("\n", @quay) if @quay;
}

sub use_plain_http_pull {
    # The private mirror serves plain HTTP (poo#195341). The node-helper pulls
    # the demo image with ctr, which ignores the rke2 registries.yaml mirror
    # config, and ctr -k only skips the TLS verification. Make that pull use
    # --plain-http, then assert it: sed exits 0 when it replaces nothing. Handle
    # both the rendered node-helper.yaml ("i pull -k ${IMAGE1}") and the
    # node-helper-patch.yaml ("i pull -k --local ${IMAGE1}"), and keep --local.
    # The PRE_PULL loop pulls ${i} from registry.suse.de over https: leave it.
    my ($manifest) = @_;
    assert_script_run(q(sed -i -e 's#i pull -k --local ${IMAGE1}#i pull --plain-http --local ${IMAGE1}#' -e 's#i pull -k ${IMAGE1}#i pull --plain-http ${IMAGE1}#' ) . $manifest);
    assert_script_run(q(grep -Eq 'i pull --plain-http( --local)? \$\{IMAGE1\}' ) . $manifest);
    assert_script_run(q(! grep -En 'i pull -k( --local)? \$\{IMAGE1\}' ) . $manifest);
}

sub use_virt_pr_helper_image {
    # SUSE ships the pr-helper image as virt-pr-helper (poo#195341), but the
    # KUBEVIRT_IMAGES list of pre-pull.sh carries the upstream name and the
    # registry answers 404 for it. Rename that list entry only: the other
    # entries and the manifest paths stay unchanged. sed exits 0 when it
    # replaces nothing, so assert both the new and the old entry.
    my ($script) = @_;
    assert_script_run(qq(sed -i -E 's#^([[:space:]]+)pr-helper\$#\\1virt-pr-helper#' $script));
    assert_script_run(qq(grep -Eq '^[[:space:]]+virt-pr-helper\$' $script));
    assert_script_run(qq(! grep -En '^[[:space:]]+pr-helper\$' $script));
}

# Images the 16.x smoke takes from the private mirror (poo#195341). The mirror
# holds them as top-level repositories tagged with the full x.y.z version,
# without a leading v.

sub mirror_image {
    my ($registry, $image, $version) = @_;
    die "mirror_image needs a registry, an image and a version" unless $registry && $image && $version;
    return "$registry:5000/$image:$version";
}

sub assert_mirror_image_tags {
    # Die with the image and tag when the mirror lacks one of the images, so a
    # missing tag is not left to show up as an ImagePullBackOff later
    my ($registry, $version, @images) = @_;
    foreach my $image (@images) {
        my $url = "http://$registry:5000/v2/$image/tags/list";
        my @tags = eval { _registry_tags("$registry:5000/$image", "$registry_curl $url") };
        die "Cannot list the tags of $image in the mirror $registry:5000: $@" if $@;
        die "Image $image:$version is missing in the mirror $registry:5000; available tags: @tags" unless grep { $_ eq $version } @tags;
    }
}

sub replace_mirror_image {
    # Point the quay.io/kubevirt reference of one image at the mirror, then
    # assert it: sed exits 0 when it replaces nothing.
    my ($registry, $image, $version, $manifest) = @_;
    my $mirror = mirror_image($registry, $image, $version);
    my $version_re = $version =~ s/\./\\./gr;
    assert_script_run(qq(sed -E -i "s#quay\\.io/kubevirt/$image:v?$version_re([[:space:]\\"']|\$)#$mirror\\1#g" $manifest));
    assert_script_run("grep -Fq '$mirror' $manifest");
    assert_script_run(qq(! grep -n 'quay\\.io/kubevirt/$image' $manifest));
}

sub patch_losetup_verbose {
    # util-linux 2.42 (SLES 16.1) dropped "losetup --verbose", but the
    # disks-images-provider entrypoint calls it through chroot /host. Decide at
    # run time: when the host losetup lacks the option, make the target
    # container run a copy of the entrypoint without it. The rewrite is
    # yq-free and asserted, because sed exits 0 when it replaces nothing.
    # Return true when the manifest was changed.
    my ($manifest) = @_;
    return 0 if script_run("losetup --help | grep -q -- '--verbose'") == 0;
    # The sed script is a data file, not a heredoc: assert_script_run appends
    # its exit marker to the same line, so a heredoc never ends and hangs the shell.
    # The script uses the image line as the anchor: it adds the command below
    # it, with its indentation. The exec keeps the entrypoint as PID 1, so its
    # TERM trap still works.
    assert_script_run("curl -sSf " . data_url('virt_autotest/kubevirt_tests/losetup-verbose.sed') . " -o losetup-verbose.sed");
    assert_script_run("sed -E -i -f losetup-verbose.sed $manifest");
    assert_script_run("grep -Fq 'exec /bin/bash /tmp/entrypoint.sh' $manifest");
    record_info('losetup workaround', 'The host losetup (util-linux 2.42) has no --verbose, which the disks-images-provider entrypoint uses. The container runs a copy of the entrypoint without it.');
    return 1;
}

sub assert_losetup_workaround {
    # Prove that the applied DaemonSet carries the entrypoint override
    assert_script_run(q{kubectl -n kubevirt get daemonset disks-images-provider -o jsonpath='{.spec.template.spec.containers[?(@.name=="target")].command}' | grep -Fq 'exec /bin/bash /tmp/entrypoint.sh'});
}

sub packaged_testing_manifests {
    # The versioned KubeVirt tests RPM is the only accepted source of the
    # testing manifests: there is no download fallback. Name every missing file.
    my ($testing_dir, @files) = @_;
    my @missing = grep { script_run("test -f $testing_dir/$_") != 0 } @files;
    die "The KubeVirt tests package does not ship @missing in $testing_dir" if @missing;
    return map { "$testing_dir/$_" } @files;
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

sub upload_node_logs {
    # Collect the node logs of the RKE2 containerd and kubelet. It only
    # reads files and never dies, so a post_fail_hook can call it at any time.
    my $rke2_dir = '/var/lib/rancher/rke2';
    my $tail = 'tail -n 5000';
    my $ctr = "$rke2_dir/bin/ctr -a /run/k3s/containerd/containerd.sock -n k8s.io";
    my %opts = (screenshot => 0, timeout => 120);

    save_and_upload_log("$tail $rke2_dir/agent/logs/kubelet.log 2>&1", '/tmp/rke2_kubelet.log', {%opts});
    save_and_upload_log("$tail $rke2_dir/agent/containerd/containerd.log 2>&1", '/tmp/rke2_containerd.log', {%opts});
    save_and_upload_log("$ctr i ls -q 2>&1", '/tmp/rke2_images.log', {%opts});
}

sub upload_host_selinux_report {
    # Collect the SELinux, loop device and file system tool state of the host.
    # The disks-images-provider pod runs losetup, mkfs.ext4 and chcon in the
    # host namespace, so these facts show why it can fail. It only reads and
    # never dies, so a post_fail_hook can call it at any time.
    my %opts = (screenshot => 0, timeout => 120);
    # Each entry is a heading and a command. A missing tool only adds a line.
    my @checks = (
        ['getenforce', 'getenforce'],
        ['sestatus', 'sestatus'],
        ['packages', 'rpm -q e2fsprogs selinux-policy container-selinux'],
        ['tools', 'command -v mkfs.ext4 losetup chcon'],
        ['loop devices', 'ls -l /dev/loop*'],
        ['losetup -a', 'losetup -a'],
        ['svirt_sandbox_file_t', 'command -v seinfo >/dev/null && seinfo -t svirt_sandbox_file_t'],
        ['container_file_t', 'command -v seinfo >/dev/null && seinfo -t container_file_t'],
        ['AVC denials', '(ausearch -m avc -ts today || journalctl -t audit --no-pager || grep avc /var/log/audit/audit.log) | tail -200'],
        ['host image directories', 'ls -laZ /tmp/hostImages /mnt/local-storage']
    );
    my $cmds = join('; ', map { "echo '=== $_->[0]'; $_->[1]" } @checks);

    save_and_upload_log("($cmds) 2>&1", '/tmp/host_selinux_report.log', {%opts});
}

sub mount_host_disk_tmpfs {
    # bsc#1210856: the host-disk tests need a plain tmpfs, mounted now and at boot.
    # container_file_t lets qemu in virt-launcher open the HostDisk images on it.
    # A host without SELinux rejects the context option, so add it only when
    # SELinux is enabled (selinuxenabled also fails when the tool is missing).
    my $dir = '/var/provision/kubevirt.io/tests';
    my $options = script_run('selinuxenabled') == 0 ? 'context=system_u:object_r:container_file_t:s0' : '';
    my $fstab_options = join(',', 'rw', $options || ());
    assert_script_run("mkdir -p $dir && mount -t tmpfs " . ($options ? "-o $options " : '') . "tmpfs $dir");
    assert_script_run("echo 'tmpfs $dir tmpfs $fstab_options 0 0' >> /etc/fstab");
}

1;
