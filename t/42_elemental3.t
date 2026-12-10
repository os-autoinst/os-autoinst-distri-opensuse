use strict;
use warnings;
use Test::Exception;
use Test::MockModule;
use Test::More;
use Test::Warnings;
use Mojo::Message::Response;
use Mojo::Transaction::HTTP;
use List::Util qw(any);
use testapi;

use elemental3;

# Test collect_k8s_logs function
subtest '[collect_k8s_logs]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);
    my (@runs, @uploads, @records);
    $elemental3->redefine(record_info => sub { push @records, [@_] });
    $elemental3->redefine(upload_logs => sub { push @uploads, $_[0] });
    $elemental3->redefine(script_output => sub { $_[0] =~ /^cat / ? "pods\nnodes" : 'output' });

    # No serial login: nothing is collected
    $elemental3->redefine(select_serial_terminal => sub { die "no login\n" });
    $elemental3->redefine(script_run => sub { push @runs, $_[0]; 0 });
    is(collect_k8s_logs(), 0, 'returns 0 without serial login');
    ok((any { $_->[0] eq 'Post Fail' && "@$_" =~ /softfail/ } @records), 'softfail recorded');
    is(scalar(@runs), 0, 'no command executed');

    # Serial login and API server answers: only the pods file is not empty
    $elemental3->redefine(select_serial_terminal => sub { 1 });
    $elemental3->redefine(script_run => sub {
            push @runs, $_[0];
            return 0 if ($_[0] =~ /-s \/tmp\/k8s_get_pods/);
            return ($_[0] =~ /^\[\[ -s/) ? 1 : 0;
    });
    (@runs, @uploads, @records) = ();
    is(collect_k8s_logs(), 1, 'returns 1 with serial login');
    ok((any { $_->[0] eq 'K8s pods' } @records), 'pods status recorded');
    ok((any { /journalctl -q -xeu rke2-server\.service/ } @runs), 'journal collected');
    ok((any { /kubectl get nodes -A/ } @runs), 'each resource listed');
    is_deeply(\@uploads, ['/tmp/k8s_get_pods.log'], 'only non-empty files uploaded');

    # API server does not answer: no resource is listed
    $elemental3->redefine(script_run => sub { push @runs, $_[0]; $_[0] =~ /api-resources/ ? 1 : 0 });
    (@runs, @uploads, @records) = ();
    collect_k8s_logs();
    ok(!(any { /kubectl get \S+ -A/ } @runs), 'no resource listed without API server');
};

# Test elemental3_cmd function
subtest '[elemental3_cmd]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);
    my @calls;
    my %params = (
        config_dir => '/testdir',
        cmd => 'customize --type raw --output /config/image.raw',
        uri =>
          'registry.suse.de/devel/unifiedcore/main/totest/containers/beta/uc/elemental:latest',
        timeout => 120
    );

    # Check required variable
    set_var('CONTAINER_RUNTIMES', undef);
    dies_ok { elemental3_cmd(%params) } 'Fail with required variable not set';

    set_var('CONTAINER_RUNTIMES', 'podman');

    # Check with no arguments
    dies_ok { elemental3_cmd() } 'Croak if no argument is provided';

    # Simulate passing
    $elemental3->redefine('assert_script_run' => sub { return 1 });
    ok(elemental3_cmd(%params), 'Pass with all args defined');

    # Check container runtime call
    $elemental3->redefine('assert_script_run' => sub { push @calls, $_[0] });
    elemental3_cmd(%params);
    ok((any { /podman/ } @calls), 'podman called');
};

