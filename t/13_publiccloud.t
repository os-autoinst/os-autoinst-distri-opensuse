use strict;
use warnings;


use Test::More;
use Test::MockObject;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;
use Test::Mock::Time;
use List::Util qw(any);
use testapi 'set_var';

use publiccloud::azure;
use publiccloud::instance;

sub _unset { for my $k (@_) { set_var($k, undef) } }

subtest '[get_blob_name]' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen2');

    my $provider = publiccloud::azure->new();

    my $res = $provider->get_blob_name('SOMETHING.vhdfixed.xz');
    is $res, 'SOMETHING.vhd', "The image name is properly composed";

    _unset('PUBLIC_CLOUD_AZURE_SKU');
};

subtest '[get_blob_name] without .xz' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen2');

    my $provider = publiccloud::azure->new();

    my $res = $provider->get_blob_name('SOMETHING.vhdfixed');
    is $res, 'SOMETHING.vhd', "The image name is properly composed";

    _unset('PUBLIC_CLOUD_AZURE_SKU');
};

subtest '[get_blob_name] with URL' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen2');

    my $provider = publiccloud::azure->new();

    my $res = $provider->get_blob_name('https://download.somewhere.org/SUSE:/SLE-15-SP5:/Update:/PubClouds/images/SOMETHING.vhdfixed.xz');
    is $res, 'SOMETHING.vhd', "The image name is properly composed";

    _unset('PUBLIC_CLOUD_AZURE_SKU');
};

subtest '[get_blob_name] file name too short' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen2');

    my $provider = publiccloud::azure->new();

    my $res;
    eval { $res = $provider->get_blob_name('.xz') };
    is $res, undef, "The image name is too short.";

    _unset('PUBLIC_CLOUD_AZURE_SKU');
};

subtest '[get_blob_uri]' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen2');
    set_var('PUBLIC_CLOUD_STORAGE_ACCOUNT', 'SOMEWHERE');

    my $provider = publiccloud::azure->new();

    my $res = $provider->get_blob_uri('SOMETHING.vhdfixed.xz');
    is $res, 'https://SOMEWHERE.blob.core.windows.net/sle-images/SOMETHING.vhd', "The image uri is properly composed";

    _unset(qw/PUBLIC_CLOUD_AZURE_SKU PUBLIC_CLOUD_STORAGE_ACCOUNT/);
};

subtest '[generate_basename]' => sub {
    set_var('DISTRI', 'AAA');
    set_var('VERSION', 'BBB');
    set_var('FLAVOR', 'CCC');
    set_var('ARCH', 'x86_64');

    my $provider = publiccloud::azure->new();

    set_var('PUBLIC_CLOUD', 1);
    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');

    my $res = $provider->generate_basename();
    is $res, 'AAA-BBB-CCC-x64';

    set_var('PUBLIC_CLOUD_ARCH', 'ZZZ');

    $res = $provider->generate_basename();
    is $res, 'AAA-BBB-CCC-Arm64';

    set_var('PUBLIC_CLOUD_PROVIDER', undef);

    $res = $provider->generate_basename();
    is $res, 'AAA-BBB-CCC-x86_64';

    _unset(qw/PUBLIC_CLOUD_ARCH PUBLIC_CLOUD DISTRI VERSION FLAVOR ARCH/);
};

subtest '[generate_azure_image_definition]' => sub {
    set_var('DISTRI', 'AAA');
    set_var('VERSION', 'BBB');
    set_var('FLAVOR', 'CCC');
    set_var('ARCH', 'x86_64');
    set_var('PUBLIC_CLOUD', 1);
    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    set_var('PUBLIC_CLOUD_AZURE_SKU', 'gen1');

    my $provider = publiccloud::azure->new();

    my $res = $provider->generate_azure_image_definition();
    is $res, 'AAA-BBB-CCC-X64-GEN1';

    set_var('PUBLIC_CLOUD_AZURE_SKU', undef);

    $res = $provider->generate_azure_image_definition();
    is $res, 'AAA-BBB-CCC-X64-GEN2';

    set_var('PUBLIC_CLOUD_AZURE_IMAGE_DEFINITION', 'ABC');

    $res = $provider->generate_azure_image_definition();
    is $res, 'ABC', 'PUBLIC_CLOUD_AZURE_IMAGE_DEFINITION can be used to overwrite the full name';

    set_var('PUBLIC_CLOUD', undef);
    set_var('PUBLIC_CLOUD_PROVIDER', undef);
    set_var('PUBLIC_CLOUD_AZURE_IMAGE_DEFINITION', undef);
    set_var('DISTRI', undef);
    set_var('VERSION', undef);
    set_var('FLAVOR', undef);
    set_var('ARCH', undef);
};

