# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
# Maintainer: QE-SAP <qe-sap@suse.de>
# Summary: Library wrapper around some az cli commands.

package sles4sap::azure_cli;
use Mojo::Base -signatures;
use Carp qw(croak);
use Exporter qw(import);
use Mojo::JSON qw(decode_json);
use Regexp::Common qw(net);
use NetAddr::IP;
use testapi;
use utils qw(write_sut_file);


=head1 SYNOPSIS

Library to compose and run Azure cli commands
=cut

our @EXPORT = qw(
  az_version
  az_group_create
  az_group_name_get
  az_group_delete
  az_group_exists
  az_network_vnet_create
  az_network_vnet_get
  az_network_vnet_show
  az_network_vnet_subnet_update
  az_network_nsg_create
  az_network_nsg_rule_create
  az_network_publicip_create
  az_network_publicip_get
  az_network_nat_gateway_create
  az_network_lb_create
  az_network_lb_probe_create
  az_network_lb_rule_create
  az_vm_as_create
  az_vm_as_list
  az_vm_as_show
  az_img_from_vhd_create
  az_vm_create
  az_vm_list
  az_vm_instance_view_get
  az_vm_openport
  az_vm_wait_cloudinit
  az_vm_wait_running
  az_vm_diagnostic_log_enable
  az_vm_diagnostic_log_get
  az_vm_identity_assign
  az_nic_create
  az_nic_get_id
  az_nic_name_get
  az_nic_list
  az_ipconfig_name_get
  az_ipconfig_update
  az_ipconfig_delete
  az_ipconfig_pool_add
  az_storage_account_create
  az_storage_blob_delete
  az_storage_blob_list
  az_storage_blob_upload
  az_storage_blob_update
  az_storage_blob_lease_acquire
  az_network_peering_create
  az_network_peering_list
  az_network_peering_delete
  az_network_peering_exists
  az_disk_create
  az_resource_delete
  az_resource_list
  az_resource_tag
  az_validate_uuid_pattern
  az_keyvault_list
  az_keyvault_secret_list
  az_keyvault_secret_show
  az_network_dns_zone_create
  az_network_dns_zone_list
  az_network_dns_zone_delete
  az_network_dns_zones_cleanup
  az_network_dns_add_record
  az_network_dns_link_create
  az_network_dns_link_delete
  az_network_dns_link_list
  az_network_dns_links_cleanup
  az_role_definition_list
  az_graph_query
  az_account_get_subscription_id
  az_role_assignment_create
);

=head2 az

    az(az_args => 'group list' [, query => '[].name']);

Executes az cli command specified. Commands are executed with `-o json`
Returns perl data structure containing return code, command output, errors.

Example:
{
    rc => '0',
    output => ['group_name_a', 'group_name_b'],
    error => ''
}

=over

=item B<az_args> - Specify arguments passed to `az cli`

=item B<query> - specify `--query`

=item B<quiet> - pass B<quiet> to azure cli commands

=item B<timeout> - override default bmwqemu timeout for `az cli` command. Ignored when using B<soft_timeout>

=item B<soft_timeout> - optional, stop the `az cli` command on the SUT after this time (scaled)
                        using the `timeout` command. It replaces B<timeout>. If the command is stopped,
                        the rc is 124 (or 137 for SIGKILL): the caller decides what to do.
                        Use this option carefully, especially for commands that change cloud resources
                        (create, update, delete): the request can already be sent to Azure when
                        the command is stopped, so the resource state is not known.

=item B<failok> - Ignore error messages and return result. Default: False

=back
=cut

sub az(%args) {
    # azure cli needs sometimes even 50s to start the container (bsc#1271390)
    # 2min should be enough for an average azure cli command to finish
    $args{timeout} //= 120;
    croak 'Command `az` is not needed in $args{az_args}'
      if $args{az_args} =~ /az /;
    croak 'Missing mandatory argument: <az_args>' unless $args{az_args};
    croak 'Jmespath query "--query" must be specified using $args{query}'
      if $args{az_args} =~ /--query/;
    croak 'Argument "--only-show-errors" is used by default and not needed.'
      if $args{az_args} =~ /--only-show-errors/;
    croak 'Argument "--output" is not supported.'
      if $args{az_args} =~ /--output/;

    my %result;
    # Create unique temporary files (inside /tmp by default)
    my $err_file = script_output('mktemp --suffix _az.err', quiet => '1');
    my $out_file = script_output('mktemp --suffix _az.json', quiet => '1');

    my @az_cmd = ('az', $args{az_args});
    if ($args{soft_timeout}) {
        unshift @az_cmd, 'timeout -k 10', bmwqemu::scale_timeout($args{soft_timeout});
        # Extra time for the shell to report the exit code after SIGKILL
        $args{timeout} = $args{soft_timeout} + 20;
    }
    push @az_cmd, '--only-show-errors' unless $args{az_args} =~ /--debug/;
    push @az_cmd, "--query \"$args{query}\"" if $args{query};
    push @az_cmd, '--output json';
    # Remove lines which should not be considered as error.
    my $grep_filter = 'FutureWarning|self.|Launching flake';
    # This should be at the end of whole command !
    push @az_cmd, "> $out_file 2> >(grep -Ev \"$grep_filter\" |tee $err_file >&2)";

    $result{rc} = script_run(join(' ', @az_cmd),
        quiet => $args{quiet}, timeout => $args{timeout});
    my $out = script_output("cat $out_file", quiet => $args{quiet});
    if (defined $out && $out =~ /\S/) {
        $result{output} = decode_json($out);
    } else {
        $result{output} = {};
    }
    $result{error} = script_output("cat $err_file",
        quiet => $args{quiet});

    die "AZ CLI returned non zero value:$result{rc} error:$result{error}" if ($result{rc} && !$args{failok});

    # Delete unique temporary files
    assert_script_run("rm $err_file $out_file", quiet => '1');
    return \%result;
}

=head2 _az_validate_tags

    _az_validate_tags(tags => 'name1=value1 name2=value2' [, max_tags => 15, max_name_length => 128, strict_name => 1]);

Private function. Validate a string of tags before it goes into the C<--tags> argument of an az cli command.
The tags string is put in the shell command without quotes,
so the function only accepts characters that the shell does not interpret.
The function dies at the first rule that the tags do not obey. Rules:

=over

=item * Tags are separated by the space character only. Other whitespace (newline, tab) is not permitted.

=item * The format of each tag is C<name=value>. The value can be empty.
        A value cannot contain spaces: the format cannot show where such a value stops.

=item * Maximum B<max_tags> tags.

=item * The name cannot be empty and it is maximum B<max_name_length> characters.

=item * The name cannot contain C<< < > % & \ ? / >>.

=item * The name contains only C<A-Z a-z 0-9 _ . : ->.

=item * The name cannot start with C<->. This prevents an injection of az cli options, like C<--something>.

=item * Two names cannot be equal, also with different case. Names are case-insensitive in Azure.

=item * The value is maximum 256 characters.

=item * The value contains only C<A-Z a-z 0-9 _ . : @ + , / ->.

=back

Tags are plain text in Azure. Do not put secrets in tags.

=over

=item B<tags> - string of space separated name=value tags

=item B<max_tags> - maximum number of tags. Default 50. Use 15 for resources that support only 15 tags,
                     like Azure DNS zones.

=item B<max_name_length> - maximum length of a tag name. Default 512. Use 128 for storage accounts.

=item B<strict_name> - if true, the name must start with a letter and contain only letters, digits and C<_>.
                        Use it for resources with stricter rules, like Azure DNS zones.

=back
=cut

sub _az_validate_tags(%args) {
    croak('Argument < tags > missing') unless $args{tags};
    $args{max_tags} //= 50;
    $args{max_name_length} //= 512;
    my $tags = $args{tags};

    croak "Invalid tags '$tags': the space character is only permitted as separator" if $tags =~ /[^\S ]/;
    my @pairs = split(' ', $tags);
    croak "Invalid tags: no tag in '$tags'" unless @pairs;
    croak 'Invalid tags: ' . scalar(@pairs) . " tags, maximum is $args{max_tags}" if @pairs > $args{max_tags};

    my %names;
    foreach my $pair (@pairs) {
        croak "Invalid tags: '$pair' is not in the format name=value" unless $pair =~ /^([^=]*)=(.*)$/;
        my ($name, $value) = ($1, $2);
        croak "Invalid tags: empty name in '$pair'" unless length($name);
        croak "Invalid tags: name '$name' is longer than $args{max_name_length} characters"
          if length($name) > $args{max_name_length};
        croak "Invalid tags: name '$name' contains one of < > % & \\ ? /" if $name =~ m{[<>%&\\?/]};
        croak "Invalid tags: name '$name' contains characters that are not in [A-Za-z0-9_.:-]"
          unless $name =~ /^[A-Za-z0-9_.:-]+$/;
        croak "Invalid tags: name '$name' starts with -" if $name =~ /^-/;
        croak "Invalid tags: name '$name' must start with a letter and contain only [A-Za-z0-9_]"
          if $args{strict_name} && $name !~ /^[A-Za-z][A-Za-z0-9_]*$/;
        croak "Invalid tags: name '$name' is used more than one time (names are case-insensitive)"
          if $names{lc($name)}++;
        croak "Invalid tags: value of '$name' is longer than 256 characters" if length($value) > 256;
        croak "Invalid tags: value of '$name' contains characters that are not in [A-Za-z0-9_.:\@+,/-]"
          unless $value =~ m{^[A-Za-z0-9_.:\@+,/-]*$};
    }
    return;
}

=head2 az_version

    az_version();

Print the version of the az cli available on system
=cut

sub az_version {
    assert_script_run('az --version');
}

=head2 az_group_create

    az_group_create(
        name => 'openqa-rg',
        region => 'westeurope');

Create an Azure resource group in a specific region

=over

=item B<name> - full name of the resource group

=item B<region> - Azure region where to create the resource group

=item B<tags> - optional string of space separated tags to apply to the Azure resources

=back
=cut