# Test elemental3ctl_cmd function
subtest '[elemental3ctl_cmd]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);
    my @calls;
    my %params = (
        cmd => 'install --target /dev/nbd0',
        uri =>
          'registry.suse.de/devel/unifiedcore/main/totest/containers/beta/uc/elemental:latest',
        config_dir => '/testdir',
        overlay_dir => '/testoverlay',
        device => '/dev/nbd0',
        timeout => 120
    );

    # Check required variable
    set_var('CONTAINER_RUNTIMES', undef);
    dies_ok { elemental3ctl_cmd(%params) } 'Fail with required variable not set';

    set_var('CONTAINER_RUNTIMES', 'podman');

    # Check with no arguments
    dies_ok { elemental3ctl_cmd() } 'Croak if no argument is provided';

    # Simulate passing
    $elemental3->redefine('assert_script_run' => sub { return 1 });
    ok(elemental3ctl_cmd(%params), 'Pass with all args defined');

    # Check container runtime call with all options
    $elemental3->redefine('assert_script_run' => sub { push @calls, $_[0] });
    elemental3ctl_cmd(%params);
    ok((any { /podman/ } @calls), 'podman called');
    ok((any { /--privileged/ } @calls), 'privileged container');
    ok((any { /--security-opt label=type:unconfined_t/ } @calls), 'SELinux unconfined_t domain');
    ok((any { /--volume \/testdir:\/config(?!\S)/ } @calls), 'config_dir mounted');
    ok((any { /--volume \/testoverlay:\/extensions(?!\S)/ } @calls), 'overlay_dir mounted');
    ok((any { /--volume \/dev:\/dev/ } @calls), 'host /dev mounted');
    ok((any { /--volume \/run\/udev:\/run\/udev/ } @calls), 'host /run/udev mounted');
    ok((any { /elemental3ctl install --target \/dev\/nbd0/ } @calls), 'elemental3ctl command executed');

    # Check without optional arguments (device, config_dir, overlay_dir)
    @calls = ();
    elemental3ctl_cmd(
        cmd => 'version',
        uri => $params{uri}
    );
    ok(!(any { /--volume \/dev:\/dev/ } @calls), '/dev not mounted when device not specified');
    ok(!(any { /--volume \/run\/udev:\/run\/udev/ } @calls), '/run/udev not mounted when device not specified');
    ok(!(any { /--volume \/testdir/ } @calls), 'config_dir not mounted when not specified');
    ok(!(any { /--volume \/testoverlay/ } @calls), 'overlay_dir not mounted when not specified');
};

# Test get_artifact_uri function
subtest '[get_artifact_uri]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);

    my %params = (
        url => 'https://dist.suse.de/ibs/Devel:/UnifiedCore:/Main:/ToTest',
        arch => 'aarch64',
        regex => '.my-manifest-\([0-9]*\)-\(.*\)',
        prefix => '\.aarch64-.*\.tar\.registry\.txt$'
    );

    # Check with no arguments
    dies_ok { get_artifact_uri() } 'Croak if no argument is provided';

    # Mock get_values to avoid testing it again here
    $elemental3->redefine('get_values' => sub {
            return ('.my-manifest-(123)-(abc).aarch64-1.0.tar.registry.txt', '123', 'abc');
    });

    # Mock Mojo::UserAgent to simulate HTTP GET request
    my $ua_mock = Test::MockModule->new('Mojo::UserAgent');
    $ua_mock->redefine('get' => sub {
            my $res = Mojo::Message::Response->new;
            $res->code(200)->message('OK')->body("some text\npull my-registry.com/my/image:123-abc\nmore text");
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });

    my $uri = get_artifact_uri(%params);
    is($uri, 'my-registry.com/my/image:123-abc', 'get_artifact_uri returns correct URI');

    # Test failed web request
    $ua_mock->redefine('get', sub {
            my $res = Mojo::Message::Response->new;
            $res->code(404)->message('Not Found');
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });
    throws_ok { get_artifact_uri(%params) } qr/Cannot get '$params{url}\/.*': Not Found/, 'croaks on failed web request';

    # Test no match
    $ua_mock->redefine('get', sub {
            my $res = Mojo::Message::Response->new;
            $res->code(200)->message('OK')->body('<a href="no-match.txt">no match</a>');
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });
    throws_ok { get_artifact_uri(%params) } qr/Could not find any URI matching the regex/, 'croaks on no match';
};

# Test get_sysext function
subtest '[get_sysext]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);
    my @calls;
    $elemental3->noop('record_info');

    # Check with no arguments
    dies_ok { get_sysext() } 'Croak if no argument is provided';

    # Simulate with variable set
    set_var('CONTAINER_RUNTIMES', 'podman');
    set_var('SYSEXT_IMAGES_TO_TEST', 'sysext1,sysext2,sysext3');
    $elemental3->redefine('assert_script_run' => sub { push @calls, $_[0] });
    get_sysext(uri => 'my-os-image', tmpdir => '/my-test-dir');
    ok((any { /mkdir/ } @calls), 'mkdir called');
    ok((any { /unpack-image/ } @calls), 'unpack-image called');
    ok((any { /my-os-image/ } @calls), 'container image passed to elemental3ctl_cmd');
};