subtest '[az_sku]' => sub {
    set_var('PUBLIC_CLOUD_AZURE_SKU', undef);

    my $provider = publiccloud::azure->new();

    my $res = $provider->az_sku();
    is $res, "gen2";

    $res = $provider->az_sku("");
    is $res, "";

    $res = $provider->az_sku(0);
    is $res, '0';

    $res = $provider->az_sku("ALPHA");
    is $res, 'ALPHA';

    set_var('PUBLIC_CLOUD_AZURE_SKU', 'GEN1');

    $res = $provider->az_sku();
    is $res, "GEN1";

    $res = $provider->az_sku("");
    is $res, 'GEN1';

    $res = $provider->az_sku("BETA");
    is $res, 'GEN1';

    set_var('PUBLIC_CLOUD_AZURE_SKU', undef);
};

subtest '[az_arch]' => sub {
    set_var('PUBLIC_CLOUD_ARCH', undef);
    set_var('ARCH', 'x86_64');

    my $provider = publiccloud::azure->new();

    my $res = $provider->az_arch();
    is $res, 'x64';

    set_var('PUBLIC_CLOUD_ARCH', 'x86_64');
    set_var('ARCH', 'ZZZZ');

    $res = $provider->az_arch();
    is $res, 'x64';

    set_var('PUBLIC_CLOUD_ARCH', 'ARM');

    $res = $provider->az_arch();
    is $res, 'Arm64';

    set_var('PUBLIC_CLOUD_ARCH', undef);
    set_var('ARCH', undef);
};

subtest '[generate_img_version]' => sub {
    set_var('PUBLIC_CLOUD_BUILD', '1.23');
    set_var('PUBLIC_CLOUD_BUILD_KIWI', '4.56');

    my $provider = publiccloud::azure->new();

    my $res = $provider->generate_img_version();
    is $res, '1.23.456';

    set_var('PUBLIC_CLOUD_BUILD', undef);
    set_var('PUBLIC_CLOUD_BUILD_KIWI', undef);
};

subtest '[find_img] resource group does not exist' => sub {
    my $provider_azure_mock = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $provider_azure_mock->redefine(resource_group_exist => sub { return undef; });

    my $provider = publiccloud::azure->new();

    my $res = $provider->find_img('SOMETHING');
    is $res, undef;
};

subtest '[find_img] wrong image name' => sub {
    my $provider_azure_mock = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $provider_azure_mock->redefine(resource_group_exist => sub { return 1; });
    $provider_azure_mock->redefine(img_blob_exists => sub { return 1; });
    $provider_azure_mock->redefine(get_image_version => sub { return '/something/to/test.1.2.3'; });

    my $provider = publiccloud::azure->new();

    my $res;
    eval { $res = $provider->find_img('') };
    is $res, undef, 'The image name is not valid.';
};

subtest '[find_img] blob not found' => sub {
    my $provider_azure_mock = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $provider_azure_mock->redefine(resource_group_exist => sub { return 1; });
    $provider_azure_mock->redefine(img_blob_exists => sub { return 0; });
    $provider_azure_mock->redefine(get_image_version => sub { return '/something/to/test.1.2.3'; });

    my $provider = publiccloud::azure->new();

    my $res = $provider->find_img('SOMETHING.vhd');
    is $res, undef, 'The blob has not been found.'; };

subtest '[find_img] - image version not found' => sub {
    my $provider_azure_mock = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $provider_azure_mock->redefine(resource_group_exist => sub { return 1; });
    $provider_azure_mock->redefine(img_blob_exists => sub { return 1; });
    $provider_azure_mock->redefine(get_image_version => sub { return 0; });

    my $provider = publiccloud::azure->new();

    my $res = $provider->find_img('SOMETHING.vhd');
    is $res, 0, 'The image version has not been found.';
};

# --- publiccloud::azure pure functions ----------------------------------------

subtest '[decode_azure_json] strips color codes and decodes' => sub {
    my $colored = "\e[32m{\"name\": \"foo\", \"n\": 7}\e[0m";
    my $obj = publiccloud::azure::decode_azure_json($colored);
    is(ref $obj, 'HASH', 'returns decoded hashref');
    is($obj->{name}, 'foo', 'string value decoded after colorstrip');
    is($obj->{n}, 7, 'numeric value decoded');
};