sub az_group_create(%args) {
    foreach (qw(name region)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};
    # Create a resource group to contain all deployed resources
    my $az_cmd = join(' ', 'az group create',
        '--name', $args{name},
        '--location', $args{region});
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_group_name_get

    my $ret = az_group_name_get();

Get the name of all existing Resource Group in the current subscription.
The output is a reference to an array of strings.
For example: output => ["ip2t123",  "ip2t456"];

=over

=item B<query> - Modify output filter using jmespath query. Default: '[].name'

=back
=cut

sub az_group_name_get(%args) {
    $args{query} //= '[].name';
    my $az_out = az(az_args => 'group list', query => $args{query});
    return $az_out->{output};
}

=head2 az_group_delete

    az_group_delete( name => 'openqa-rg' );

Delete a resource group with a specific name.
Returns structure passed by C<az()>. Failure is handled by the caller.

=over

=item B<name> - full name of the resource group

=item B<timeout> - timeout, default inherited by az()

=back
=cut

sub az_group_delete(%args) {
    croak('Argument < name > missing') unless $args{name};
    return az(
        az_args => join(' ', 'group delete', '--name', $args{name}, '-y'),
        timeout => $args{timeout},
        failok => 1);
}

=head2 az_group_exists

    az_group_exists(name => 'resource group name' [, quiet=>'pssst!']);

Returns non-empty value if resource group exists, otherwise B<undef>

=over

=item B<name> Resource group name

=item B<quiet> Turn off script_output verbosity if defined

=back
=cut

sub az_group_exists(%args) {
    croak('Argument < name > missing') unless $args{name};
    my $out = az(az_args => "group exists --resource-group $args{name}",
        quiet => $args{quiet});
    die "Command failed.\nCommand didn't return a boolean value: $out->{output}"
      unless JSON::PP::is_bool($out->{output});
    return $out->{output};
}

=head2 az_network_vnet_create

    az_network_vnet_create(
        resource_group => 'openqa-rg',
        region => 'westeurope',
        vnet => 'openqa-vnet',
        snet => 'openqa-subnet',
        address_prefixes => '10.0.1.0/16',
        subnet_prefixes => '10.0.1.0/24')

Create a virtual network

=over

=item B<resource_group> - existing resource group where to create the network

=item B<region> - Azure region where to create the VNET

=item B<vnet> - name of the virtual network

=item B<snet> - name of the subnet

=item B<address_prefixes> - virtual network ip address space. Default 192.168.0.0/16

=item B<subnet_prefixes> - subnet ip address space. Default 192.168.0.0/24

=item B<tags> - optional string of space separated tags to apply to the virtual network

=back
=cut

sub az_network_vnet_create(%args) {
    foreach (qw(resource_group region vnet)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};
    # Only set default value for ranges if the caller
    # require to also create the subnet
    if ($args{snet}) {
        $args{address_prefixes} //= '192.168.0.0/32';
        $args{subnet_prefixes} //= '192.168.0.0/32';
    }

    # Validate and eventually fix the ranges
    my %ranges;
    foreach (qw(address_prefixes subnet_prefixes)) {
        if ($args{$_}) {
            $ranges{$_} = NetAddr::IP->new($args{$_}) or croak "Invalid IP range $args{$_} in $_";
        }
    }

    my @az_cmd_list = ('az network vnet create');
    push @az_cmd_list, '--resource-group', $args{resource_group};
    push @az_cmd_list, '--location', $args{region};
    push @az_cmd_list, '--name', $args{vnet};
    if ($args{address_prefixes}) {
        push @az_cmd_list, '--address-prefixes', $ranges{address_prefixes};
    }
    if ($args{snet}) {
        push @az_cmd_list, '--subnet-name', $args{snet};
        push @az_cmd_list, '--subnet-prefixes', $ranges{subnet_prefixes};
    }
    push @az_cmd_list, '--tags', $args{tags} if $args{tags};

    assert_script_run(join(' ', @az_cmd_list));
}

=head2 az_network_vnet_subnet_update

    az_network_vnet_subnet_update(
        resource_group => 'openqa-rg',
        vnet => 'openqa-vnet',
        snet => 'openqa-subnet',
        nat_gateway => 'openqa-nat')

Update a Subnet

=over

=item B<resource_group> - existing resource group where to create the network

=item B<vnet> - name of the virtual network

=item B<snet> - name of the subnet

=item B<nat_gateway> - optional argument, if provided the update is about
                       associating a Subnet th a NAT gateway

=back
=cut

sub az_network_vnet_subnet_update(%args) {
    foreach (qw(resource_group snet vnet)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my @az_cmd_list = ('az network vnet subnet update');
    push @az_cmd_list, '--resource-group', $args{resource_group};
    push @az_cmd_list, '--vnet-name', $args{vnet};
    push @az_cmd_list, '--name', $args{snet};

    # at the moment nat_gateway is optional,
    # so without this argument the command is
    # executed anyway, but probably it will not do so much.
    if ($args{nat_gateway}) {
        push @az_cmd_list, '--nat-gateway', $args{nat_gateway};
    }
    assert_script_run(join(' ', @az_cmd_list));
}

=head3 az_network_vnet_get

    my $res = az_network_vnet_get(resource_group => 'openqa-rg')

Return the output of az network vnet list as an object.
Take care that this command is always calling the az cli with --json
and returns the decoded object. But the format of the object can change
accordingly to the provided value of --query. It is also possible that
some query result in the function to die on decode_json.

=over

=item B<resource_group> - resource group name to query

=item B<query> - valid jmespath https://jmespath.org/

=back
=cut

sub az_network_vnet_get(%args) {
    croak('Argument < resource_group > missing') unless $args{resource_group};
    $args{query} //= '[].name';

    my $az_args = "network vnet list -g $args{resource_group}";
    my $az_out = az(az_args => $az_args, query => $args{query});
    return $az_out->{output};
}

=head2 az_network_nsg_create

    az_network_nsg_create(
        resource_group => 'openqa-rg',
        name => 'openqa-nsg')

Create a network security group

=over

=item B<resource_group> - existing resource group where to create the NSG

=item B<name> - security group name

=item B<tags> - optional string of space separated tags to apply to the NSG

=back
=cut

sub az_network_nsg_create(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my $az_cmd = join(' ', 'az network nsg create',
        '--resource-group', $args{resource_group},
        '--name', $args{name});
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_network_nsg_rule_create

    az_network_nsg_rule_create(
        resource_group => 'openqa-rg',
        nsg => 'openqa-nsg',
        name => 'openqa-nsg-rule-ssh',
        port => 22)

Create a very specific type of inbound rule for an existing network security group
Just few parameters are configurable here, like the port number

=over

=item B<resource_group> - existing resource group where to create the NSG rule

=item B<nsg> - existing security group name

=item B<name> - security rule name

=item B<port> - allowed port

=back
=cut

sub az_network_nsg_rule_create(%args) {
    foreach (qw(resource_group nsg name port)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az network nsg rule create',
        '--resource-group', $args{resource_group},
        '--nsg-name', $args{nsg},
        '--name', $args{name},
        "--protocol '*'",
        '--direction inbound',
        "--source-address-prefix '*'",
        "--source-port-range '*'",
        "--destination-address-prefix '*'",
        '--destination-port-range', $args{port},
        '--access allow',
        '--priority 200');
    assert_script_run($az_cmd);
}

=head2 az_network_publicip_create

    az_network_publicip_create(
        resource_group => 'openqa-rg',
        name => 'openqa-pip',
        zone => '1 2 3')

Create an IPv4 public IP resource

=over

=item B<resource_group> - existing resource group where to create the PubIP

=item B<name> - public IP resource name

=item B<sku> - default Standard

=item B<allocation_method> - optionally add --allocation-method

=item B<zone> - optionally add --zone

=item B<tags> - optional string of space separated tags to apply to the PubIP

=back
=cut

sub az_network_publicip_create(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};
    $args{sku} //= 'Standard';
    my $alloc_cmd = $args{allocation_method} ? '--allocation-method ' . $args{allocation_method} : '';
    my $zone_cmd = $args{zone} ? '--zone ' . $args{zone} : '';
    my $az_cmd = join(' ', 'az network public-ip create',
        '--resource-group', $args{resource_group},
        '--name', $args{name},
        '--version IPv4',
        '--sku', $args{sku},
        $alloc_cmd,
        $zone_cmd);
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_network_publicip_get

    az_network_publicip_get(
        resource_group => 'openqa-rg',
        name => 'openqa-pip')

Return an IPv4 public IP address from its name or undef on failure.
The command is tried up to 3 times, waiting 10s and then 20s between the attempts.
A missing resource is not retried.

=over

=item B<resource_group> - existing resource group including the PubIP

=item B<name> - existing public IP resource name

=item B<timeout> - optional command timeout in seconds

=item B<soft_timeout> - optional, see B<soft_timeout> in C<az()>

=back
=cut

sub az_network_publicip_get(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    my $retry = 3;
    my $az_args = join(' ', 'network public-ip show',
        '--resource-group', $args{resource_group},
        '--name', $args{name});
    my %cmd_args = (
        az_args => $az_args,
        query => 'ipAddress',
        failok => 1,
    );
    $cmd_args{timeout} = $args{timeout} if defined $args{timeout};
    $cmd_args{soft_timeout} = $args{soft_timeout} if defined $args{soft_timeout};
    for my $attempt (1 .. $retry) {
        my $res = az(%cmd_args);
        # script_run returns undef rc when the SUT script times out
        my $completed = defined $res->{rc};
        my $succeeded = $completed && $res->{rc} == 0;
        # The query 'ipAddress' returns a scalar string; a ref means the query matched nothing
        my $is_ip = $succeeded && !ref($res->{output}) && $res->{output} =~ /\S/;
        return $res->{output} if $is_ip;
        # Resource or resource group gone: not transient, stop retrying
        last if ($res->{error} // '') =~ /ResourceNotFound|ResourceGroupNotFound/;
        last if $attempt >= $retry;
        my $delay = 10 * $attempt;
        record_info('PubIP retry', "Attempt $attempt/$retry to get public IP $args{name} failed with rc:"
              . ($res->{rc} // 'undef') . "\n" . ($res->{error} // '') . "\nRetrying in ${delay}s");
        sleep $delay;
    }
    return undef;
}

=head2 az_network_nat_gateway_create

    az_network_nat_gateway_create(
        resource_group => 'openqa-rg',
        region => 'westeurope',
        name => 'openqa-nat-gateway',
        public_ip => 'openqa-pubip')

Create a NAT Gateway

=over

=item B<resource_group> - existing resource group where to create the NAT Gateway

=item B<region> - Azure region where to create the NAT Gateway

=item B<name> - NAT Gateway resource name

=item B<public_ip> - add to the NAT Gateway a public IP

=item B<tags> - optional string of space separated tags to the NAT Gateway

=back
=cut

sub az_network_nat_gateway_create(%args) {
    foreach (qw(resource_group region name public_ip)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my $az_cmd = join(' ', 'az network nat gateway create',
        '--resource-group', $args{resource_group},
        '--location', $args{region},
        '--name', $args{name},
        '--public-ip-addresses', $args{public_ip},
        '--idle-timeout 10');
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_network_lb_create

    az_network_lb_create(
        resource_group => 'openqa-rg',
        name => 'openqa-lb',
        vnet => 'openqa-vnet',
        snet => 'openqa-subnet',
        backend => 'openqa-be',
        frontend_ip_name => 'openqa-feip',
        sku => 'Standard')

Create a load balancer entity.
LB is mostly "just" a "group" definition
to link back-end and front-end resources (usually an IP)

SKU Standard (and not Basic) is needed to get some Metrics

=over

=item B<resource_group> - existing resource group where to create lb

=item B<name> - load balancer name

=item B<vnet> - existing Virtual network name where to create LB in

=item B<snet> - existing Subnet network name where to create LB in

=item B<backend> - name to assign to created backend pool

=item B<frontend_ip_name> - name to assign to created frontend ip,
                            will be reused in "az network lb rule create"

=item B<sku> - default Basic

=item B<fip> - optionally add --private-ip-address

=item B<tags> - optional string of space separated tags to apply to the load balancer

=back
=cut

sub az_network_lb_create(%args) {
    foreach (qw(resource_group name vnet snet backend frontend_ip_name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    $args{sku} //= 'Basic';
    my $fip_cmd = '';
    if ($args{fip}) {
        croak "Not a valid ip addr: $args{fip}" unless grep /^$RE{net}{IPv4}$/, $args{fip};
        $fip_cmd = "--private-ip-address $args{fip}";
    }

    my $az_cmd = join(' ', 'az network lb create',
        '--resource-group', $args{resource_group},
        '-n', $args{name},
        '--sku', $args{sku},
        '--vnet-name', $args{vnet},
        '--subnet', $args{snet},
        '--backend-pool-name', $args{backend},
        '--frontend-ip-name', $args{frontend_ip_name},
        $fip_cmd);
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_network_lb_probe_create

    az_network_lb_probe_create(
        resource_group => 'openqa-rg',
        lb_name => 'openqa-lb',
        name => 'openqa-lb-hp',
        port => '4242',
        protocol => 'Udp',
        )

Create a load balancer health probe.

=over

=item B<resource_group> - existing resource group where to create lb probe

=item B<lb_name> - existing load balancer name

=item B<name> - name for the new health probe

=item B<port> - port number monitored by the health probe

=item B<protocol> - protocol for the health probe. Default Tcp

=back
=cut

sub az_network_lb_probe_create(%args) {
    foreach (qw(resource_group lb_name name port)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{protocol} //= 'Tcp';

    my $az_cmd = join(' ', 'az network lb probe create',
        '--resource-group', $args{resource_group},
        '--lb-name', $args{lb_name},
        '--name', $args{name},
        '--port', $args{port},
        '--protocol', $args{protocol},
        '--interval 5',
        '--probe-threshold 2');
    assert_script_run($az_cmd);
}

=head2 az_network_lb_rule_create

    az_network_lb_rule_create(
        resource_group => 'openqa-rg',
        lb_name => 'openqa-lb',
        hp_name => 'openqa-hb',
        frontend_ip => 'openqa-fe',
        backend => 'openqa-be',
        name => 'openqa-lb-rule',
        port => '80'
        )

Configure the load balancer behavior.

=over

=item B<resource_group> - existing resource group where to create lb rule

=item B<lb_name> - existing load balancer name

=item B<hp_name> - existing load balancer health probe name

=item B<frontend_ip> - existing load balancer front end IP name

=item B<backend> - existing load balancer back end pool name

=item B<name> - name for the new load balancer rule

=item B<port> - port mapped between the frontend and the backend. This poor Perl wrapper map them 1:1

=item B<protocol> - protocol for the load balancer rule. Default Tcp

=back
=cut

sub az_network_lb_rule_create(%args) {
    foreach (qw(resource_group lb_name hp_name frontend_ip backend name port)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{protocol} //= 'Tcp';

    my $az_cmd = join(' ', 'az network lb rule create',
        '--resource-group', $args{resource_group},
        '--lb-name', $args{lb_name},
        '--probe-name', $args{hp_name},
        '--name', $args{name},
        '--protocol', $args{protocol},
        '--frontend-ip-name', $args{frontend_ip}, '--frontend-port', $args{port},
        '--backend-pool-name', $args{backend}, '--backend-port', $args{port},
        # These two are from qe-sap-deployment
        #  - idle_timeout_in_minutes        = 30
        #  - enable_floating_ip             = "true"
        '--idle-timeout 30 --enable-floating-ip 1');
    assert_script_run($az_cmd);
}

=head2 az_vm_as_create

    az_vm_as_create(
        resource_group => 'openqa-rg',
        region => 'westeurope',
        name => 'openqa-as',
        fault_count => 2)

Create an availability set. Later on VM can be assigned to it.

=over

=item B<resource_group> - existing resource group where to create the availability set

=item B<region> - region where to create the availability set

=item B<name> - availability set name

=item B<fault_count> - value for --platform-fault-domain-count

=item B<tags> - optional string of space separated tags to apply to the availability set

=back
=cut

sub az_vm_as_create(%args) {
    foreach (qw(resource_group name region)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my $fc_cmd = $args{fault_count} ? "--platform-fault-domain-count $args{fault_count}" : '';

    my $az_cmd = join(' ', 'az vm availability-set create',
        '--resource-group', $args{resource_group},
        '-n', $args{name},
        '-l', $args{region},
        $fc_cmd);
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_vm_as_list

    az_vm_as_list(resource_group => 'openqa-rg');

List all availability set in a resource group.

=over

=item B<resource_group> - existing resource group where to create the availability set

=back
=cut

sub az_vm_as_list(%args) {
    croak('Argument < resource_group > missing') unless $args{resource_group};
    my $az_cmd = join(' ', 'az vm availability-set list',
        '--resource-group', $args{resource_group},
        '--query "[].{name:name}" -o tsv');
    return script_output($az_cmd);
}

=head2 az_vm_as_show

    az_vm_as_show(resource_group => 'openqa-rg', name => 'openqa-as');

Show all the details of an availability set. For the moment it only show and does not return anything.

=over

=item B<resource_group> - existing resource group where to create the availability set

=item B<name> - name of the availability set

=back
=cut

sub az_vm_as_show(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az vm availability-set show',
        '--resource-group', $args{resource_group},
        '--name', $args{name},
        '-o table');
    assert_script_run($az_cmd);

    # Debug code for TEAM-11039
    assert_script_run("az provider show --namespace Microsoft.Compute --query \"resourceTypes[?resourceType=='availabilitySets'].apiVersions\"");
}

=head2 az_img_from_vhd_create

    az_img_from_vhd_create(resource_group => $rg, name => $name, source => $uploaded_vhd_url);

Create an image out of a .vhd disk in Azure storage.

=over

=item B<resource_group> - existing resource group

=item B<name> - NAME of the created image

=item B<source> - URI of the vhd disk from which the image will be created

=item B<tags> - optional string of space separated tags to apply to the image

=back
=cut

sub az_img_from_vhd_create(%args) {
    foreach (qw(resource_group name source)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};
    my $az_cmd = join(' ', 'az image create',
        '--resource-group', $args{resource_group},
        '-n', $args{name},
        '--os-type', 'linux',
        '--source', $args{source});
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd, timeout => 600);
}

=head2 az_vm_create

    az_vm_create(
        resource_group => 'openqa-rg',
        region => 'westeurope',
        name => 'openqa-vm',
        image => 'SUSE:sles-sap-15-sp5:gen2:latest')

Create a virtual machine

=over

=item B<resource_group> - existing resource group where to create the VM

=item B<region> - optional region where to create the VM

=item B<name> - virtual machine name

=item B<image> - OS image name

=item B<attach_os_disk> - argument for --attach-os-disk

=item B<os_type> - OS type

=item B<vnet> - optional name of the Virtual Network where to place the VM

=item B<snet> - optional name of the SubNet where to connect the VM

=item B<size> - VM size, default Standard_B1s

=item B<availability_set> - optional inclusion in an availability set

=item B<username> - optional admin username

=item B<nsg> - optional inclusion in an network security group

=item B<nic> - optional add to the VM a NIC created separately with 'az network nic create'

=item B<public_ip> - optional add to the VM a public IP. Value like "" is a valid one and
                     is not the same as not including the argument at all.

=item B<custom_data> - optional provide a cloud-init script file

=item B<ssh_pubkey> - optional inclusion in an availability set,
          if missing the command is configured to generate one

=item B<security_type> - is used force a specific value for '--security-type'

=item B<timeout> - timeout of command execution, default 900

=item B<tags> - optional string of space separated tags to apply to the VM

=item B<debug> - if not zero add --debug

=back
=cut

sub az_vm_create(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    $args{timeout} //= 900;
    croak("At least one between argument < image > or < attach_os_disk > are needed") unless ($args{image} || $args{attach_os_disk});
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my @vm_create = ('vm create');
    push @vm_create, '--debug' if $args{debug};
    push @vm_create, '--resource-group', $args{resource_group};
    push @vm_create, '-n', $args{name};
    push @vm_create, '--image', $args{image} if $args{image};
    push @vm_create, '--attach-os-disk', $args{attach_os_disk} if $args{attach_os_disk};
    push @vm_create, '--public-ip-address';
    push @vm_create, $args{public_ip} ? $args{public_ip} : '""';
    $args{size} //= 'Standard_B1s';
    push @vm_create, '--size', $args{size};
    push @vm_create, '-l', $args{region} if $args{region};
    push @vm_create, '--availability-set', $args{availability_set} if $args{availability_set};
    push @vm_create, '--admin-username', $args{username} if $args{username};
    push @vm_create, '--nsg', $args{nsg} if $args{nsg};
    push @vm_create, '--custom-data', $args{custom_data} if $args{custom_data};
    push @vm_create, '--nics', $args{nic} if $args{nic};
    push @vm_create, '--vnet-name', $args{vnet} if $args{vnet};
    push @vm_create, '--subnet', $args{snet} if $args{snet};
    push @vm_create, '--security-type', $args{security_type} if $args{security_type};
    # Handle '--attach-os-disk' mutually exclusive with '--authentication-type' and '--generate-ssh-keys':
    # it reports 'ERROR: invalid usage for storage profile: attach existing managed OS disk:
    #   not applicable: --authentication-type, --generate-ssh-keys'.
    unless ($args{attach_os_disk}) {
        if ($args{ssh_pubkey}) {
            push @vm_create, '--ssh-key-values', $args{ssh_pubkey};
        } else {
            push @vm_create, '--authentication-type ssh --generate-ssh-keys';
        }
    }
    push @vm_create, '--os-type', $args{os_type} if $args{os_type};
    push @vm_create, '--tags', $args{tags} if $args{tags};

    my $az_out = az(az_args => join(' ', @vm_create), timeout => $args{timeout});
    return $az_out->{rc};
}

=head2 az_vm_list

    my $ret = az_vm_list(query => '[].name' [, resource_group => 'openqa-rg']);

Get the info from all existing VMs within a Resource Group, or within the current subscription
if B<resource_group> is not given.
Return a decoded json hash according to the provided jmespath query

=over

=item B<resource_group> - existing resource group where to search for VMs. Optional.

=item B<query> - valid jmespath https://jmespath.org/

=back
=cut

sub az_vm_list(%args) {
    $args{query} //= '[].name';

    my $az_args = 'vm list';
    $az_args .= " -g $args{resource_group}" if $args{resource_group};
    my $result = az(az_args => $az_args, query => $args{query});
    return $result->{output};
}


=head2 az_vm_instance_view_get

    my $res = az_vm_instance_view_get(
        resource_group => 'openqa-rg',
        name => 'openqa-vm'
        [, query => 'instanceView.statuses']);

Get some details of a specific VM

Json output of the az cli looks like:

[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
    "level": "Info",
    "message": null,
    "time": "2025-12-09T13:50:39.894595+00:00"
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM running",
    "level": "Info",
    "message": null,
    "time": null
  }
]

Return value of this function is an arrray like

[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM running",
  }
]


=over

=item B<resource_group> - existing resource group where to look for a specific VM

=item B<name> - name of an existing virtual machine

=item B<query> - optional, default is 'instanceView.statuses', valid jmespath https://jmespath.org/

=back
=cut

sub az_vm_instance_view_get(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{query} //= 'instanceView.statuses';
    my $az_cmd = join(' ',
        'az vm get-instance-view',
        '--name', $args{name},
        '--resource-group', $args{resource_group},
        '--query', $args{query},
        '-o json');
    my $data = decode_json(script_output($az_cmd));

    # Filter only few relevant keys
    my @rets = map {
        {
            code => $_->{code},
            displayStatus => $_->{displayStatus},
        }
    } @$data;
    return @rets;
}

=head2 az_vm_wait_running

    my $res = az_vm_wait_running(
        resource_group => 'openqa-rg',
        name => 'openqa-vm',
        timeout => 300)

Get the VM state until status looks like:

[
  {
    "code": "ProvisioningState/succeeded",
    "displayStatus": "Provisioning succeeded",
  },
  {
    "code": "PowerState/running",
    "displayStatus": "VM running",
  }
]

or reach timeout.

Polling frequency is dynamically calculated based on the timeout.

It returns the total ammount of time spent waiting or function kills the test on timeout.

=over

=item B<resource_group> - existing resource group where to look for a specific VM

=item B<name> - name of an existing virtual machine

=item B<timeout> - optional, default 300

=back
=cut

sub az_vm_wait_running(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{timeout} //= 300;

    # calculate a proper sleep time to be used at the end of each retry loop
    #  - if the overall timeout is short then sleeps for
    #    half of the timeout: it result in re-trying two times
    #  - if the overall timeout is long then sleeps for
    #    a fixed amount of 30secs
    my $sleep_time = $args{timeout} < 60 ? int($args{timeout} / 2) : 30;
    my @rets;
    my $count;
    my $start_time = time();
    while (time() - $start_time <= $args{timeout}) {
        @rets = az_vm_instance_view_get(
            resource_group => $args{resource_group},
            name => $args{name});

        # Check for Provisioning Success (find at least 1 match)
        my $prov_ok = grep {
            ($_->{code} // '') =~ /ProvisioningState/ &&
              ($_->{displayStatus} // '') =~ /succeeded/
        } @rets;

        # Check for Power Running (find at least 1 match)
        my $power_ok = grep {
            ($_->{code} // '') =~ /PowerState/ &&
              ($_->{displayStatus} // '') =~ /running/
        } @rets;

        return (time() - $start_time) if ($prov_ok && $power_ok);
        sleep $sleep_time;
    }
    die "VM not running after " . (time() - $start_time) . " seconds";
}

=head2 az_vm_openport

    az_vm_openport(
        resource_group => 'openqa-rg',
        name => 'openqa-vm',
        port => 80)

Open a port on an existing VM

=over

=item B<resource_group> - existing resource group where to search for a specific VM

=item B<name> - name of an existing VM

=item B<port> - port to open

=back
=cut

sub az_vm_openport(%args) {
    foreach (qw(resource_group name port)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az vm open-port',
        '--resource-group', $args{resource_group},
        '--name', $args{name},
        '--port', $args{port});
    assert_script_run($az_cmd);
}

=head2 az_vm_wait_cloudinit

    az_vm_wait_cloudinit(
        resource_group => 'openqa-rg',
        name => 'openqa-vm')

Wait cloud-init completion on a running VM

=over

=item B<resource_group> - existing resource group where to search for a specific VM

=item B<name> - name of an existing VM

=item B<username> - username default cloudadmin

=item B<timeout> - max wait time in seconds. Default 3600.

=back
=cut

sub az_vm_wait_cloudinit(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{username} //= 'cloudadmin';
    $args{timeout} //= 3600;

    my $az_cmd = join(' ', 'az vm run-command create',
        '--resource-group', $args{resource_group},
        '--run-command-name "awaitCloudInitIsDone"',
        '--vm-name', $args{name},
        '--async-execution "false"',
        '--run-as-user', $args{username},
        '--timeout-in-seconds', $args{timeout},
        '--script "sudo cloud-init status --wait"');
    assert_script_run($az_cmd, timeout => ($args{timeout} + 300));
}

=head2 az_nic_get_id

    my $nic_id = az_nic_get_id(
        resource_group => 'openqa-rg',
        name => 'openqa-vm')

Get the NIC ID of the first NIC of a given VM

=over

=item B<resource_group> - existing resource group where to search for a specific NIC

=item B<name> - name of an existing NIC

=back
=cut

sub az_nic_get_id(%args) {
    foreach (qw(resource_group name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az vm show',
        '--resource-group', $args{resource_group},
        '-n', $args{name},
        '--query "networkProfile.networkInterfaces[0].id"',
        '-o tsv');
    return script_output($az_cmd);
}

=head2 az_nic_create

Create a NIC

=over

=item B<resource_group> - existing resource group where to search for a specific NIC

=item B<name> - name for the NIC

=item B<vnet> - existing VNET

=item B<subnet> - existing SUBNET

=item B<nsg> - existing Network security group

=item B<pubip_name> - existing public ip name

=item B<tags> - optional string of space separated tags to apply to the NIC

=back
=cut

sub az_nic_create(%args) {
    foreach (qw(resource_group name vnet subnet nsg pubip_name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my $az_args = join(' ',
        'network nic create',
        '--resource-group', $args{resource_group},
        '--name', $args{name},
        '--vnet-name', $args{vnet},
        '--subnet', $args{subnet},
        '--network-security-group', $args{nsg},
        '--private-ip-address-version IPv4',
        '--public-ip-address', $args{pubip_name}
    );

    $az_args .= ' --tags ' . $args{tags} if $args{tags};
    my $az_out = az(az_args => $az_args);
    return $az_out->{output};
}

=head2 az_nic_get

Get the NIC data from NIC ID using 'az network nic show'

=over

=item B<nic_id> - existing NIC ID (eg. from az_nic_get_id)

=item B<filter> - query filter

=back
=cut

sub az_nic_get(%args) {
    foreach (qw(nic_id filter)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az network nic show',
        '--id', $args{nic_id},
        '--query "' . $args{filter} . '"',
        '-o tsv');
    return script_output($az_cmd);
}

=head2 az_nic_name_get

    my $nic_name = az_nic_name_get(
        resource_group => 'openqa-rg',
        name => 'openqa-vm')

Get the NIC name from NIC ID

=over

=item B<nic_id> - existing NIC ID (eg. from az_nic_get_id)

=back
=cut

sub az_nic_name_get(%args) {
    croak('Argument < nic_id > missing') unless $args{nic_id};
    return az_nic_get(nic_id => $args{nic_id}, filter => 'name');
}

=head2 az_nic_list

    az_nic_list(resource_group=>'resource group name' [, query=>'[].name']);

Returns B<ARRAYREF> with all nic names located in resource group. Output can be modified using B<$args{query}>.

=over

=item B<resource_group> Resource group name

=item B<query> Modify output filter using jmespath query. Default: value

=back
=cut

sub az_nic_list {
    my (%args) = @_;
    croak "Missing mandatory argument: 'resource_group'" unless $args{resource_group};
    $args{query} //= '[].name';
    return
      decode_json(script_output("az network nic list --resource-group $args{resource_group} --query \"$args{query}\""));
}

=head2 az_ipconfig_name_get

    my $ipconfig_name = az_ipconfig_name_get(
        resource_group => 'openqa-rg',
        name => 'openqa-vm')

Get the name of the first IpConfig of a NIC from a NIC ID

=over

=item B<nic_id> - existing NIC ID (eg. from az_nic_get_id)

=back
=cut

sub az_ipconfig_name_get(%args) {
    croak('Argument < nic_id > missing') unless $args{nic_id};

    return az_nic_get(nic_id => $args{nic_id}, filter => 'ipConfigurations[0].name');
}

=head2 az_ipconfig_update

    az_ipconfig_update(
        resource_group => 'openqa-rg',
        ipconfig_name => 'openqa-ipconfig',
        nic_name => 'openqa-nic',
        ip => '192.168.0.42')

Change the IpConfig to use a static IP.
The command uses --debug, to get details about the Azure operation.
Sometimes this operation takes about 10 minutes on the Azure side:
if the command takes more than 60 seconds, a record_info with result fail reports the duration.

=over

=item B<resource_group> - existing resource group

=item B<ipconfig_name> - existing IP configuration NAME (eg. from az_ipconfig_name_get)

=item B<nic_name> - existing NIC NAME (eg. from az_nic_name_get)

=item B<ip> - IPv4 address to assign as static IP

=back
=cut

sub az_ipconfig_update(%args) {
    foreach (qw(resource_group ipconfig_name nic_name ip)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    croak "Not a valid ip addr: $args{ip}" unless grep /^$RE{net}{IPv4}$/, $args{ip};

    my $az_cmd = join(' ', 'az network nic ip-config update',
        '--debug',
        '--resource-group', $args{resource_group},
        '--name', $args{ipconfig_name},
        '--nic-name', $args{nic_name},
        '--private-ip-address', $args{ip});
    my $start_time = time();
    assert_script_run($az_cmd, timeout => 1500);
    my $duration = time() - $start_time;
    record_info('Slow ipconfig',
        "az network nic ip-config update for $args{nic_name} took $duration seconds",
        result => 'fail') if ($duration > 60);
}

=head2 az_ipconfig_delete

    az_ipconfig_delete(
        resource_group => 'openqa-rg',
        ipconfig_name => 'openqa-ipconfig',
        nic_name => 'openqa-nic')

Delete a specific IpConfig to use a static IP

=over

=item B<resource_group> - existing resource group

=item B<ipconfig_name> - existing IP configuration NAME (eg. from az_ipconfig_name_get)

=item B<nic_name> - existing NIC NAME (eg. from az_nic_name_get)

=back
=cut

sub az_ipconfig_delete(%args) {
    foreach (qw(resource_group ipconfig_name nic_name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az network nic ip-config delete',
        '--resource-group', $args{resource_group},
        '--name', $args{ipconfig_name},
        '--nic-name', $args{nic_name});
    assert_script_run($az_cmd);
}

=head2 az_ipconfig_pool_add

    az_ipconfig_pool_add(
        resource_group => 'openqa-rg',
        lb_name => 'openqa-lb',
        address_pool => 'openqa-addr-pool',
        ipconfig_name => 'openqa-ipconfig',
        nic_name => 'openqa-nic')

Add the IpConfig to a LB address pool

=over

=item B<resource_group> - existing resource group

=item B<lb_name> - existing Load balancer NAME

=item B<address_pool> - existing Load balancer address pool name

=item B<timeout> - timeout, default 60

=back
=cut

sub az_ipconfig_pool_add(%args) {
    foreach (qw(resource_group lb_name address_pool ipconfig_name nic_name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{timeout} //= 60;

    my $az_cmd = join(' ', 'az network nic ip-config address-pool add',
        '--resource-group', $args{resource_group},
        '--lb-name', $args{lb_name},
        '--address-pool', $args{address_pool},
        '--ip-config-name', $args{ipconfig_name},
        '--nic-name', $args{nic_name});
    assert_script_run($az_cmd, timeout => $args{timeout});
}

=head2 az_vm_diagnostic_log_enable

    az_vm_diagnostic_log_enable(resource_group => 'openqa-rg',
                                storage_account => 'openqasa',
                                vm_name => 'openqa-vm')

Enable diagnostic log for a specific VM

=over

=item B<resource_group> - existing resource group where to search for a specific VM

=item B<storage_account> - existing storage account

=item B<vm_name> - existing VM name

=back
=cut

sub az_vm_diagnostic_log_enable(%args) {
    foreach (qw(resource_group storage_account vm_name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_cmd = join(' ', 'az storage account show',
        '-g', $args{resource_group},
        '--name', $args{storage_account},
        '--query "primaryEndpoints.blob"',
        '-o tsv');
    my $endpoint = script_output($az_cmd);

    $az_cmd = join(' ', 'az vm boot-diagnostics enable',
        '--name', $args{vm_name},
        '--resource-group', $args{resource_group},
        '--storage', $endpoint);
    assert_script_run($az_cmd);
}

=head2 az_vm_diagnostic_log_get

    my $list_of_logs = az_vm_diagnostic_log_get(resource_group => 'openqa-rg')

Call `az vm boot-diagnostics json` for each running VM in the
resource group associated to this openQA job

Return a list of diagnostic file paths on the JumpHost

=over

=item B<resource_group> - existing resource group where to search for a specific VM

=item B<timeout> - max expected execution time for a single az command - default 240sec

=item B<verbose> - use tee to print the output also on the terminal while redirecting to file. Default 0

=back
=cut

sub az_vm_diagnostic_log_get(%args) {
    croak('Argument < resource_group > missing') unless $args{resource_group};

    my $timeout = $args{timeout} // 240;
    my @diagnostic_log_files;
    my $vm_data = az_vm_list(resource_group => $args{resource_group}, query => '[].{id:id,name:name}');
    my $az_get_logs_cmd = 'az vm boot-diagnostics get-boot-log --ids';
    my $ret;
    my $err;
    my $redirect = $args{verbose} ? '|& tee' : '&>';
    my $boot_diagnostics_log;
    foreach (@{$vm_data}) {
        $boot_diagnostics_log = '/tmp/boot-diagnostics_' . $_->{name} . '.txt';
        eval {
            $ret = script_run(
                join(' ', $az_get_logs_cmd, $_->{id}, $redirect, $boot_diagnostics_log),
                timeout => $timeout);
        };
        $err = $@;
        if ($err || !defined $ret || $ret != 0) {
            my $detail = ($err && $err =~ /\S/) ? "$err" : "Exit code: $ret";
            my $fail_msg = "Failed to get boot diagnostics for $_->{name}: $detail";
            record_info('Diag Warn', $fail_msg, result => 'fail');
            next;
        }
        push(@diagnostic_log_files, $boot_diagnostics_log);
    }
    return @diagnostic_log_files;
}

=head2 az_vm_identity_assign

    az_vm_identity_assign(name=>$vm_name,
        resource_group=>$resource_group);

    Enable managed service identity on the named VM.
    It is first step to authenticate and interact with other Azure services.
    Used in setup managed identity (MSI).
    Return a validated systemAssignedIdentity ID or die.

=over

=item B<name> - VM name

=item B<resource_group> - resource group resource belongs to

=back
=cut

sub az_vm_identity_assign {
    my (%args) = @_;
    foreach ('name', 'resource_group') {
        croak "Missing argument: '$_'" unless defined($args{$_});
    }

    my $id = script_output(join(' ', 'az vm identity assign',
            '--only-show-errors',
            "-g '$args{resource_group}'",
            "-n '$args{name}'",
            "--query 'systemAssignedIdentity'",
            '-o tsv'));
    die "Returned '$id' does not match ID pattern" if (!az_validate_uuid_pattern(uuid => $id));
    return $id;
}

=head2 az_storage_account_create

    az_storage_account_create(
        resource_group => 'openqa-rg',
        region => 'westeurope'
        name => 'openqasa')

Create a storage account

=over

=item B<resource_group> - existing resource group where to create the storage account

=item B<region> - Azure region where to create the storage

=item B<name> - name for the storage account to be created. Storage account name must be
                between 3 and 24 characters in length and use numbers and lower-case letters only.

=item B<tags> - optional string of space separated tags to apply to the storage account

=back
=cut

sub az_storage_account_create(%args) {
    foreach (qw(resource_group region name)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}, max_name_length => 128) if $args{tags};

    my $az_cmd = join(' ', 'az storage account create',
        '--resource-group', $args{resource_group},
        '--location', $args{region},
        '-n', $args{name});
    $az_cmd .= ' --tags ' . $args{tags} if $args{tags};
    assert_script_run($az_cmd);
}

=head2 az_network_peering_create

    az_network_peering_create(
        name => 'openqa-fromVNET-toVNET',
        source_rg => 'openqa-rg',
        source_vnet => 'openqa-this-vnet',
        target_rg => 'openqa-rg',
        target_vnet => 'openqa-this-vnet')

Create network peering

=over

=item B<name> - NAME for the network peering to create

=item B<source_rg> - existing resource group that contain vnet source of the peering

=item B<source_vnet> - existing vnet in source_rg, used as source of the peering

=item B<target_rg> - existing resource group that contain vnet target of the peering

=item B<target_vnet> - existing vnet in target_rg, used as target of the peering

=back
=cut

sub az_network_peering_create(%args) {
    foreach (qw(name source_rg source_vnet target_rg target_vnet)) {
        croak("Argument < $_ > missing") unless $args{$_}; }

    my $az_args = join(' ', 'network vnet show',
        '--resource-group', $args{target_rg},
        '--name', $args{target_vnet});

    my $az_out = az(az_args => $az_args, query => 'id');
    my $target_vnet_id = $az_out->{output};

    $az_args = join(' ', 'network vnet peering create',
        '--name', $args{name},
        '--resource-group', $args{source_rg},
        '--vnet-name', $args{source_vnet},
        '--remote-vnet', $target_vnet_id,
        '--allow-vnet-access');
    $az_out = az(az_args => $az_args);
    return $az_out->{output};
}

=head2 az_network_peering_list

    my $res = az_network_peering_list(
        resource_group => 'openqa-rg',
        vnet => 'openqa-this-vnet' [, query=>'[].name'])

Return HASH representing existing net peering

=over

=item B<resource_group> - existing resource group that contain vnet source of the peering

=item B<vnet> - existing vnet in resource_group, used as source of the peering

=item B<query> - valid jmespath https://jmespath.org/

=back
=cut

sub az_network_peering_list(%args) {
    foreach (qw(resource_group vnet)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{query} //= '[].name';

    my $az_args = join(' ', 'network vnet peering list',
        '--resource-group', $args{resource_group},
        '--vnet-name', $args{vnet}
    );
    my $az_out = az(az_args => $az_args, query => $args{query});
    return $az_out->{output};
}

=head2 az_network_peering_delete

    az_network_peering_delete(
        name => 'openqa-fromVNET-toVNET',
        resource_group => 'openqa-rg',
        vnet => 'openqa-this-vnet')

Delete a specific network peering

=over

=item B<name> - name of the existing the network peering to delete

=item B<resource_group> - existing resource group that contain vnet source of the peering

=item B<vnet> - existing vnet in resource_group, used as source of the peering

=item B<timeout> - (Optional) Timeout for the assert_script_run command

=back
=cut

sub az_network_peering_delete(%args) {
    foreach (qw(name resource_group vnet)) {
        croak("Argument < $_ > missing") unless $args{$_}; }
    $args{timeout} //= bmwqemu::scale_timeout(300);

    my $az_cmd = join(' ', 'az network vnet peering delete',
        '--name', $args{name},
        '--resource-group', $args{resource_group},
        '--vnet-name', $args{vnet});
    return script_run($az_cmd, timeout => $args{timeout});
}

=head2 az_network_peering_exists

    az_network_peering_exists(resource_group=>'openqa-rg', vnet=>'openqa-this-vnet', name=>'openqa-fromVNET-toVNET');


Returns 1 (true) if peering resource exists, 0 (false) if it was not found.

=over

=item B<resource_group> - existing resource group that contain vnet source of the peering

=item B<vnet> - existing vnet in resource_group, used as source of the peering

=item B<name> - name of the existing the network peering to search for

=back
=cut

sub az_network_peering_exists (%args) {
    foreach (qw(name resource_group vnet)) {
        croak("Argument < $_ > missing") unless $args{$_};
    }
    return (az_network_peering_list(
            resource_group => $args{resource_group},
            vnet => $args{vnet},
            query => "[?name=='$args{name}'] | length(@)"
    ));
}

=head2 az_disk_create

    az_disk_create(resource_group=>$resource_group, name=>$name
        [, size_gb=>60, source=$source, tags="tag1=value1 tag2=value2"]);


Creates new disk device either by specifying B<size_gb> or by cloning another disk device using argument B<source>.
Arguments B<size_gb> and B<source> are mutually exclusive.

=over

=item B<name> New disk name

=item B<resource_group> Existing resource group name.

=item B<source> Create disk by cloning snapshot

=item B<size_gb> New disk size

=item B<tags> Additional tags to add to the disk resource. key=value pairs must be separated by empty space.
    Example: az_disk_create(tags=>"some_tag=some_value another_tag=another_value")

=back
=cut

sub az_disk_create(%args) {
    foreach ('resource_group', 'name') { croak("Argument < $_ > missing") unless $args{$_}; }
    croak "Arguments 'size_gb' and 'source' are mutually exclusive" if $args{size_gb} and $args{source};
    croak "Argument 'size_gb' or 'source' has to be specified" unless $args{size_gb} or $args{source};
    _az_validate_tags(tags => $args{tags}) if $args{tags};

    my @az_command = ('disk create',
        "--resource-group $args{resource_group}",
        "--name $args{name}",
    );
    push @az_command, "--source $args{source}" if $args{source};
    push @az_command, "--size-gb $args{size_gb}" if $args{size_gb};
    push @az_command, "--tags $args{tags}" if $args{tags};
    my $az_out = az(az_args => join(' ', @az_command));
    return $az_out->{rc};
}

=head2 az_resource_delete

    az_resource_delete(resource_group=>$resource_group, name=>$name);

Deletes resource from specified resource group. Single resource can be deleted by specifying B<name> or list of resource IDs
delimited by empty space using argument B<ids>.
Arguments B<name> and B<ids> are mutually exclusive.
Function returns `az` command exit code.

=over

=item B<resource_group> Existing resource group name.

=item B<name> Name of the resource to delete

=item B<ids> list of resource IDs to delete

=item B<verbose> Turn on az command verbosity. Default: off

=item B<timeout> Timeout for az command. Default: 60

=back
=cut

sub az_resource_delete(%args) {
    croak('Argument < resource_group > missing') unless $args{resource_group};
    croak "Arguments 'name' and 'ids' are mutually exclusive" if $args{ids} and $args{name};
    croak "Argument 'name' or 'ids' has to be specified" unless $args{ids} or $args{name};
    $args{timeout} //= 60;
    my $temp_script_file = '/tmp/' . sprintf("%010x", int(rand(0xffffffff))) . '-az_resource_delete.sh';
    my @az_command = ('az resource delete',
        "--resource-group $args{resource_group}"
    );
    push @az_command, "--name $args{name}" if $args{name};
    push @az_command, "--ids $args{ids}" if $args{ids};
    push @az_command, "--verbose" if $args{verbose};

    # az cli command has to be run in a shell script. Problem with `script_run` api call is that it does not handle
    # long commands very well. If the command is too long, internal `wait_serial` call might fail.
    write_sut_file($temp_script_file, join(' ', @az_command));
    assert_script_run("chmod +x $temp_script_file");
    my $rc = script_run("/usr/bin/bash -x $temp_script_file", timeout => $args{timeout});
    assert_script_run("rm $temp_script_file");
    return $rc;
}

=head2 az_resource_list

    az_resource_list([resource_group=>$resource_group, query=>$query, output=>$output]);

Lists existing az resources based on arguments provided. Calling function without any argument returns full information
from all existing resource groups.
Returns data structure returned from az cli json output.

=over

=item B<resource_group> Existing resource group name.

=item B<query> Jmespath query

=back
=cut

sub az_resource_list(%args) {
    $args{query} //= undef;
    my @az_command = ('resource list');
    push(@az_command, "--resource-group $args{resource_group}") if $args{resource_group};
    my $az_out = az(az_args => join(' ', @az_command), query => $args{query});
    return $az_out->{output};
}

=head2 az_resource_tag

    az_resource_tag(resource_ids=>['/id/a', '/id/b'], tags=>['pcw_ignore=1']);

Tags list of resource IDs with list of tags

=over

=item B<resource_ids> List of existing resource id that will be tagged

=item B<tags> List of tags

=back
=cut

sub az_resource_tag(%args) {
    for my $argument ('resource_ids', 'tags') {
        croak "Mandatory argument '$argument' missing" unless $args{$argument};
        croak "Argument '$argument' must be an array reference" unless
          (ref($args{$argument}) eq 'ARRAY');
    }
    _az_validate_tags(tags => join(' ', @{$args{tags}}));

    my $resources = join(' ', map("\"$_\"", @{$args{resource_ids}}));
    my $tags = join(' ', map("\"$_\"", @{$args{tags}}));

    my @az_command = ('az resource tag');
    push(@az_command, "--ids $resources");
    push(@az_command, "--tags $tags");
    push(@az_command, '--output json');

    return (assert_script_run(join(' ', @az_command)));
}

=head2 az_validate_uuid_pattern

    my $is_valid = az_validate_uuid_pattern(uuid => $uuid_string);

    Validates if a given string matches the standard UUID pattern (e.g.,
    C<xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx>). This is commonly used to verify
    identifiers for Azure resources.

B<Return value:>

=over

=item * On a successful match, returns the original B<scalar string> containing the UUID.
This value is considered true in a boolean context.

=item * On a failed match, returns B<undef>. This value is considered false in a
boolean context.

=back

B<Arguments:>

=over

=item B<uuid> UUID string to test.

=back
=cut

sub az_validate_uuid_pattern(%args) {
    croak('Argument < uuid > missing') unless $args{uuid};
    my $pattern = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
    return $args{uuid} if ($args{uuid} =~ /$pattern/i);
    diag("String did not match UUID pattern:\nString: '$args{uuid}'\nPattern: '$pattern'");
    return undef;
}


=head2 az_storage_blob_upload

    az_storage_blob_upload(
        container_name=>'somecontainer',
        storage_account_name=>'storageaccount',
        file=>'somefilename' [, timeout=>42, name=>'blob_name.txt']);

Uploads file to a storage container.

=over

=item B<container_name> Existing storage container name.

=item B<storage_account_name> Storage account name.

=item B<file> File to upload.

=item B<name> Target blob filename. (Optional)

=item B<timeout> Timeout for az command. Default: 90s

=back
=cut

sub az_storage_blob_upload(%args) {
    foreach ('container_name', 'storage_account_name', 'file') {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }
    $args{timeout} //= '90';

    my @az_cmd = ('az storage blob upload',
        '--only-show-errors',
        "--container-name $args{container_name}",
        "--account-name $args{storage_account_name}",
        "--file $args{file}"
    );
    push @az_cmd, "--name $args{name}" if $args{name};
    assert_script_run(join(' ', @az_cmd), timeout => $args{timeout});
}

=head2 az_storage_blob_lease_acquire

    my $lease_id = az_storage_blob_lease_acquire(
        container_name       => 'somecontainer',
        storage_account_name => 'storageaccount',
        blob_name            => 'somefilename',
        lease_duration       => 60,
        timeout => 120
    );

Acquire a lease for a storage blob.
The function returns a UUID which is then required to modify the file and gives the
UUID owner exclusive rights.

If the lease cannot be acquired (e.g., the blob is already leased by another
process, or another Azure error occurs), the function will return C<undef>.

B<Return value:>

=over

=item * On success, returns a B<scalar string> containing the lease UUID.

=item * On failure, returns B<undef>. The reasons may vary and it is up to caller to decide how to deal with the result.
        Possible reasons are that there is already a lease present (az cli returns a message which is not a valid UUID)

=back

=over

=item B<container_name> Existing storage container name.

=item B<storage_account_name> Storage account name.

=item B<blob_name> Blob name to acquire lease for.

=item B<timeout> az command timeout: default of `wait_serial` https://open.qa/api/testapi/#script_output

=item B<lease_duration> Specifies the duration of the lease in seconds. A non-infinite
                        lease can be between 15 and 60 seconds. A value of -1 indicates an infinite
                        lease. Default: -1 (infinite).

=item B<failok> - Ignore error messages and return result. Default: False

=back
=cut

sub az_storage_blob_lease_acquire(%args) {
    foreach ('container_name', 'storage_account_name', 'blob_name') {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }
    $args{lease_duration} //= '-1';    # -1 = infinite lease

    my $az_args = join(' ',
        'storage blob lease acquire',
        "--container-name $args{container_name}",
        "--account-name $args{storage_account_name}",
        "--blob-name $args{blob_name}",
        "--lease-duration $args{lease_duration}",
        # Json output won't work here.
        # If it is not possible to acquire lease command will return a message which is not in json format.
        # decode_json() would cause function to fail instead of just returning
    );

    my $az_out = az(az_args => $az_args, timeout => 180, failok => $args{failok});
    my $lease_id = $az_out->{output};
    record_info('AZ CLI out', "AZ CLI returned output:\n $lease_id");

    # Return a string if az_validate_uuid_pattern return "true"
    # otherwise return undef, thanks to Perl's implicit return that get value from the if statement.
    return $lease_id if (az_validate_uuid_pattern(uuid => $lease_id));
}

=head2 az_storage_blob_delete

    az_storage_blob_delete(
        container_name=>'somecontainer',
        storage_account_name=>'storageaccount',
        name=>'filename',
        timeout => 120 [, failok=>1]
    );

Delete blob file specified by B<storage_account_name>, B<container_name> and B<name>. Returns az cli command exit code.

=over

=item B<container_name> Existing storage container name.

=item B<storage_account_name> Storage account name.

=item B<name> Blob file name.

=item B<timeout> az command timeout: default of `wait_serial` https://open.qa/api/testapi/#script_output

=item B<failok> - Ignore error messages and return result. Default: False

=back
=cut

sub az_storage_blob_delete(%args) {
    foreach ('container_name', 'storage_account_name', 'name') {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }
    $args{timeout} //= $bmwqemu::default_timeout;

    my $az_cmd = join(' ',
        'storage blob delete',
        "--container-name $args{container_name}",
        "--account-name $args{storage_account_name}",
        "--name $args{name}"
    );
    my $out =
      az(az_args => $az_cmd, timeout => $args{timeout}, failok => $args{failok});
    return $out->{rc};
}

=head2 az_storage_blob_list

    az_storage_blob_list(
        container_name=>'somecontainer',
        storage_account_name=>'storageaccount' [, query=>'[].name'],
        timeout => 120
    );

List information about storage blob(s) specified by B<storage_account_name>, B<container_name> and B<query>.

=over

=item B<container_name> Existing storage container name.

=item B<storage_account_name> Storage account name.

=item B<query> Query in jmespath format

=item B<timeout> az command timeout: default of `wait_serial` https://open.qa/api/testapi/#script_output

=back
=cut

sub az_storage_blob_list(%args) {
    foreach ('container_name', 'storage_account_name') {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }
    $args{query} //= '[].name';
    $args{timeout} //= $bmwqemu::default_timeout;

    my $az_cmd = join(' ',
        'storage blob list',
        "--container-name $args{container_name}",
        "--account-name $args{storage_account_name}"
    );
    my $out =
      az(az_args => $az_cmd, timeout => $args{timeout}, query => $args{query});
    return $out->{output};
}

=head2 az_storage_blob_update

    az_storage_blob_update(container_name=>'container',
        account_name=>'stuff',
        name='blobby'
        [, lease_id=42, if_unmodified_since=>'1999-12-31T00:00Z']);

Update properties of storage blob. Returns az cli command exit code.

=over

=item B<container_name> Existing resource group name.

=item B<account_name> Name of the resource to delete

=item B<name> Blob name

=item B<lease_id> Lease id in case there is a lease put on a file

=item B<if_unmodified_since> update only if unmodified since UTC datetime (Y-m-d'T'H:M'Z')

=item B<failok> - Ignore error messages and return result.
    Default: Inherited by `az()`

=back
=cut

sub az_storage_blob_update(%args) {
    foreach ('container_name', 'account_name', 'name') {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }

    my @az_args = ('storage blob update',
        '--container-name', $args{container_name},
        '--account-name', $args{account_name},
        '--name', $args{name}
    );
    push(@az_args, "--lease-id $args{lease_id}") if $args{lease_id};
    if ($args{if_unmodified_since}) {
        croak 'Condition "if_unmodified_since" must be in format: Y-m-dTH:MZ'
          unless $args{if_unmodified_since} =~ /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}Z$/;
        push(@az_args, "--if-unmodified-since $args{if_unmodified_since}");
    }

    my $az_out = az(az_args => join(' ', @az_args), timeout => 180,
        failok => $args{failok});
    return $az_out->{rc};
}

=head2 az_keyvault_list

    az_keyvault_list(resource_group=>'resource group' [, query=>'[].id']);

Lists all keyvault resource names located in specified resource group.
Output can be modified using B<query> argument.

=over

=item B<resource_group> Existing resource group name.

=item B<query> Modify output filter using jmespath query

=back
=cut

sub az_keyvault_list(%args) {
    croak('Argument < resource_group > missing') unless $args{resource_group};
    $args{query} //= '[].name';

    my $az_out = az(az_args => "keyvault list --resource-group $args{resource_group}", query => $args{query});
    return $az_out->{output};
}

=head2 az_keyvault_secret_list

    az_keyvault_secret_list(vault_name=>'Gringotts' [, query=>'[].id']);

Lists all keyvault secret names located in specified keyvault.
Output can be modified using B<query> argument.

=over

=item B<vault_name> Existing keyvault name.

=item B<query> Modify output filter using jmespath query

=back
=cut

sub az_keyvault_secret_list(%args) {
    croak('Argument < vault_name > missing') unless $args{vault_name};
    $args{query} //= '[].name';

    my $az_out = az(az_args => "keyvault secret list --vault-name $args{vault_name}", query => $args{query}, timeout => 120);
    return $az_out->{output};
}

=head2 az_keyvault_secret_show

    az_keyvault_secret_show(id=>'someid'
        [, name=>'Vault 713', vault_name=>'Gringotts', query=>'[].id', output=>'json', save_to_file=>'/alohomora']);

Lists all keyvault secret names located in specified keyvault.
Output can be modified using B<query> argument.

=over

=item B<id> Existing secret resource ID. B<name> and B<vault_name> not needed if this is specified.

=item B<name> Existing secret name. Required if B<id> not used.

=item B<vault_name> Existing keyvault name. Required if B<id> not used.

=item B<query> Modify output filter using jmespath query. Default: value

=item B<output> Output format.  Allowed values: json, tsv. Default: tsv.

=item B<save_to_file> Save output to a file specified.
    This can be used to prevent the secret being shown in OpenQA outputs. Default: undefined/false

=back
=cut

sub az_keyvault_secret_show(%args) {
    croak 'Argument "id" cannot be used together with "name" and "vault_name".'
      if $args{id} and grep(/name|vault_name/, keys %args);
    croak 'Missing mandatory argument: id' if !$args{id} and !grep(/name|vault_name/, keys %args);
    foreach ('name', 'vault_name') {
        croak 'Missing mandatory argument: ' . $_ if !$args{id} and !$args{$_};
    }

    $args{query} //= 'value';
    # 'tsv' is default because json mangles newlines. It's easier to use output directly.
    $args{output} //= 'tsv';

    my @az_cmd = ('az keyvault secret show',
        '--only-show-errors',
        '--query', "$args{query}",
        '--output', "$args{output}"
    );
    push(@az_cmd, "--vault-name $args{vault_name}") if $args{vault_name};
    push(@az_cmd, "--name $args{name}") if $args{name};
    push(@az_cmd, "--id $args{id}") if $args{id};
    push(@az_cmd, "> $args{save_to_file}") if $args{save_to_file};

    return decode_json(script_output(join(' ', @az_cmd))) if $args{output} eq 'json';
    return script_output(join(' ', @az_cmd));
}

=head2 az_network_vnet_show

    az_network_vnet_show(resource_group=>'resource group name', name=>'vnet01' [, query=>'[].name']);

Returns B<HASHREF> with all NIC names located in resource group. Output can be modified using B<$args{query}>.

=over

=item B<resource_group> Resource group name

=item B<name> VNET name

=item B<query> Modify output filter using jmespath query. Default: undefined

=back
=cut

sub az_network_vnet_show {
    my (%args) = @_;
    my @mandatory_args = qw(resource_group name);
    foreach (@mandatory_args) {
        croak "Missing mandatory argument: '$_'" unless $args{$_};
    }
    my @az_args = ('network vnet show',
        "--resource-group $args{resource_group}",
        "--name $args{name}"
    );

    my $az_out;
    if ($args{query}) {
        $az_out = az(az_args => join(' ', @az_args), query => $args{query});
    } else {
        $az_out = az(az_args => join(' ', @az_args));
    }
    return $az_out->{output};
}

=head2 az_network_dns_zone_create

    az_network_dns_zone_create(resource_group=>'resource group name', name=>'default.com');

Creates private DNS zone within specified B<resource_group>.

=over

=item B<resource_group> Resource group name

=item B<name> Private DNS zone name

=item B<tags> optional string of space separated tags to apply to the private DNS zone

=back
=cut

sub az_network_dns_zone_create {
    my (%args) = @_;
    foreach ('resource_group', 'name') { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    _az_validate_tags(tags => $args{tags}, max_tags => 15, strict_name => 1) if $args{tags};
    my @az_args = ('network private-dns zone create',
        "--resource-group $args{resource_group}",
        "--name $args{name}",
    );
    push @az_args, '--tags', $args{tags} if $args{tags};
    my $az_out = az(az_args => join(' ', @az_args));
    return $az_out->{rc};
}

=head2 az_network_dns_zone_delete

    my $res = az_network_dns_zone_delete(resource_group=>'resource group name', zone_name=>'default.com');

Deletes private DNS zone within B<resource_group> specified by B<zone_name>.

The az cli command is always executed with B<failok>: the function never dies on
az cli errors. It returns the whole B<az()> result hash
(keys B<rc>, B<output>, B<error>) and the caller has to check it.

=over

=item B<resource_group> Resource group name

=item B<zone_name> Private DNS zone name

=back
=cut

sub az_network_dns_zone_delete {
    my (%args) = @_;
    foreach ('resource_group', 'zone_name') { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    my @az_args = ('network private-dns zone delete',
        "--resource-group $args{resource_group}",
        "--name $args{zone_name}",
        '--yes'
    );

    return az(az_args => join(' ', @az_args), failok => 1);
}

=head2 az_network_dns_zone_list

    az_network_dns_zone_list(resource_group=>'resource group name');

Returns private DNS zone list as an B<ARRAYREF> existing within specified B<resource_group>.

=over

=item B<resource_group> Resource group name

=item B<query> Modify output filter using jmespath query. Default: [].name

=back
=cut

sub az_network_dns_zone_list {
    my (%args) = @_;
    croak('Argument < resource_group > missing') unless $args{resource_group};
    $args{query} //= '[].name';
    my $az_out = az(az_args => "network private-dns zone list --resource-group $args{resource_group}", query => $args{query});
    return $az_out->{output};
}

=head2 az_network_dns_add_record

    az_network_dns_add_record(
        resource_group=>'resource group name',
        zone_name=>'opensuse.org',
        record_name=>'openqa',
        ip_addr=>'192.168.1.5'
    );

Creates a DNS record inside Private DNS zone B<$args{zone_name}>.

=over

=item B<resource_group> Resource group name

=item B<zone_name> Private DNS zone name

=item B<record_name> Private DNS zone record name

=item B<ip_addr> DNS record IPv4 address

=back
=cut

sub az_network_dns_add_record {
    my (%args) = @_;
    my @mandatory_args = qw(resource_group zone_name record_name ip_addr);
    foreach (@mandatory_args) { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    my @az_args = (' ',
        'network private-dns record-set a add-record',    # 'a' here is not a typo
        "--resource-group $args{resource_group}",
        "--zone-name $args{zone_name}",
        "--record-set-name $args{record_name}",
        "--ipv4-address $args{ip_addr}"
    );

    my $az_out = az(az_args => join(' ', @az_args));
    return $az_out->{rc};
}

=head2 az_network_dns_link_create

    az_network_dns_link_create(
        resource_group=>'resource group name',
        zone_name='opensuse.org',
        vnet=>'vnet_rg',
        name=>'link_to_rg_vnet'
    );

Creates private DNS zone link between VNET and DNS zone.
Argument '--registration-enabled' controls whether the VNet's virtual machines automatically
register their own DNS records in that private zone.
Setting it to false (Common Use Cases) means Auto-Registration is disabled.

=over

=item B<resource_group> Resource group name

=item B<zone_name> Private DNS zone name

=item B<vnet> VNET name

=item B<name> DNS link resource name

=back
=cut

sub az_network_dns_link_create {
    my (%args) = @_;
    my @mandatory_args = qw(resource_group zone_name vnet name);
    foreach (@mandatory_args) { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    my @az_args = (' ',
        'network private-dns link vnet create',
        "--resource-group $args{resource_group}",
        "--zone-name $args{zone_name}",
        "--virtual-network $args{vnet}",
        "--name $args{name}",
        '--registration-enabled false'
    );

    my $az_out = az(az_args => join(' ', @az_args));
    return $az_out->{rc};
}

=head2 az_network_dns_link_delete

    az_network_dns_link_delete(
        resource_group=>'resource group name',
        zone_name='opensuse.org',
        link_name=>'link_to_rg_vnet'
    );

Deletes private DNS link between VNET and DNS zone.

=over

=item B<resource_group> Resource group name

=item B<zone_name> Private DNS zone name

=item B<link_name> DNS link resource name

=back
=cut

sub az_network_dns_link_delete {
    my (%args) = @_;
    my @mandatory_args = qw(resource_group zone_name link_name);
    foreach (@mandatory_args) { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    my @az_args = (' ',
        'network private-dns link vnet delete',
        "--resource-group $args{resource_group}",
        "--zone-name $args{zone_name}",
        "--name $args{link_name}",
        '--yes'
    );

    my $az_out = az(az_args => join(' ', @az_args));
    return $az_out->{rc};
}

=head2 az_network_dns_link_list

    az_network_dns_link_list(resource_group=>'resource group name', zone_name='opensuse.org', query=>'[].id');

Lists private DNS links withing specified B<resource_group> and B<zone_name>. Result is returned as B<ARRAYREF>.

=over

=item B<resource_group> Resource group name

=item B<zone_name> Private DNS zone name

=item B<query> Modify output filter using jmespath query. Default: [].name

=back
=cut

sub az_network_dns_link_list {
    my (%args) = @_;
    $args{query} //= '[].name';
    my @mandatory_args = qw(resource_group zone_name);
    foreach (@mandatory_args) { croak "Missing mandatory argument: '$_'" unless $args{$_}; }
    my @az_args = (' ',
        'network private-dns link vnet list',
        "--resource-group $args{resource_group}",
        "--zone-name $args{zone_name}"
    );

    my $az_out = az(az_args => join(' ', @az_args), query => $args{query});
    return $az_out->{output};
}

=head2 az_network_dns_links_cleanup

    az_network_dns_links_cleanup(resource_group=>'resource group name');

Searches and deletes all DNS links within specified B<resource_group>. Intended for cleanup to remove nested resource.

=over

=item B<resource_group> Resource group name

=back
=cut

sub az_network_dns_links_cleanup {
    my (%args) = @_;
    croak 'Missing mandatory argument: "$args{resource_group}"' unless $args{resource_group};
    my @zones = @{az_network_dns_zone_list(resource_group => $args{resource_group})};

    for my $zone (@zones) {
        my @links = @{az_network_dns_link_list(resource_group => $args{resource_group}, zone_name => $zone)};
        az_network_dns_link_delete(
            resource_group => $args{resource_group}, zone_name => $zone, link_name => $_) foreach @links;
        record_info('DNS cleanup',
            "Following Private DNS links were deleted from DNS zone '$zone'\n" . join("\n", @links));
    }
}

=head2 az_network_dns_zones_cleanup

    az_network_dns_zones_cleanup(resource_group=>'resource group name' [, timeout => 120, retry_delay => 10]);

Searches and deletes all DNS zones within specified B<resource_group>.

Azure can keep reporting a just deleted DNS link as nested resource of the zone for a while.
Therefore, a zone deletion failing with B<CannotDeleteResource> is retried, for each zone,
at most B<timeout>/B<retry_delay> times and never longer than B<timeout> seconds.
Any other error, or the retry limit being reached, dies with the original error message.

=over

=item B<resource_group> Resource group name

=item B<timeout> Time in seconds, per zone, to keep retrying deletions refused with B<CannotDeleteResource>.
Value 0 disables retrying (exact previous behavior). Default: 120

=item B<retry_delay> Time in seconds between attempts. Must be greater than 0. Default: 10

=back
=cut

sub az_network_dns_zones_cleanup {
    my (%args) = @_;
    croak 'Missing mandatory argument: <resource_group>' unless $args{resource_group};
    $args{timeout} //= 120;
    $args{retry_delay} //= 10;
    croak 'Argument <retry_delay> must be greater than 0' unless $args{retry_delay} > 0;
    croak 'Argument <timeout> must be 0 or greater' unless $args{timeout} >= 0;
    my $max_retries = int($args{timeout} / $args{retry_delay});
    my @zones = @{az_network_dns_zone_list(resource_group => $args{resource_group})};

    for my $zone (@zones) {
        my $start_time = time();
        my $deadline = $start_time + $args{timeout};
        for my $retry (0 .. $max_retries) {
            my $res = az_network_dns_zone_delete(resource_group => $args{resource_group}, zone_name => $zone);
            if (!$res->{error} && !$res->{rc}) {
                record_info('DNS cleanup', "DNS zone '$zone' deleted after $retry retries, " . (time() - $start_time) . 's') if $retry;
                last;
            }
            # Same messages az() dies with when called without failok
            my $err = $res->{error}
              ? "Error messages present during az cli execution:\n$res->{error}"
              : "AZ CLI returned non zero value:$res->{rc}";
            die $err if $err !~ /CannotDeleteResource/
              || $retry >= $max_retries
              || time() + $args{retry_delay} > $deadline;
            record_info('DNS cleanup',
                "Deleting DNS zone '$zone' refused (attempt " . ($retry + 1) . '/' . ($max_retries + 1)
                  . ', ' . (time() - $start_time) . "s elapsed):\n$err\nRetrying in $args{retry_delay}s");
            sleep $args{retry_delay};
        }
    }
}

=head2 az_role_definition_list

List and return id about named role

=over

=item B<name> Name of the role

=back
=cut

sub az_role_definition_list {
    my (%args) = @_;
    croak 'Missing mandatory argument: <name>' unless $args{name};

    my $az_cmd = join(' ', 'az role definition list',
        "--query \"[?roleName=='$args{name}'].id\"",
        '-o json');

    my $roleid = decode_json(script_output($az_cmd));
    croak "Role definition '$args{name}' not found" unless @$roleid;
    return $roleid->[0];
}

=head2 az_graph_query

    az_graph_query(statements=>[
        'where name startswith "MyResource"',
        ''
    ])

Function for executing KQL with azure resource graph.
For this to work you need to have `resource-graph` extension installed using
command C<'az extension add --name resource-graph --upgrade'>

=over

=item B<statements> Array reference of statements. One statement per element.

=item B<query> Additional query using Jmespath (Optional)

=back
=cut

sub az_graph_query {
    my (%args) = @_;
    croak 'Missing mandatory argument: <statements>' unless $args{statements};
    croak 'Argument <statements> must be an ARRAY' unless
      ref($args{statements}) eq 'ARRAY';
    my $kql = join('| ', @{$args{statements}});
    my @az_args = ('graph', 'query', '--graph-query', qq|"$kql"|);
    return az(az_args => join(' ', @az_args),
        query => $args{query},
        timeout => $args{timeout});
}

=head2 az_account_get_subscription_id

    my $subscription_id = az_account_get_subscription_id();

Return current Azure subscription ID.

=cut

sub az_account_get_subscription_id {
    my $res = az(az_args => 'account show', query => 'id');
    return $res->{output};
}

=head2 az_role_assignment_create

    az_role_assignment_create(
        assignee_object_id => $vm_id,
        role => $role_id,
        scope => "/subscriptions/$subscription_id/resourceGroups/$resource_group",
        assignee_principal_type => 'ServicePrincipal'
    );

Create a role assignment using Azure CLI.

=over

=item B<assignee_object_id> - Assignee object/principal ID

=item B<role> - Role name or ID

=item B<scope> - Resource scope for the assignment

=item B<assignee_principal_type> - Optional principal type (e.g. ServicePrincipal)

=back
=cut

sub az_role_assignment_create (%args) {
    foreach (qw(assignee_object_id role scope)) {
        croak "Argument < $_ > missing" unless defined $args{$_};
    }

    my $cmd = join(' ', 'role assignment create',
        '--assignee-object-id', $args{assignee_object_id},
        '--role', "'$args{role}'",
        '--scope', "'$args{scope}'");
    $cmd .= " --assignee-principal-type $args{assignee_principal_type}" if defined $args{assignee_principal_type};

    return az(az_args => $cmd);
}

1;