# Test get_values function
subtest '[get_values]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);

    my %params = (
        url => 'https://dist.suse.de/ibs/Devel:/UnifiedCore:/Main:/ToTest',
        regex => '.*my-manifest-([0-9]*)-(.*)\.aarch64-.*\.tar\.registry\.txt$'
    );

    # Check with no arguments
    dies_ok { get_values() } 'Croak if no argument is provided';

    # Mock Mojo::UserAgent to simulate HTTP GET request
    my $ua_mock = Test::MockModule->new('Mojo::UserAgent');
    $ua_mock->redefine('get' => sub {
            my $res = Mojo::Message::Response->new;
            my $html_body = q{
                <a href="some-other-file.txt">some-other-file.txt</a>
                <a href="base-my-manifest-123-abc.aarch64-1.0.tar.registry.txt">base-my-manifest-123-abc.aarch64-1.0.tar.registry.txt</a>
            };
            $res->code(200)->message('OK')->body($html_body);
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });

    my ($fn, $version, $build) = get_values(%params);
    is($fn, 'base-my-manifest-123-abc.aarch64-1.0.tar.registry.txt', 'get_values returns correct filename');
    is($version, '123', 'get_values returns correct version');
    is($build, 'abc', 'get_values returns correct build');

    # Test failed web request
    $ua_mock->redefine('get', sub {
            my $res = Mojo::Message::Response->new;
            $res->code(404)->message('Not Found');
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });
    throws_ok { get_values(%params) } qr/Cannot get '$params{url}\/': Not Found/, 'croaks on failed web request';

    # Test no match
    $ua_mock->redefine('get', sub {
            my $res = Mojo::Message::Response->new;
            $res->code(200)->message('OK')->body('<a href="no-match.txt">no match</a>');
            my $tx = Mojo::Transaction::HTTP->new;
            $tx->res($res);
            return $tx;
    });
    throws_ok { get_values(%params) } qr/Could not find any file matching the regex/, 'croaks on no match';
};

# Test split_image_ref function
subtest '[split_image_ref]' => sub {
    dies_ok { split_image_ref() } 'Croak if no argument is provided';
    dies_ok { split_image_ref('') } 'Croak if argument is empty';

    is_deeply([split_image_ref('registry.example.com/my/image:1.2-3')],
        ['registry.example.com/my/image', '1.2-3'], 'name and tag');
    is_deeply([split_image_ref('registry.example.com:5000/my/image:1.2-3')],
        ['registry.example.com:5000/my/image', '1.2-3'], 'registry port kept in name');
    is_deeply([split_image_ref('registry.example.com:5000/my/image')],
        ['registry.example.com:5000/my/image', ''], 'no tag with registry port');
    is_deeply([split_image_ref('my/image')], ['my/image', ''], 'no tag');
};

# Test kubectl_cmd function
subtest '[kubectl_cmd]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine('script_retry' => sub { 0 });
    is(kubectl_cmd(cmd => 'get pods'), 0, 'kubectl_cmd: success');

    # Test failure
    my $my_cmd = 'get pods';
    $elemental3->redefine('script_retry' => sub { die "kubectl command '$my_cmd' failed!\n" });
    throws_ok { kubectl_cmd(cmd => $my_cmd) } qr/kubectl command '$my_cmd' failed!/, 'dies on failure';

    # Test missing cmd
    throws_ok { kubectl_cmd() } qr/Missing required argument <cmd>!/, 'croaks on missing cmd';
    throws_ok { kubectl_cmd(cmd => '') } qr/Missing required argument <cmd>!/, 'croaks on empty cmd';
};

# Test wait_k8s_state function
subtest '[wait_k8s_state]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine('script_retry' => sub { 0 });
    is(wait_k8s_state(regex => 'Running'), 0, 'wait_k8s_state: success');

    # Test failure
    $elemental3->redefine('script_retry' => sub { die "K8s cluster did not reach the required state\n" });
    throws_ok { wait_k8s_state(regex => 'Running') } qr/K8s cluster did not reach the required state/, 'dies on failure';

    # Test missing regex
    throws_ok { wait_k8s_state() } qr/A regex should be defined!/, 'croaks on missing regex';
    throws_ok { wait_k8s_state(regex => '') } qr/A regex should be defined!/, 'croaks on empty regex';
};