subtest '[parse_instance_id] azure resource id parsing' => sub {
    my $provider = publiccloud::azure->new();

    my $id = '/subscriptions/SUB-123/resourceGroups/RG-456/providers/Microsoft.Compute/virtualMachines/my-vm';
    my $inst = Test::MockObject->new;
    $inst->mock(instance_id => sub { $id });
    my $res = $provider->parse_instance_id($inst);
    is($res->{subscription}, 'SUB-123', 'subscription parsed');
    is($res->{resource_group}, 'RG-456', 'resource_group parsed');
    is($res->{vm_name}, 'my-vm', 'vm_name parsed');

    my $bad = Test::MockObject->new;
    $bad->mock(instance_id => sub { 'i-0123456789abcdef0' });
    is($provider->parse_instance_id($bad), undef, 'non-azure id returns undef');
};

subtest '[generate_image_tags] tag composition' => sub {
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $azure->redefine(get_current_job_id => sub { 4242 });
    set_var('OPENQA_URL', 'https://openqa.example.com/');
    set_var('PUBLIC_CLOUD_KEEP_IMG', undef);

    my $tags = publiccloud::azure::generate_image_tags();
    like($tags, qr{openqa_created_by=openqa\.example\.com/t4242}, 'created_by tag composed and url trimmed');
    like($tags, qr{openqa_var_job_id=4242}, 'job id tag present');
    unlike($tags, qr{pcw_ignore}, 'no pcw_ignore tag without KEEP_IMG');

    set_var('PUBLIC_CLOUD_KEEP_IMG', '1');
    my $tags2 = publiccloud::azure::generate_image_tags();
    like($tags2, qr{pcw_ignore=1}, 'pcw_ignore tag added when KEEP_IMG=1');

    _unset(qw/OPENQA_URL OPENQA_HOSTNAME PUBLIC_CLOUD_KEEP_IMG/);
};

subtest '[get_image_definition] finds matching definition' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $azure->redefine(generate_azure_image_definition => sub { 'MY-DEF' });
    $azure->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)); });

    $azure->redefine(script_output => sub { '[{"name":"OTHER"},{"name":"MY-DEF"}]' });
    is($provider->get_image_definition('rg', 'gal'), 'MY-DEF', 'returns matching definition name');

    $azure->redefine(script_output => sub { '[{"name":"OTHER"}]' });
    is($provider->get_image_definition('rg', 'gal'), undef, 'undef when no match');

    $azure->redefine(script_output => sub { '' });
    is($provider->get_image_definition('rg', 'gal'), undef, 'undef on empty output');
};

# --- publiccloud::azure mockable instance methods -----------------------------

subtest '[get_state_from_instance] parses PowerState' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $azure->redefine(script_output => sub { '{"code":"PowerState/running","displayStatus":"VM running"}' });

    my $inst = Test::MockObject->new;
    $inst->mock(instance_id => sub { '/subscriptions/x/resourceGroups/y/providers/Microsoft.Compute/virtualMachines/z' });
    is($provider->get_state_from_instance($inst), 'running', 'extracts state after PowerState/');

    $azure->redefine(script_output => sub { '{"code":"ProvisioningState/succeeded"}' });
    throws_ok { $provider->get_state_from_instance($inst) }
    qr/Expect PowerState/, 'dies when not a PowerState code';
};

subtest '[query_metadata] returns metadata server data' => sub {
    my $provider = publiccloud::azure->new();
    my $inst = Test::MockObject->new;
    my @calls;
    $inst->mock(ssh_script_output => sub { my ($s, $c) = @_; push @calls, $c; return '10.1.2.3' });

    my $data = $provider->query_metadata($inst, ifNum => 0, addrCount => 0);
    note("\n  -->  " . join("\n  -->  ", @calls));
    is($data, '10.1.2.3', 'returns metadata payload');
    ok((any { /169\.254\.169\.254/ } @calls), 'queries the cloud metadata IP');
    ok((any { m{network/interface/0/ipv4/ipAddress/0/privateIpAddress} } @calls), 'composes metadata path');

    $inst->mock(ssh_script_output => sub { '' });
    throws_ok { $provider->query_metadata($inst, ifNum => 0, addrCount => 0) }
    qr/Failed to get interface IPs/, 'dies on empty metadata response';
};

subtest '[start_instance] starts a stopped instance' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    my @asr;
    $azure->redefine(assert_script_run => sub { push @asr, $_[0]; return 0 });
    $azure->redefine(get_state_from_instance => sub { 'stopped' });
    $azure->redefine(get_public_ip => sub { '203.0.113.9' });

    my $newip;
    my $inst = Test::MockObject->new;
    $inst->mock(instance_id => sub { 'vm-id' });
    $inst->mock(resource_group => sub { 'rg' });
    $inst->mock(public_ip => sub { $newip = $_[1] if @_ > 1; return $newip });

    $provider->start_instance($inst);
    note("\n  -->  " . join("\n  -->  ", @asr));
    ok((any { /az vm start --ids 'vm-id'/ } @asr), 'issues az vm start');
    is($newip, '203.0.113.9', 'updates instance public_ip after start');

    $azure->redefine(get_state_from_instance => sub { 'running' });
    throws_ok { $provider->start_instance($inst) }
    qr/start a running instance/, 'refuses to start a running instance';
};

