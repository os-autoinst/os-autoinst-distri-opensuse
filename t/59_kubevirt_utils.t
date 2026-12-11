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