# Test wait_kubectl_cmd function
subtest '[wait_kubectl_cmd]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine('script_retry' => sub { 0 });
    is(wait_kubectl_cmd(), 0, 'wait_kubectl_cmd: success');

    # Test failure
    $elemental3->redefine('script_retry' => sub { die "kubectl command did not appear\n" });
    throws_ok { wait_kubectl_cmd() } qr/kubectl command did not appear/, 'dies on failure';
};

# Test wait_nodes_ready function
subtest '[wait_nodes_ready]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine('validate_script_output_retry' => sub { 0 });
    is(wait_nodes_ready(), 0, 'wait_nodes_ready: success');

    # Test failure
    $elemental3->redefine('validate_script_output_retry' => sub { die "K8s nodes not ready\n" });
    throws_ok { wait_nodes_ready() } qr/K8s nodes not ready/, 'dies on failure';
};

# Test wait_on_cmd function
subtest '[wait_on_cmd]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine(script_retry => sub { 0 });
    is(wait_on_cmd(cmd => 'true'), 0, 'wait_on_cmd: success');

    # Test failure
    my $my_cmd = 'not_found_cmd';
    $elemental3->redefine('script_retry' => sub { die "Command '$my_cmd' did not appear\n" });
    throws_ok { wait_on_cmd(cmd => $my_cmd) } qr/Command '$my_cmd' did not appear/, 'dies on failure';

    # Test missing cmd
    throws_ok { wait_on_cmd() } qr/Missing required argument <cmd>!/, 'croaks on missing cmd';
    throws_ok { wait_on_cmd(cmd => '') } qr/Missing required argument <cmd>!/, 'croaks on empty cmd';
};

# Test wait_script_output function
subtest '[wait_script_output]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3');

    # Test success
    $elemental3->redefine(script_output_retry => sub { 'output' });
    is(wait_script_output(cmd => 'echo output'), 'output', 'wait_script_output: success');

    # Test failure
    my $my_cmd = 'not_found_cmd';
    $elemental3->redefine('script_output_retry' => sub { die "Command '$my_cmd' timed out\n" });
    throws_ok { wait_script_output(cmd => $my_cmd) } qr/Command '$my_cmd' timed out/, 'dies on failure';

    # Test missing cmd
    throws_ok { wait_script_output() } qr/Missing required argument <cmd>!/, 'croaks on missing cmd';
    throws_ok { wait_script_output(cmd => '') } qr/Missing required argument <cmd>!/, 'croaks on empty cmd';
};

# Test wait_serial_or_emergency function
subtest '[wait_serial_or_emergency]' => sub {
    my $elemental3 = Test::MockModule->new('elemental3', no_auto => 1);
    my %params = (regexp => qr/login:/, what => 'the login prompt', deadline => time + 60);
    my @serial;
    $elemental3->redefine(wait_serial => sub { shift @serial });
    $elemental3->redefine(check_screen => sub { 0 });

    # Check with missing arguments
    throws_ok { wait_serial_or_emergency() } qr/Missing required argument!/, 'croaks on missing arguments';
    throws_ok { wait_serial_or_emergency(regexp => qr/login:/, what => 'x') } qr/Missing required argument!/, 'croaks on missing deadline';

    # Pattern found after some tries
    @serial = (undef, undef, 'login:');
    lives_ok { wait_serial_or_emergency(%params) } 'returns when the pattern is found';
    is(scalar(@serial), 0, 'serial output read until the pattern is found');

    # Emergency mode on the screen
    @serial = ();
    $elemental3->redefine(check_screen => sub { 1 });
    throws_ok { wait_serial_or_emergency(%params) } qr/Emergency mode detected while waiting for the login prompt/, 'dies on emergency mode';

    # Deadline reached
    $elemental3->redefine(check_screen => sub { 0 });
    throws_ok { wait_serial_or_emergency(%params, deadline => time - 1) } qr/Timeout waiting for the login prompt/, 'dies on timeout';
};

done_testing;
