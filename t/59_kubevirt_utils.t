# SPDX-License-Identifier: FSFAP

use strict;
use warnings;
use Mojo::File qw(tempdir);
use Mojo::JSON qw(encode_json);
use Test::Exception;
use Test::MockModule;
use Test::More;
use scheduler ();
use testapi qw(get_var set_var);
use virt_autotest::kubevirt_utils;

my $mock = Test::MockModule->new('virt_autotest::kubevirt_utils');
$mock->redefine(record_info => sub { });
# Run the commands of the file helpers for real and die like assert_script_run
my $run = sub { system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" };

subtest 'Select the requested CDI stream' => sub {
    my %vars = (KUBEVIRT_VERSION => '1.10', KUBEVIRT_CDI_VERSION => '1.67');
    my @cdi = map { "containerized-data-importer$_-manifests" } qw(1.65 1.66 1.67 1.68);
    $mock->redefine(get_var => sub { $vars{$_[0]} });
    $mock->redefine(script_output => sub {
            return join "\n", qw(kubevirt1.9-tests kubevirt1.10-tests) if $_[0] =~ /zypper se -r Virt-Tests-Repo kubevirt/;
            return join "\n", @cdi if $_[0] =~ /zypper se -r Virt-Manifests-Repo containerized-data-importer/;
            die "Unexpected command: $_[0]";
    });

    is_deeply([select_kubevirt_packages('16.1', 'Virt-Tests-Repo', 'Virt-Manifests-Repo')],
        ['kubevirt1.10-tests', 'containerized-data-importer1.67-manifests'], 'use the requested CDI even when a newer stream exists');
    @cdi = grep { $_ ne 'containerized-data-importer1.67-manifests' } @cdi;
    throws_ok { select_kubevirt_packages('16.1', 'Virt-Tests-Repo', 'Virt-Manifests-Repo') }
    qr/Requested CDI manifests package containerized-data-importer1\.67-manifests is not in 16\.1/, 'do not substitute another CDI stream';

    delete $vars{KUBEVIRT_CDI_VERSION};
    is_deeply([select_kubevirt_packages('16.1', 'Virt-Tests-Repo', 'Virt-Manifests-Repo')],
        ['kubevirt1.10-tests', 'containerized-data-importer1.68-manifests'], 'pair by rank when CDI is not pinned');
};

subtest 'Select the image source independently for each component' => sub {
    is(kubevirt_image_source('kubevirt', undef, 0), 'released', 'released by default');
    is(kubevirt_image_source('cdi', undef, 1), 'slfo-test', 'the opt-in selects the SLFO test registry');
    is(kubevirt_image_source('cdi', 'cdi', 1), 'maintenance', 'the incident component uses its maintenance image');
    is(kubevirt_image_source('kubevirt', 'cdi', 1), 'released', 'the other component stays released, even with the opt-in');
};

# A fake registry: the tags of each image, answered for the tags/list URL
my (%tags, @commands);
my $fake_registry = sub {
    push @commands, $_[0];
    my ($image) = $_[0] =~ m{/v2/\S+/([^/]+)/tags/list$};
    die "curl: (22) The requested URL returned error: 404\n" unless $tags{$image};
    return encode_json({tags => $tags{$image}});
};
my %operator = (os_version => '16.1', component => 'kubevirt', image => 'virt-operator', version => '1.9.1', rpm_tag => '1.9.1-3.1');
my @kubevirt_images = qw(virt-operator virt-api virt-controller virt-handler virt-launcher virt-exportproxy virt-exportserver pr-helper libguestfs-tools);

subtest 'Released images use the newest tag that all images have' => sub {
    $mock->redefine(get_var => sub { $_[1] });
    $mock->redefine(script_output => $fake_registry);
    # BCI tags all images together, but registry.suse.com gets them one by one
    %tags = map { $_ => [qw(1.9.1-3.1 1.9.1-2.5 1.9.0-9.9)] } @kubevirt_images;
    $tags{$_} = [qw(1.9.1-3.2 1.9.1-3.1 1.9.1-3.10x)] foreach qw(virt-operator virt-api virt-controller virt-exportproxy virt-exportserver pr-helper);
    @commands = ();
    is_deeply([operator_image(%operator)], ['registry.suse.com', 'suse/sles/16.1', '1.9.1-3.1'], 'skip the newer tag that some images lack');
    is(scalar @commands, scalar @kubevirt_images, 'ask each image once');
    like($commands[0], qr{^token=\$\(curl -fsS .*"https://scc\.suse\.com/api/registry/authorize\?.*scope=repository:suse/sles/16\.1/virt-operator:pull"}, 'authorize against SCC');
    like($commands[0], qr{--oauth2-bearer "\$token" https://registry\.suse\.com/v2/suse/sles/16\.1/virt-operator/tags/list$}, 'keep the token out of the logged command');

    $tags{$_} = [qw(1.9.1-3.2 1.9.1-3.1)] foreach @kubevirt_images;
    is_deeply([operator_image(%operator)], ['registry.suse.com', 'suse/sles/16.1', '1.9.1-3.2'], 'all images have the newest tag');

    $tags{$_} = ['1.9.1-3.2'] foreach grep { $_ !~ /^virt-(handler|launcher)$/ } @kubevirt_images;
    $tags{$_} = ['1.9.1-3.1'] foreach qw(virt-handler virt-launcher);
    throws_ok { operator_image(%operator) } qr{No 1\.9\.1 tag is common to all images in registry\.suse\.com/suse/sles/16\.1; newest tags: virt-operator 1\.9\.1-3\.2, .*virt-handler 1\.9\.1-3\.1, virt-launcher 1\.9\.1-3\.1,}, 'name each image and its newest tag when no tag is common';

    is_deeply([component_images('kubevirt', '1.9.1')], \@kubevirt_images, 'KubeVirt 1.9 images');
    %tags = map { $_ => [qw(1.8.4-9.4)] } component_images('kubevirt', '1.8.4');
    is_deeply([operator_image(%operator, version => '1.8.4')], ['registry.suse.com', 'suse/sles/16.1', '1.8.4-9.4'], 'KubeVirt 1.8 images');

    %tags = map { $_ => ['1.9.10-1.1', '1.9.1', '1x9x1-1.1'] } qw(cdi-operator cdi-apiserver cdi-cloner cdi-controller cdi-importer cdi-uploadproxy cdi-uploadserver);
    throws_ok { operator_image(%operator, component => 'cdi', image => 'cdi-operator', version => '1.9.1') }
    qr/No 1\.9\.1 tag is common .*cdi-operator none/, 'accept only the exact version and a build';
};

subtest 'The test registry uses the newest tag that all images have' => sub {
    my %args = (%operator, use_slfo_test => 1);
    %tags = map { $_ => [qw(1.9.1-3.2 1.9.1-3.10)] } @kubevirt_images;
    $tags{'virt-operator'} = [qw(1.9.1-3.10 1.9.1-3.2 1.9.1-2.1)];
    @commands = ();
    is_deeply([operator_image(%args)], ['registry.suse.de', 'suse/slfo/products/bci/16.1/test/containerfile/suse/sles/16.1', '1.9.1-3.10'], 'newest build, compared numerically');
    like($commands[0], qr{^curl -fsS .*https://registry\.suse\.de/v2/suse/slfo/products/bci/16\.1/test/containerfile/suse/sles/16\.1/virt-operator/tags/list$}, 'fail on HTTP errors, no token');

    %tags = map { $_ => ['1.9.1-3.10'] } @kubevirt_images;
    $tags{'virt-launcher'} = ['1.9.1-3.2'];
    throws_ok { operator_image(%args) } qr{No 1\.9\.1 tag is common .*virt-launcher 1\.9\.1-3\.2}, 'die when an image lacks the newest tag';
};

subtest 'Incident images keep the RPM tag' => sub {
    $mock->redefine(get_required_var => sub { $_[0] eq 'INCIDENT_ID' ? '12345' : die });
    my %args = (%operator, incident_component => 'kubevirt');
    %tags = ('virt-operator' => ['1.9.1-3.1', '1.9.1-3.2']);
    is_deeply([operator_image(%args)], ['registry.suse.de', 'suse/maintenance/12345/containerfile/suse/sles/16.1', '1.9.1-3.1'], 'use the maintenance registry');
    $tags{'virt-operator'} = ['1.9.1-3.2'];
    throws_ok { operator_image(%args) } qr/virt-operator:1\.9\.1-3\.1 is not published/, 'die when the incident image is missing';
};

subtest 'Rewrite the image forms of the manifests' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('cdi-operator.yaml');
    # alp/kubevirt carries the RPM VERSION-RELEASE, suse/sles/<os version> the plain VERSION
    $manifest->spurt(<<'YAML');
        image: quay.io/kubevirt/cdi-operator:v1.65.0
        value: registry.suse.com/alp/kubevirt/cdi-controller:1.65.0-160000.3.1
        value: "registry.suse.com/suse/sles/16.0/cdi-importer:1.65.0"
        value: 'registry.suse.com/suse/sles/16.1/cdi-cloner:1.65.0-3.4' # quoted
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.0-rc.1
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.01
        value: registry.suse.com/alp/kubevirt/unrelated:1.65.0-160000.3.1
        value: registry.example.com/alp/kubevirt/cdi-importer:1.65.0-160000.3.1
YAML
    $mock->redefine(assert_script_run => $run);
    replace_operator_images('registry.suse.de', 'suse/images', '1.65.0-6.7', 'cdi-[a-z-]+', "$manifest");
    is($manifest->slurp, <<'YAML', 'rewrite complete tags of the matching components only');
        image: registry.suse.de/suse/images/cdi-operator:1.65.0-6.7
        value: registry.suse.de/suse/images/cdi-controller:1.65.0-6.7
        value: "registry.suse.de/suse/images/cdi-importer:1.65.0-6.7"
        value: 'registry.suse.de/suse/images/cdi-cloner:1.65.0-6.7' # quoted
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.0-rc.1
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.01
        value: registry.suse.com/alp/kubevirt/unrelated:1.65.0-160000.3.1
        value: registry.example.com/alp/kubevirt/cdi-importer:1.65.0-160000.3.1
YAML
};

subtest 'Rewrite the node-helper and mirror images' => sub {
    my $dir = tempdir;
    $mock->redefine(assert_script_run => $run);

    my $helper = $dir->child('node-helper.yaml');
    $helper->spurt("  \${CTR} i pull -k \${IMAGE1}\n  \${CTR} i pull -k --local \${IMAGE1}\n  \${CTR} i pull -k --local \${i}\n");
    use_plain_http_pull("$helper");
    is($helper->slurp, "  \${CTR} i pull --plain-http \${IMAGE1}\n  \${CTR} i pull --plain-http --local \${IMAGE1}\n  \${CTR} i pull -k --local \${i}\n", 'change the IMAGE1 pulls only and keep --local');
    $helper->spurt("  \${CTR} i pull -k other:1\n");
    throws_ok { use_plain_http_pull("$helper") } qr/failed/, 'fail when there is no IMAGE1 pull';

    is(mirror_image('mirror.example', 'disks-images-provider', '1.8.4'), 'mirror.example:5000/disks-images-provider:1.8.4', 'tag without v on port 5000');
    my $manifest = $dir->child('disks-images-provider.yaml');
    $manifest->spurt("        image: quay.io/kubevirt/disks-images-provider:v1.8.4\n        image: \"quay.io/kubevirt/disks-images-provider:1.8.4\"\n        image: quay.io/kubevirt/disks-images-provider:v1.8.41\n");
    replace_mirror_image('mirror.example', 'disks-images-provider', '1.8.4', "$manifest");
    is($manifest->slurp, "        image: mirror.example:5000/disks-images-provider:1.8.4\n        image: \"mirror.example:5000/disks-images-provider:1.8.4\"\n        image: quay.io/kubevirt/disks-images-provider:v1.8.41\n", 'rewrite the exact version only');
    $manifest->spurt("        image: example.org/disks-images-provider:v1.8.4\n");
    throws_ok { replace_mirror_image('mirror.example', 'disks-images-provider', '1.8.4', "$manifest") } qr/failed/, 'fail when there is nothing to rewrite';

    my $clean = $dir->child('clean.yaml');
    $clean->spurt("image: mirror.example:5000/a:1\n");
    lives_ok { assert_no_quay_images("$clean") } 'accept a file without quay.io';
    $clean->spurt("image: quay.io/kubevirt/a:1\n");
    throws_ok { assert_no_quay_images("$clean") } qr/failed/, 'reject a file that pulls from quay.io';
};

subtest 'Work around the missing losetup --verbose' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('disks-images-provider.yaml');
    my $original = "      containers:\n        - name: target\n          image: mirror.example:5000/disks-images-provider:1.8.4\n          imagePullPolicy: Always\n        - name: other\n          image: mirror.example:5000/other:1.8.4\n";
    my ($host_has_verbose, @run) = (1);
    $mock->redefine(script_run => sub { push @run, $_[0]; return $host_has_verbose ? 0 : 1 });
    $mock->redefine(assert_script_run => sub { push @run, $_[0]; $run->($_[0]) });
    my $sed_file = Mojo::File->new('data/virt_autotest/kubevirt_tests/losetup-verbose.sed')->to_abs;
    $mock->redefine(data_url => sub { "file://$sed_file" });
    my $cwd = Mojo::File->new('.')->to_abs;
    chdir "$dir";

    $manifest->spurt($original);
    patch_losetup_verbose("$manifest");
    is($manifest->slurp, $original, 'keep the manifest when the host losetup has --verbose');

    $host_has_verbose = 0;
    patch_losetup_verbose("$manifest");
    is(scalar(grep { /<</ } @run), 0, 'use no heredoc');
    is($manifest->slurp, <<'YAML', 'override the command of the image line');
      containers:
        - name: target
          image: mirror.example:5000/disks-images-provider:1.8.4
          command:
          - /bin/bash
          - -c
          - sed 's/losetup --verbose /losetup /' /entrypoint.sh > /tmp/entrypoint.sh && exec /bin/bash /tmp/entrypoint.sh
          imagePullPolicy: Always
        - name: other
          image: mirror.example:5000/other:1.8.4
YAML
    $manifest->spurt("          image: mirror.example:5000/other:1.8.4\n");
    throws_ok { patch_losetup_verbose("$manifest") } qr/failed/, 'fail without a disks-images-provider image';
    chdir "$cwd";
};

subtest 'Check the pod images' => sub {
    my $prefix = 'registry.suse.com/suse/sles/16.1';
    my ($output, @commands);
    $mock->redefine(script_output => sub { push @commands, $_[0]; return $output });
    $output = "$prefix/virt-api:1.9.1-3.1\n$prefix/virt-api:1.9.1-3.1\n";
    lives_ok { assert_cluster_images('kubevirt', $prefix, '1.9.1-3.1') } 'accept images of the selected path and tag';
    like($commands[0], qr/^kubectl get pods -n kubevirt -o jsonpath=.*initContainers.*containers/, 'read init containers and containers');
    $output = "$prefix/virt-api:1.9.1-3.2\nregistry.suse.com/suse/sles/16.0/virt-handler:1.9.1\n$prefix/sub/virt-api:1.9.1-3.1\n";
    throws_ok { assert_cluster_images('kubevirt', $prefix, '1.9.1-3.1') } qr{outside \Q$prefix\E with tag 1\.9\.1-3\.1:\n.*16\.0/virt-handler:1\.9\.1\n.*/sub/virt-api:1\.9\.1-3\.1\n.*/virt-api:1\.9\.1-3\.2 at }, 'reject other tags, registries and nested paths';
};

subtest 'Label the host-disk tmpfs only when SELinux is enabled' => sub {
    my ($selinuxenabled_rc, @run);
    $mock->redefine(script_run => sub { return $_[0] eq 'selinuxenabled' ? $selinuxenabled_rc : 0 });
    $mock->redefine(assert_script_run => sub { push @run, $_[0] });
    my $dir = '/var/provision/kubevirt.io/tests';
    my $context = 'context=system_u:object_r:container_file_t:s0';

    $selinuxenabled_rc = 0;
    mount_host_disk_tmpfs();
    is_deeply(\@run, ["mkdir -p $dir && mount -t tmpfs -o $context tmpfs $dir", "echo 'tmpfs $dir tmpfs rw,$context 0 0' >> /etc/fstab"], 'add the context with SELinux');
    @run = ();
    $selinuxenabled_rc = 1;
    mount_host_disk_tmpfs();
    is_deeply(\@run, ["mkdir -p $dir && mount -t tmpfs tmpfs $dir", "echo 'tmpfs $dir tmpfs rw 0 0' >> /etc/fstab"], 'keep the plain tmpfs without SELinux');
};

subtest 'The 16.1 smoke schedule selects both roles and pins the streams' => sub {
    my $schedule = Test::MockModule->new('scheduler');
    my @modules;
    $schedule->redefine(loadtest => sub { push @modules, $_[0] });
    set_var('YAML_SCHEDULE', 'schedule/virt_autotest/kubevirt-tests-sle161-smoke.yaml');
    my @installation = qw(installation/ipxe_install installation/agama_reboot virt_autotest/login_console);

    set_var('SERVICE', 'rke2-server');
    ok(scheduler::load_yaml_schedule(), 'load the server schedule');
    is_deeply(\@modules, ['virt_autotest/kubevirt_barriers', @installation, 'virt_autotest/kubevirt_tests_server'], 'server runs the barriers, install and smoke suite');
    is(get_var('KUBEVIRT_CDI_VERSION'), '1.67', 'pin CDI');
    is(get_var('KUBEVIRT_IMAGE_SOURCE'), 'slfo-test', 'pull pre-release images from the BCI test registry');

    @modules = ();
    set_var('SERVICE', 'rke2-agent');
    ok(scheduler::load_yaml_schedule(), 'load the agent schedule');
    is_deeply(\@modules, [@installation, 'virt_autotest/kubevirt_tests_agent'], 'agent installs and joins the server');
};

done_testing;
