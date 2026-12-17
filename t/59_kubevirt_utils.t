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

subtest 'Select the requested KubeVirt and CDI streams' => sub {
    my %vars = (KUBEVIRT_VERSION => '1.10', KUBEVIRT_CDI_VERSION => '1.67');
    my @cdi = map { "containerized-data-importer$_-manifests" } qw(1.65 1.66 1.67 1.68);
    $mock->redefine(get_var => sub { $vars{$_[0]} });
    $mock->redefine(script_output => sub {
            return join "\n", qw(kubevirt1.8-tests kubevirt1.9-tests kubevirt1.10-tests) if $_[0] =~ /zypper se -r Virt-Tests-Repo kubevirt/;
            return join "\n", @cdi if $_[0] =~ /zypper se -r Virt-Manifests-Repo containerized-data-importer/;
            die "Unexpected command: $_[0]";
    });

    is_deeply([select_kubevirt_packages('16.1', 'Virt-Tests-Repo', 'Virt-Manifests-Repo')],
        ['kubevirt1.10-tests', 'containerized-data-importer1.67-manifests'], 'use the requested CDI even when a newer stream exists');
    @cdi = grep { $_ ne 'containerized-data-importer1.67-manifests' } @cdi;
    throws_ok { select_kubevirt_packages('16.1', 'Virt-Tests-Repo', 'Virt-Manifests-Repo') }
    qr/Requested CDI manifests package containerized-data-importer1\.67-manifests is not in 16\.1/,
      'do not substitute an older or newer CDI when the requested package is absent';

    delete $vars{KUBEVIRT_CDI_VERSION};
    $vars{KUBEVIRT_VERSION} = '1.9';
    is_deeply([select_kubevirt_packages('16.0', 'Virt-Tests-Repo', 'Virt-Manifests-Repo')],
        ['kubevirt1.9-tests', 'containerized-data-importer1.66-manifests'], 'keep rank-based selection when CDI is not pinned');
};

subtest 'Select the image source independently for each component' => sub {
    for my $component (qw(kubevirt cdi)) {
        is(kubevirt_image_source($component, undef, 0), 'released', "$component uses released images by default");
        is(kubevirt_image_source($component, undef, 1), 'slfo-test', "$component can opt into SLFO outside incidents");
        for my $incident (qw(kubevirt cdi)) {
            my $expected = $component eq $incident ? 'maintenance' : 'released';
            for my $use_slfo_test (0, 1) {
                is(kubevirt_image_source($component, $incident, $use_slfo_test), $expected,
                    "$component uses $expected during a $incident incident with SLFO opt-in $use_slfo_test");
            }
        }
    }
};