subtest '[stop_instance] stops a running instance' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    my @asr;
    $azure->redefine(assert_script_run => sub { push @asr, $_[0]; return 0 });
    $azure->redefine(get_public_ip => sub { '203.0.113.9' });
    # first call: running, second: stopped (loop exits)
    my @states = ('running', 'stopped');
    $azure->redefine(get_state_from_instance => sub { shift @states // 'stopped' });

    my $inst = Test::MockObject->new;
    $inst->mock(instance_id => sub { 'vm-id' });
    $inst->mock(resource_group => sub { 'rg' });
    $inst->mock(public_ip => sub { '203.0.113.9' });

    $provider->stop_instance($inst);
    note("\n  -->  " . join("\n  -->  ", @asr));
    ok((any { /az vm stop --ids 'vm-id'/ } @asr), 'issues az vm stop');
};

subtest '[stop_instance] dies on outdated instance object' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $azure->redefine(get_public_ip => sub { '203.0.113.9' });

    my $inst = Test::MockObject->new;
    $inst->mock(instance_id => sub { 'vm-id' });
    $inst->mock(resource_group => sub { 'rg' });
    $inst->mock(public_ip => sub { '198.51.100.1' });    # mismatch

    throws_ok { $provider->stop_instance($inst) }
    qr/Outdated instance object/, 'dies when cached IP differs from live IP';
};

subtest '[resource_group_exist] boolean from az output' => sub {
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);

    $azure->redefine(script_output_retry => sub { '{"name":"openqa-upload"}' });
    is($provider->resource_group_exist(), 1, 'non-empty output => exists');

    $azure->redefine(script_output_retry => sub { '[]' });
    is($provider->resource_group_exist(), 0, 'empty array output => not exists');
};

subtest '[create_image_version] target regions' => sub {
    my $provider = publiccloud::azure->new(provider_client => Test::MockObject->new->set_always(region => 'northeurope')->set_always(subscription => 'sub'));
    my @cmds;
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    $azure->redefine(get_image_definition => sub { 'def' });
    $azure->redefine(get_blob_uri => sub { 'https://blob' });
    $azure->redefine(generate_img_version => sub { '1.0.0' });
    $azure->redefine(generate_image_tags => sub { '' });
    $azure->redefine(assert_script_run => sub { push @cmds, shift });

    $provider->create_image_version('img.vhd');
    like($cmds[-1], qr/--target-regions northeurope westeurope --location westeurope/, 'job region and storage region');

    set_var('PUBLIC_CLOUD_ALTERNATE_REGIONS', 'westeurope, southeastasia');
    $provider->create_image_version('img.vhd');
    like($cmds[-1], qr/--target-regions northeurope westeurope southeastasia --location/, 'alternate regions are added without duplicates');
    _unset('PUBLIC_CLOUD_ALTERNATE_REGIONS');
};

subtest '[on_terraform_apply_timeout] deletes the resource group of the failed deployment' => sub {
    my @cmds;
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    my $pc = Test::MockModule->new('publiccloud::provider', no_auto => 1);
    $azure->redefine(script_run => sub { push @cmds, shift; return 0 });
    $pc->redefine(get_terraform_output => sub { 'openqa-suse-de-abc' });

    $provider->on_terraform_apply_timeout();

    is_deeply(\@cmds, ['timeout 600 az group delete --yes --name openqa-suse-de-abc'], 'deletes the group and waits for the deletion');
};

subtest '[on_terraform_apply_timeout] respects PUBLIC_CLOUD_NO_CLEANUP' => sub {
    my @cmds;
    set_var('PUBLIC_CLOUD_NO_CLEANUP', 1);
    my $provider = publiccloud::azure->new();
    my $azure = Test::MockModule->new('publiccloud::azure', no_auto => 1);
    my $pc = Test::MockModule->new('publiccloud::provider', no_auto => 1);
    $azure->redefine(script_run => sub { push @cmds, shift; return 0 });
    $pc->redefine(get_terraform_output => sub { 'openqa-suse-de-abc' });

    $provider->on_terraform_apply_timeout();

    is(scalar(@cmds), 0, 'nothing is deleted');
    _unset('PUBLIC_CLOUD_NO_CLEANUP');
};

done_testing;