subtest 'Select an exact BCI build from the 16.1 test registry' => sub {
    my $base = 'suse/slfo/products/bci/16.1/test/containerfile/suse/sles/16.1';
    my $reply = encode_json({tags => [qw(1.10.0-2.9 1.10.0-2.10 1.10.0-1.42 1.10.01-90.0 1x10x0-80.0 1.10.0-dev)]});
    $mock->redefine(script_output => sub {
            like($_[0], qr{\bcurl -fsS .*https://registry\.suse\.de/v2/\Q$base\E/virt-operator/tags/list$}, 'fetch the 16.1 tags and fail on HTTP errors');
            return $reply;
    });
    my %args = (os_version => '16.1', image => 'virt-operator', version => '1.10.0');

    is_deeply([virt_autotest::kubevirt_utils::test_registry_image(%args)],
        ['registry.suse.de', $base, '1.10.0-2.10'], 'sort build revisions numerically and match the exact RPM version');
    $reply = encode_json({tags => ['1.10.01-90.0', '1x10x0-80.0']});
    throws_ok { virt_autotest::kubevirt_utils::test_registry_image(%args) }
    qr/No virt-operator tag for 1\.10\.0/, 'do not accept version prefixes or regex lookalikes';
    $reply = '{"tags":null}';
    throws_ok { virt_autotest::kubevirt_utils::test_registry_image(%args) }
    qr/No virt-operator tag for 1\.10\.0/, 'an empty registry has no matching build';
    $reply = 'not JSON';
    throws_ok { virt_autotest::kubevirt_utils::test_registry_image(%args) }
    qr/Invalid tag listing/, 'distinguish an invalid registry response from an unpublished version';
};

subtest 'operator_image resolves each component from one source' => sub {
    my %vars = (INCIDENT_ID => '12345', SCC_URL => 'https://scc.example');
    my (@commands, @records);
    $mock->redefine(get_var => sub { $vars{$_[0]} // $_[1] });
    $mock->redefine(get_required_var => sub { $vars{$_[0]} // die "$_[0] missing" });
    $mock->redefine(record_info => sub { push @records, [@_] });
    $mock->redefine(script_output => sub {
            push @commands, $_[0];
            return encode_json({tags => [qw(1.10.0-2.10 1.10.0-1.1 1.67.0-3.4 1.67.0-1.2)]});
    });
    my %common = (os_version => '16.1', use_slfo_test => 1);
    my %kubevirt = (component => 'kubevirt', image => 'virt-operator', version => '1.10.0', rpm_tag => '1.10.0-1.1');
    my %cdi = (component => 'cdi', image => 'cdi-operator', version => '1.67.0', rpm_tag => '1.67.0-1.2');

    is_deeply([operator_image(%common, %kubevirt)],
        ['registry.suse.de', 'suse/slfo/products/bci/16.1/test/containerfile/suse/sles/16.1', '1.10.0-2.10'],
        'outside incidents the opt-in uses the newest test-registry build');
    like($records[-1][1], qr/^Source: slfo-test\n/, 'record which source was used');

    @commands = ();
    is_deeply([operator_image(%common, %cdi, incident_component => 'cdi')],
        ['registry.suse.de', 'suse/maintenance/12345/containerfile/suse/sles/16.1', '1.67.0-1.2'],
        'the incident component uses its maintenance image and RPM tag');
    like($commands[0], qr{/v2/suse/maintenance/12345/containerfile/suse/sles/16\.1/cdi-operator/tags/list$}, 'check the maintenance tag is published');

    @commands = ();
    is_deeply([operator_image(%common, %kubevirt, incident_component => 'cdi')],
        ['registry.suse.com', 'suse/sles/16.1', '1.10.0-2.10'],
        'the other component stays released during an incident, even with the opt-in');
    like($commands[0], qr{^token=\$\(curl -fsS .*"https://scc\.example/api/registry/authorize\?.*scope=repository:suse/sles/16\.1/virt-operator:pull"}, 'authorize against SCC');
    like($commands[0], qr{--oauth2-bearer "\$token" https://registry\.suse\.com/v2/suse/sles/16\.1/virt-operator/tags/list$}, 'keep the token out of the logged command');

    $mock->redefine(script_output => sub { encode_json({tags => ['1.67.0-3.4']}) });
    throws_ok { operator_image(%common, %cdi, incident_component => 'cdi') }
    qr/cdi-operator:1\.67\.0-1\.2 is not published/, 'fail when the maintenance image is missing';
};

subtest 'Rewrite complete operator tags without changing other references' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('cdi-operator.yaml');
    $manifest->spurt(<<'YAML');
    image: quay.io/kubevirt/cdi-operator:v1.67.0
    value: "quay.io/kubevirt/cdi-importer:1.67.0"
    value: 'quay.io/kubevirt/cdi-cloner:1.67.0' # a quoted operand
    value: quay.io/kubevirt/cdi-importer:1.67.0-rc.1
    value: quay.io/kubevirt/cdi-importer:1.67.01
    value: quay.io/kubevirt/unrelated:1.67.0
YAML
    $mock->redefine(assert_script_run => sub { is(system('sh', '-c', $_[0]), 0, 'manifest rewrite ran successfully') });
    replace_operator_images('registry.suse.de', 'suse/images', '1.67.0-2.10', 'cdi-[a-z-]+', "$manifest");
    is($manifest->slurp, <<'YAML', 'rewrite the operator and matching operands only');
    image: registry.suse.de/suse/images/cdi-operator:1.67.0-2.10
    value: "registry.suse.de/suse/images/cdi-importer:1.67.0-2.10"
    value: 'registry.suse.de/suse/images/cdi-cloner:1.67.0-2.10' # a quoted operand
    value: quay.io/kubevirt/cdi-importer:1.67.0-rc.1
    value: quay.io/kubevirt/cdi-importer:1.67.01
    value: quay.io/kubevirt/unrelated:1.67.0
YAML
};

subtest 'Rewrite the image forms of the SUSE manifests RPMs' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('cdi-operator.yaml');
    # alp/kubevirt carries the RPM VERSION-RELEASE, suse/sles/<os version> the plain VERSION
    $manifest->spurt(<<'YAML');
        - name: OPERATOR_VERSION
          value: 1.65.0-160000.3.1
        - name: CONTROLLER_IMAGE
          value: registry.suse.com/alp/kubevirt/cdi-controller:1.65.0-160000.3.1
        - name: IMPORTER_IMAGE
          value: "registry.suse.com/suse/sles/16.0/cdi-importer:1.65.0"
        - name: CLONER_IMAGE
          value: 'registry.suse.com/suse/sles/16.1/cdi-cloner:1.65.0-3.4' # a quoted operand
        image: registry.suse.com/alp/kubevirt/cdi-operator:1.65.0-160000.3.1
        image: registry.suse.com/suse/sles/16.0/cdi-operator:v1.65.0
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.0-rc.1
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.01
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.66.0-160000.1.1
        value: registry.suse.com/alp/kubevirt/unrelated:1.65.0-160000.3.1
        value: registry.example.com/alp/kubevirt/cdi-importer:1.65.0-160000.3.1
YAML
    $mock->redefine(assert_script_run => sub { is(system('sh', '-c', $_[0]), 0, 'manifest rewrite ran successfully') });
    replace_operator_images('registry.suse.de', 'suse/images', '1.65.0-6.7', 'cdi-[a-z-]+', "$manifest");
    is($manifest->slurp, <<'YAML', 'rewrite both SUSE registry forms and keep other references');
        - name: OPERATOR_VERSION
          value: 1.65.0-160000.3.1
        - name: CONTROLLER_IMAGE
          value: registry.suse.de/suse/images/cdi-controller:1.65.0-6.7
        - name: IMPORTER_IMAGE
          value: "registry.suse.de/suse/images/cdi-importer:1.65.0-6.7"
        - name: CLONER_IMAGE
          value: 'registry.suse.de/suse/images/cdi-cloner:1.65.0-6.7' # a quoted operand
        image: registry.suse.de/suse/images/cdi-operator:1.65.0-6.7
        image: registry.suse.de/suse/images/cdi-operator:1.65.0-6.7
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.0-rc.1
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.65.01
        value: registry.suse.com/alp/kubevirt/cdi-importer:1.66.0-160000.1.1
        value: registry.suse.com/alp/kubevirt/unrelated:1.65.0-160000.3.1
        value: registry.example.com/alp/kubevirt/cdi-importer:1.65.0-160000.3.1
YAML

    my $kubevirt = $dir->child('kubevirt-operator.yaml');
    $kubevirt->spurt("        image: registry.suse.com/alp/kubevirt/virt-operator:1.8.4-160000.3.1\n        image: quay.io/kubevirt/virt-operator:v1.8.4\n");
    replace_operator_images('registry.suse.de', 'suse/images', '1.8.4-9.4', 'virt-operator', "$kubevirt");
    is($kubevirt->slurp, "        image: registry.suse.de/suse/images/virt-operator:1.8.4-9.4\n" x 2, 'rewrite the virt-operator image in both forms');
};

subtest 'Check the rewritten manifests for foreign images' => sub {
    my $dir = tempdir;
    my $prefix = 'registry.suse.de/suse/images';
    my $good = $dir->child('good.yaml');
    $good->spurt("        image: $prefix/virt-operator:1.8.4-9.4\n        value: $prefix/cdi-importer:1.65.0-6.7\n        value: other.example/unrelated:1.0\n");
    my @commands;
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    lives_ok { assert_manifest_images($prefix, "$good") } 'accept manifests that use the selected registry path only';
    is(scalar @commands, 2, 'run the image and the quay.io check');

    my $foreign = $dir->child('foreign.yaml');
    $foreign->spurt("        image: $prefix/virt-operator:1.8.4-9.4\n        value: registry.suse.com/suse/sles/16.0/cdi-importer:1.65.0\n");
    throws_ok { assert_manifest_images($prefix, "$foreign") } qr/failed/, 'reject a virt-* or cdi-* image outside the selected registry path';

    my $quay = $dir->child('quay.yaml');
    $quay->spurt("        image: $prefix/virt-operator:1.8.4-9.4\n        value: quay.io/kubevirt/disks-images-provider:v1.8.4\n");
    throws_ok { assert_manifest_images($prefix, "$quay") } qr/failed/, 'reject a remaining quay.io reference';
};

subtest 'Check that no quay.io reference remains' => sub {
    my $dir = tempdir;
    my $clean = $dir->child('clean.yaml');
    $clean->spurt("image: kubevirt-registry.example:5000/disks-images-provider:1.8.4\n");
    my $quay = $dir->child('quay.yaml');
    $quay->spurt("image: kubevirt-registry.example:5000/a:1\nvalue: quay.io/kubevirt/alpine-ext-kernel-boot-demo:v1.8.4\n");
    my @commands;
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    lives_ok { assert_no_quay_images("$clean", "$clean") } 'accept content without quay.io';
    is(scalar @commands, 2, 'check each path');
    throws_ok { assert_no_quay_images("$clean", "$quay") } qr/failed/, 'reject a rendered file that still pulls from quay.io';
};

subtest 'Pull the node-helper image over plain HTTP' => sub {
    my $dir = tempdir;
    my $helper = $dir->child('node-helper.yaml');
    $helper->spurt("  \${CTR} i pull -k \${IMAGE1}\n  \${CTR} i pull -k other:1\n");
    my @commands;
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    lives_ok { use_plain_http_pull("$helper") } 'rewrite and assert the IMAGE1 pull';
    is(scalar @commands, 3, 'rewrite, then check the new and the old pull');
    is($helper->slurp, "  \${CTR} i pull --plain-http \${IMAGE1}\n  \${CTR} i pull -k other:1\n", 'change only the IMAGE1 pull');

    # The node-helper patch pulls with --local; keep it and skip the PRE_PULL loop
    my $patch = $dir->child('node-helper-patch.yaml');
    $patch->spurt("  \${CTR} i pull -k --local \${IMAGE1} > /dev/null\n  \${CTR} i pull -k --local \${i} > /dev/null\n");
    @commands = ();
    lives_ok { use_plain_http_pull("$patch") } 'rewrite and assert the IMAGE1 pull with --local';
    is(scalar @commands, 3, 'rewrite, then check the new and the old pull');
    is($patch->slurp, "  \${CTR} i pull --plain-http --local \${IMAGE1} > /dev/null\n  \${CTR} i pull -k --local \${i} > /dev/null\n", 'keep --local and leave the PRE_PULL loop at -k');

    my $other = $dir->child('other.yaml');
    $other->spurt("  \${CTR} i pull -k other:1\n");
    throws_ok { use_plain_http_pull("$other") } qr/failed/, 'reject a rendered file without the IMAGE1 pull';
};

subtest 'Rename the pr-helper image in pre-pull.sh' => sub {
    my $dir = tempdir;
    my $script = $dir->child('pre-pull.sh');
    my @commands;
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    my $list = "KUBEVIRT_IMAGES=\"\n    libguestfs-tools\n    pr-helper\n    virt-api\n    virt-operator\n\"\n";
    $script->spurt("KUBEVIRT_OPERATOR=/tmp/pr-helper\n$list");
    lives_ok { use_virt_pr_helper_image("$script") } 'rename and assert the pr-helper entry';
    is(scalar @commands, 3, 'rewrite, then check the new and the old entry');
    is($script->slurp, "KUBEVIRT_OPERATOR=/tmp/pr-helper\n" . $list =~ s/    pr-helper/    virt-pr-helper/r,
        'change only the list entry and keep the other images');

    @commands = ();
    lives_ok { use_virt_pr_helper_image("$script") } 'accept a script that already uses virt-pr-helper';

    my $other = $dir->child('other.sh');
    $other->spurt("KUBEVIRT_IMAGES=\"\n    virt-api\n\"\n");
    throws_ok { use_virt_pr_helper_image("$other") } qr/failed/, 'reject a script without the pr-helper entry';
};

subtest 'Build the mirror image reference without a v prefix' => sub {
    is(mirror_image('mirror.example', 'disks-images-provider', '1.8.4'), 'mirror.example:5000/disks-images-provider:1.8.4', 'host, port 5000, image and plain x.y.z tag');
    throws_ok { mirror_image('mirror.example', 'disks-images-provider') } qr/needs a registry, an image and a version/, 'require a version';
};

subtest 'Die when the mirror lacks an image or tag' => sub {
    my @commands;
    $mock->redefine(script_output => sub { push @commands, $_[0]; return encode_json({tags => [qw(1.7.4 1.8.4 1.9.1)]}) });
    lives_ok { assert_mirror_image_tags('mirror.example', '1.8.4', qw(alpine-ext-kernel-boot-demo disks-images-provider)) } 'accept images that carry the tag';
    like($commands[1], qr{http://mirror\.example:5000/v2/disks-images-provider/tags/list$}, 'ask the plain-HTTP mirror for the tag list');

    throws_ok { assert_mirror_image_tags('mirror.example', '1.8.3', 'disks-images-provider') }
qr{Image disks-images-provider:1\.8\.3 is missing in the mirror mirror\.example:5000; available tags: 1\.7\.4 1\.8\.4 1\.9\.1}, 'name the image, the tag and the available tags';

    $mock->redefine(script_output => sub { die "curl: (22) The requested URL returned error: 404\n" });
    throws_ok { assert_mirror_image_tags('mirror.example', '1.8.4', 'disks-images-provider') }
    qr/Cannot list the tags of disks-images-provider in the mirror mirror\.example:5000: curl: \(22\)/, 'name the image when the repository is missing';
};

subtest 'Rewrite the disks-images-provider image to the mirror' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('disks-images-provider.yaml');
    $manifest->spurt(<<'YAML');
        image: quay.io/kubevirt/disks-images-provider:v1.8.4
        image: "quay.io/kubevirt/disks-images-provider:1.8.4"
        image: quay.io/kubevirt/disks-images-provider:v1.8.41
        image: quay.io/kubevirt/other:v1.8.4
YAML
    $mock->redefine(assert_script_run => sub { return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    throws_ok { replace_mirror_image('mirror.example', 'disks-images-provider', '1.8.4', "$manifest") }
    qr/failed/, 'reject a leftover quay.io reference of the image (other tag)';
    is($manifest->slurp, <<'YAML', 'rewrite the exact version only, in both quoting forms');
        image: mirror.example:5000/disks-images-provider:1.8.4
        image: "mirror.example:5000/disks-images-provider:1.8.4"
        image: quay.io/kubevirt/disks-images-provider:v1.8.41
        image: quay.io/kubevirt/other:v1.8.4
YAML

    $manifest->spurt("        image: quay.io/kubevirt/disks-images-provider:v1.8.4\n");
    lives_ok { replace_mirror_image('mirror.example', 'disks-images-provider', '1.8.4', "$manifest") } 'accept a fully rewritten manifest';
    is($manifest->slurp, "        image: mirror.example:5000/disks-images-provider:1.8.4\n", 'use the mirror path and the tag without v');

    $manifest->spurt("        image: example.org/disks-images-provider:v1.8.4\n");
    throws_ok { replace_mirror_image('mirror.example', 'disks-images-provider', '1.8.4', "$manifest") } qr/failed/, 'fail when there is nothing to rewrite';
};

subtest 'Work around the missing losetup --verbose in the disks-images-provider entrypoint' => sub {
    my $dir = tempdir;
    my $manifest = $dir->child('disks-images-provider.yaml');
    my $original = <<'YAML';
      containers:
        - name: target
          image: mirror.example:5000/disks-images-provider:1.8.4
          imagePullPolicy: Always
        - name: other
          image: mirror.example:5000/other:1.8.4
YAML
    my $host_has_verbose = 0;
    my @commands;
    $mock->redefine(script_run => sub { push @commands, $_[0]; return $host_has_verbose ? 0 : 1 });
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return system('sh', '-c', $_[0]) == 0 ? 0 : die "failed: $_[0]" });
    my $cwd = Mojo::File->new('.')->to_abs;
    my $sed_file = $cwd->child('data/virt_autotest/kubevirt_tests/losetup-verbose.sed');
    $mock->redefine(data_url => sub { return "file://$sed_file" if $_[0] eq 'virt_autotest/kubevirt_tests/losetup-verbose.sed'; die "Unexpected data file: $_[0]" });
    chdir "$dir";

    $manifest->spurt($original);
    $host_has_verbose = 1;
    is(patch_losetup_verbose("$manifest"), 0, 'report no change when the host losetup has --verbose');
    is($manifest->slurp, $original, 'leave the manifest as is');
    like($commands[0], qr/losetup --help \| grep -q -- '--verbose'/, 'decide at run time, not by version');

    $host_has_verbose = 0;
    is(patch_losetup_verbose("$manifest"), 1, 'report the change when the host losetup lacks --verbose');
    ok((grep { /^curl .*losetup-verbose\.sed -o losetup-verbose\.sed$/ } @commands), 'fetch the sed script as a data file');
    is(scalar(grep { /<</ } @commands), 0, 'use no heredoc in any command');
    is($manifest->slurp, <<'YAML', 'override the command of the image line, keep the indentation and the rest');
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
    throws_ok { patch_losetup_verbose("$manifest") } qr/failed/, 'fail when the manifest has no disks-images-provider image';

    chdir "$cwd";
    @commands = ();
    $mock->redefine(assert_script_run => sub { push @commands, $_[0]; return 0 });
    assert_losetup_workaround();
    like($commands[0], qr/kubectl -n kubevirt get daemonset disks-images-provider .*\.name=="target".*\.command.*grep -Fq 'exec \/bin\/bash \/tmp\/entrypoint\.sh'/, 'check the applied DaemonSet');
};

subtest 'Accept testing manifests from the tests package only' => sub {
    my $dir = tempdir;
    my @files = qw(rbac-for-testing.yaml disks-images-provider.yaml uploadproxy-nodeport.yaml);
    $mock->redefine(script_run => sub { return $_[0] =~ /^test -f (\S+)$/ && -f $1 ? 0 : 1 });
    $dir->child($_)->spurt('') foreach @files;
    is_deeply([packaged_testing_manifests("$dir", @files)], [map { "$dir/$_" } @files], 'return the packaged paths in order');

    unlink "$dir/disks-images-provider.yaml", "$dir/uploadproxy-nodeport.yaml";
    throws_ok { packaged_testing_manifests("$dir", @files) }
    qr/does not ship disks-images-provider\.yaml uploadproxy-nodeport\.yaml in \Q$dir\E/, 'name every missing file instead of downloading it';
};

subtest 'List the images that the manifests take from the selected registry' => sub {
    my $dir = tempdir;
    my $prefix = 'registry.suse.de/suse/images';
    my $manifest = $dir->child('kubevirt-operator.yaml');
    $manifest->spurt("        image: $prefix/virt-operator:1.10.0-2.10\n        value: $prefix/virt-api:1.10.0-2.10\n        value: registry.suse.deXsuse/images/virt-api:1.10.0-2.10\n        value: other.example/virt-handler:1.10.0-2.10\n        value: $prefix/virt-operator:1.10.0-2.10\n");
    $mock->redefine(script_output => sub { return scalar qx($_[0]) });
    is_deeply([manifest_image_names($prefix, "$manifest")], [qw(virt-api virt-operator)], 'name each image of the selected path once');
};

subtest 'Check the pinned tag for every image of the registry' => sub {
    my @commands;
    my %tags = ('virt-operator' => [qw(1.10.0-2.10 1.10.0-1.1)], 'virt-api' => ['1.10.0-2.10'], 'virt-handler' => ['1.10.0-1.1']);
    $mock->redefine(script_output => sub {
            push @commands, $_[0];
            my ($image) = $_[0] =~ m{/v2/\S+/([^/]+)/tags/list$};
            die "curl: (22) The requested URL returned error: 404\n" unless $tags{$image};
            return encode_json({tags => $tags{$image}});
    });
    lives_ok { assert_registry_image_tags('registry.suse.de', 'suse/images', '1.10.0-2.10', qw(virt-operator virt-api virt-operator)) } 'accept images that publish the tag';
    is(scalar @commands, 2, 'ask once per image');
    throws_ok { assert_registry_image_tags('registry.suse.de', 'suse/images', '1.10.0-2.10', qw(virt-operator virt-handler)) }
    qr{registry\.suse\.de/suse/images/virt-handler:1\.10\.0-2\.10 is not published; available tags: 1\.10\.0-1\.1}, 'name the image that lacks the tag';
    throws_ok { assert_registry_image_tags('registry.suse.de', 'suse/images', '1.10.0-2.10', 'virt-launcher') }
    qr{Cannot list the tags of registry\.suse\.de/suse/images/virt-launcher: curl: \(22\)}, 'name an image without a repository';
};

subtest 'Check the images of the pods in a namespace' => sub {
    my $prefix = 'registry.suse.de/suse/images';
    my ($output, @commands, @records);
    $mock->redefine(record_info => sub { push @records, [@_] });
    $mock->redefine(script_output => sub { push @commands, $_[0]; return $output });
    my %args = (namespace => 'kubevirt', prefix => $prefix, tag => '1.10.0-2.10');

    $output = "$prefix/virt-operator:1.10.0-2.10\n$prefix/virt-api:1.10.0-2.10\n$prefix/virt-api:1.10.0-2.10\n";
    lives_ok { assert_cluster_images(%args) } 'accept images of the selected path and tag';
    like($commands[0], qr/^kubectl get pods -n kubevirt -o jsonpath=.*initContainers.*containers/, 'read init containers and containers of the namespace');
    is($records[-1][1], "$prefix/virt-api:1.10.0-2.10\n$prefix/virt-operator:1.10.0-2.10", 'record every image once');

    $output = "$prefix/virt-api:1.10.0-2.10\nregistry.suse.com/suse/sles/16.1/virt-handler:1.10.0\n";
    throws_ok { assert_cluster_images(%args) } qr{outside \Q$prefix\E with tag 1\.10\.0-2\.10:\nregistry\.suse\.com/suse/sles/16\.1/virt-handler:1\.10\.0}, 'reject an image of another registry';
    $output = "$prefix/virt-api:1.10.0-1.1\n";
    throws_ok { assert_cluster_images(%args) } qr/virt-api:1\.10\.0-1\.1/, 'reject another tag';
    $output = "$prefix/virt-api:1.10.0-2.10-extra\n$prefix/sub/virt-api:1.10.0-2.10\n$prefix/virt-api\@sha256:abc\n";
    throws_ok { assert_cluster_images(%args) } qr/sha256:abc/, 'reject prefix lookalikes, nested paths and digests';
    $output = '';
    throws_ok { assert_cluster_images(%args) } qr/No pod runs in the namespace kubevirt/, 'reject an empty namespace';
    throws_ok { assert_cluster_images(namespace => 'cdi') } qr/needs a namespace, a registry path and a tag/, 'require all arguments';
};

subtest 'Reject pods that run quay.io images in any namespace' => sub {
    my ($output, @commands);
    $mock->redefine(record_info => sub { });
    $mock->redefine(script_output => sub { push @commands, $_[0]; return $output });
    $output = "docker.io/rancher/hardened-multus-cni:v4.1\nregistry.suse.de/suse/images/virt-api:1.10.0-2.10\n";
    lives_ok { assert_no_quay_pod_images() } 'accept pods without quay.io images';
    like($commands[0], qr/^kubectl get pods -A -o jsonpath=/, 'read all namespaces');
    $output .= "quay.io/kubevirt/alpine-ext-kernel-boot-demo:v1.10.0\nexample.org/quay.io-mirror/a:1\n";
    throws_ok { assert_no_quay_pod_images() } qr{^Pods run images from quay\.io:\nquay\.io/kubevirt/alpine-ext-kernel-boot-demo:v1\.10\.0}m, 'name the quay.io image';
    unlike($@, qr/quay\.io-mirror/, 'do not flag a path that only contains the name');
};

subtest 'Label the host-disk tmpfs only when SELinux is enabled' => sub {
    my ($selinuxenabled_rc, @commands);
    $mock->redefine(script_run => sub { push @commands, $_[0]; return $_[0] eq 'selinuxenabled' ? $selinuxenabled_rc : 0 });
    $mock->redefine(assert_script_run => sub { push @commands, $_[0] });
    my $dir = '/var/provision/kubevirt.io/tests';
    my $context = 'context=system_u:object_r:container_file_t:s0';

    $selinuxenabled_rc = 0;    # exit code 0: SELinux is enabled
    mount_host_disk_tmpfs();
    is_deeply(\@commands, ['selinuxenabled', "mkdir -p $dir && mount -t tmpfs -o $context tmpfs $dir",
            "echo 'tmpfs $dir tmpfs rw,$context 0 0' >> /etc/fstab"], 'add the context to the mount and fstab line with SELinux');

    @commands = ();
    $selinuxenabled_rc = 1;    # non-zero: SELinux is disabled or missing
    mount_host_disk_tmpfs();
    is_deeply(\@commands, ['selinuxenabled', "mkdir -p $dir && mount -t tmpfs tmpfs $dir",
            "echo 'tmpfs $dir tmpfs rw 0 0' >> /etc/fstab"], 'keep the plain tmpfs without SELinux');
    unlike(join("\n", @commands), qr/<<|EOF/, 'use no heredoc');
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
    is(get_var('KUBEVIRT_TEST'), 'core', 'use the core tests');
    is(get_var('KUBEVIRT_VERSION'), '1.10', 'pin KubeVirt');
    is(get_var('KUBEVIRT_CDI_VERSION'), '1.67', 'pin CDI');
    is(get_var('KUBEVIRT_IMAGE_SOURCE'), 'slfo-test', 'pull pre-release images from the BCI test registry');

    @modules = ();
    set_var('SERVICE', 'rke2-agent');
    ok(scheduler::load_yaml_schedule(), 'load the agent schedule');
    is_deeply(\@modules, [@installation, 'virt_autotest/kubevirt_tests_agent'], 'agent installs and joins the server');
};

done_testing;
