# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
# Maintainer: QE-SAP <qe-sap@suse.de>
#
# Library used for cleaning up orphaned SDAF resources

package sles4sap::sap_deployment_automation_framework::subscription_cleanup;
use testapi;
use Mojo::Base -signatures;
use Exporter qw(import);
use Date::Parse qw(str2time);
use Carp qw(croak);
use Mojo::JSON qw(encode_json);
use mmapi qw(get_job_info get_current_job_id);
use utils qw(write_sut_file);
use sles4sap::azure_cli;
use sles4sap::sap_deployment_automation_framework::deployment_connector qw(no_cleanup_tag);
use sles4sap::sap_deployment_automation_framework::naming_conventions
  qw(generate_deployer_name);

our @EXPORT = qw(
  get_orphaned_resource_groups
  get_orphaned_resources
  get_orphaned_secrets
  destroy_orphaned_groups
  export_cleanup_report
  destroy_orphaned_resources
  get_orphaned_tfstate_files
  destroy_orphaned_tfstate_files
);

=head2 new

    my $cleanup_state = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();

Class is used to hold data structure containing all information regarding orphaned resources cleanup.
Content of this object is preserved between calls of C<new()> using C<state>.

Structure:

=over

=item * B<openqa>: openQA job data: B<job_id>, B<instance>, B<start_time>, B<retention_sec>.
B<retention_sec> is the retention period in seconds used to mark resources as orphaned.
Value of 'SDAF_CLEANUP_RETENTION_SEC' openQA setting (Default 12H).

=item * B<summary>: Resource counters: B<found>, B<deleted>, B<failed>, B<skipped>.
Updated by executing C<_update_summary>.

=item * B<results>: Detailed results per resource type.

=back

=cut

sub new ($class) {
    my $job_id = get_current_job_id();
    # `state` initializes variables only once and keeps values across all class instances
    state $self = {
        openqa => {
            job_id => $job_id,
            instance => get_required_var('OPENQA_HOSTNAME'),
            start_time => get_job_info($job_id)->{t_started},
            retention_sec => get_var('SDAF_CLEANUP_RETENTION_SEC', 43200),
        },
        summary => {
            found => 0,
            deleted => 0,
            failed => 0,
            skipped => 0
        },
        results => {
            sap_systems => [],
            workload_zones => [],
            secrets => [],
            tfstate_files => [],
            deployer_vms => [],
            ibsm_peerings => []
        }
    };
    return bless $self, $class;
}

=head2 _time_test

    _time_test($input_time, $retention_sec);

Checks B<$input_time> against B<$retention_sec>.
Returns '1' (true) if time is older than retention period, otherwise 0 (false).
Croaks on missing arguments or if B<$input_time> cannot be parsed.

=over

=item * B<input_time>: Time to check against retention period in ISO 8601 format.
Example: C<2026-01-01T12:00:00>, C<2026-01-01T12:00:00Z> or C<2026-01-01T12:00:00.123456+02:00>.
Microseconds and C<Z> suffix are supported. Time without offset is UTC.

=item * B<retention_sec>: Retention period in seconds

=back

=cut

sub _time_test ($input_time, $retention_sec) {
    croak 'Missing mandatory argument: $input_time' unless $input_time;
    croak 'Missing mandatory argument: $retention_sec' unless defined($retention_sec);
    # az cli and Terraform return date in ISO 8601 format. Offset or 'Z' in the string takes precedence,
    # 'UTC' is the default for time without offset (otherwise str2time would use local timezone).
    my $time = str2time($input_time, 'UTC') // croak "Unable to parse time: $input_time";
    my $resource_orphaned = $time < time() - $retention_sec ? 1 : 0;
    diag("\n[CLEANUP]Retention test:
        Resource age: $time
        Retention age: $retention_sec
        Resource orphaned: $resource_orphaned"
    );
    return $resource_orphaned;
}

=head2 _get_retention_date

    my $retention_date = _get_retention_date($retention_sec);

Returns the date and time which is B<$retention_sec> seconds in the past.
Format: C<%Y-%m-%dT%H:%M:%S%z>. Time is UTC, example: C<2026-01-01T12:00:00+0000>.

=over

=item * B<retention_sec>: Retention period in seconds

=back

=cut

sub _get_retention_date ($retention_sec) {
    croak 'Missing mandatory argument: $retention_sec' unless defined($retention_sec);
    return gmtime(time() - $retention_sec)->strftime('%Y-%m-%dT%H:%M:%S%z');
}

=head2 _kql_query

    my @kql = _kql_query(
        search_target => 'resourcecontainers',
        name_regex => '^SDAF-OpenQA-sap_system');

Returns an ARRAY of KQL statements for C<az_graph_query()> which help finding
resources matching following cleanup criteria:

=over

=item * Name matches B<name_regex> (case-sensitive).

=item * Tag C<no_cleanup_tag()> is not defined.

=item * Tags B<deployment_id> and B<openqa_created_date> are defined and not empty.

=back

Returned fields: B<id>, B<name>, B<deployment_id>, B<openqa_created_date>.

=over

=item B<search_target> Azure Resource Graph table to search. Mandatory.

=item B<name_regex> RE2 regular expression for the resource name. Mandatory.

=back
=cut

sub _kql_query (%args) {
    croak 'Missing mandatory argument: <search_target>' unless $args{search_target};
    croak 'Missing mandatory argument: <name_regex>' unless $args{name_regex};
    my $kql_return_structure = join(', ',
        'id',    # Required for deleting list of resources
        'name',
        'deployment_id=tostring(tags.deployment_id)',
        'openqa_created_date=tostring(tags.openqa_created_date)'
    );
    my @kql_body = (
        $args{search_target},
        # '@' starts a KQL verbatim string. It is not a Perl array.
        "where name matches regex \@'$args{name_regex}'",
        "where not(bag_keys(tags) has '" . no_cleanup_tag() . "')",
        'where isnotempty(tags.deployment_id) and isnotempty(tags.openqa_created_date)',
        "project $kql_return_structure"
    );

    return @kql_body;
}

=head2 get_orphaned_resource_groups

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_resource_groups();

Queries for all orphaned SDAF resource groups not meeting retention criteria
and updates main class data. A workload zone is added only if a 'sap_system'
resource group with the same B<deployment_id> is already in the deletion list
C<< $self->{results}{sap_systems} >> or does not exist at all.

=cut

sub get_orphaned_resource_groups ($self) {
    my @sap_kql = _kql_query(
        search_target => 'resourcecontainers',
        name_regex => '^SDAF-OpenQA-sap_system-\d+$');
    my @workload_kql = _kql_query(
        search_target => 'resourcecontainers',
        name_regex => '^SDAF-OpenQA-workload_zone-\d+$');
    my $sap_groups = az_graph_query(statements => \@sap_kql, query => 'data', timeout => '360')->{output};
    my $workload_groups = az_graph_query(statements => \@workload_kql, query => 'data', timeout => '360')->{output};
    # Add 'result' key to the structure
    $_->{result} = undef for @{$sap_groups};
    $_->{result} = undef for @{$workload_groups};

    my $retention_sec = $self->{openqa}{retention_sec};

    # Mark all 'sap_systems' RG for deletion
    $self->{results}{sap_systems} = [map { _time_test($_->{openqa_created_date}, $retention_sec) ? $_ : () } @{$sap_groups}];

    for my $group (@{$workload_groups}) {
        my $deployment_id = $group->{deployment_id};
        next unless _time_test($group->{openqa_created_date}, $retention_sec);
        # Add workload zone if its 'sap_systems' RG is marked for deletion or does not exist at all
        next unless (grep { $_->{deployment_id} eq $deployment_id } @{$self->{results}{sap_systems}})
          or not(grep { $_->{deployment_id} eq $deployment_id } @{$sap_groups});
        push @{$self->{results}{workload_zones}}, $group;
    }
}

=head2 get_orphaned_resources

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_resources();

Queries for all orphaned SDAF deployer VM resources not meeting retention criteria.

=cut

sub get_orphaned_resources ($self) {
    (my $name_query = generate_deployer_name()) =~ s/^\d+-//;
    my @kql = _kql_query(search_target => 'Resources', name_regex => "^\\d+-$name_query");
    my $resources = az_graph_query(statements => \@kql, query => 'data', timeout => '360')->{output};
    # Add 'result' key to the structure
    $_->{result} = undef for @{$resources};
    my $retention_sec = $self->{openqa}{retention_sec};

    # Mark all found resources for deletion
    $self->{results}{deployer_vms} = [map { _time_test($_->{openqa_created_date}, $retention_sec) ? $_ : () } @{$resources}];
}

=head2 get_orphaned_secrets

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_secrets();

Searches keyvaults provided by B<$args{keyvaults}> for secrets meeting orphaned criteria.
Secrets must match name pattern <ENV>-<Region short>-<test_id>-<client_secret|subscription_id|client_id> and being updated
before retention period.

=over

=item * B<keyvaults>: B<ARRAYREF> of key vaults to search

=back
=cut

sub get_orphaned_secrets ($self) {
    #[?attributes.created < '2026-11-09T03:37:52'   && (ends_with(name,'-client-id') || ends_with(name,'-client-secret') || ends_with(name,'-subscriptiond'))]
    my $retention_sec = $self->{openqa}{retention_sec};
    #my $query = join(' ', '');
}

=head2 destroy_orphaned_groups

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->destroy_orphaned_groups();

Destroys all 'sap_system' and 'workload_zone' resource groups which were marked as orphaned
by `get_orphaned_resource_groups()`. If 'sap_system' group fails to be deleted
corresponding 'workload_zone' deletion is skipped to avoid unnecessary failure.
With OpenQA setting 'SDAF_CLEANUP_DRYRUN' enabled, no resource group is deleted.

=cut

sub destroy_orphaned_groups ($self) {
    my @sap_systems = @{$self->{results}{sap_systems}};
    my @workload_zones = @{$self->{results}{workload_zones}};

    for my $group (@sap_systems, @workload_zones) {
        # Do not destroy group which have already been processed
        next if $group->{result};
        my $rc = get_var('SDAF_CLEANUP_DRYRUN') ? 0 :
          az_group_delete(name => $group->{name}, timeout => '600')->{rc};

        $group->{result} = $rc ? 'failed' : 'deleted';
        next unless $rc;

        # Set workload zone group with same ID to 'skipped' upon sap_systems failure
        # Destroy attempt would result in failure
        next unless grep { $_ == $group } @sap_systems;
        for my $zone (@workload_zones) {
            $zone->{result} = 'skipped' if $zone->{deployment_id} eq $group->{deployment_id};
        }
    }
}

=head2 destroy_orphaned_resources

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->destroy_orphaned_resources();

Destroys all Deployer VM resources marked as orphaned. Resources are destroyed always in a batch according to
a resource group they belong to.
With OpenQA setting 'SDAF_CLEANUP_DRYRUN' enabled, no resource group is deleted.

=cut

sub destroy_orphaned_resources ($self) {
    my %grouped_resources;
    # lc() - Azure resource group names are case-insensitive.
    # Azure can report the same group with different letter case.
    push @{$grouped_resources{lc($_->{resourceGroup})}}, $_ for @{$self->{results}{deployer_vms}};
    my $retries = 5;
    my $rc = undef;
    for my $resource_group (keys %grouped_resources) {
        my $resources = $grouped_resources{$resource_group};
        for my $attempt (1 .. $retries) {
            record_info("Attempt #$attempt", "Resource group: $resource_group");
            if (get_var('SDAF_CLEANUP_DRYRUN')) {
                $rc = 0;
            }
            else {
                $rc = az_resource_delete(
                    resource_group => $resource_group,
                    ids => join(' ', map { $_->{id} } @{$resources}),
                    verbose => 'yes',
                    timeout => '600');
            }
            last unless $rc;
            sleep 30 if $attempt < $retries;    # Avoid command spamming
        }
        $_->{result} = $rc ? 'failed' : 'deleted' for @{$resources};
    }
}

=head2 get_orphaned_tfstate_files

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->get_orphaned_tfstate_files(storage_accounts => ['account1', 'account2']);

Finds orphaned SDAF tfstate blobs in the 'tfstate' container of each storage account.
A blob is orphaned if all conditions are true:

=over

=item * The blob name matches C<< <ENV>-<region_short>-<test_id>-(INFRASTRUCTURE|SID).terraform.tfstate >>.
Deployer and library state files do not match.

=item * The blob is older than the retention time.

=item * No existing VM in the current subscription has the tag 'deployment_id' equal to the test ID from the blob name.

=item * The blob has no active lease (Terraform state lock).

=back

Orphaned blobs are stored in C<< $self->{results}{tfstate_files} >>.
Croaks if the argument B<storage_accounts> is not an ARRAY ref.

=over

=item * B<storage_accounts>: Names of the storage accounts to search. ARRAY ref.

=back

=cut

sub get_orphaned_tfstate_files ($self, %args) {
    croak 'Missing mandatory argument: <storage_accounts>' unless ref($args{storage_accounts}) eq 'ARRAY';
    my $retention_sec = $self->{openqa}{retention_sec};

    my $vm_ids = az_vm_list(query => '[?tags.deployment_id].tags.deployment_id');

    for my $account (@{$args{storage_accounts}}) {
        my $blobs = az_storage_blob_list(
            container_name => 'tfstate',
            storage_account_name => $account,
            query => '[].{name:name, creationTime:properties.creationTime, leaseState:properties.lease.state}',
            timeout => '300');

        for my $blob (@{$blobs}) {
            next unless $blob->{name} =~ /^[A-Z]{3}-[A-Z]{4}-([0-9]+)-(?:INFRASTRUCTURE|SID)\.terraform\.tfstate$/;
            my $test_id = $1;    # $1 = id captured from regex
            next if grep { $_ eq $test_id } @{$vm_ids};
            next unless _time_test($blob->{creationTime}, $retention_sec);
            next if grep { $_ eq ($blob->{leaseState} // '') } qw(leased breaking);
            push @{$self->{results}{tfstate_files}}, {
                name => $blob->{name},
                storage_account => $account,
                deployment_id => $test_id,
                creationTime => $blob->{creationTime},
                result => undef
            };
        }
    }
}

=head2 destroy_orphaned_tfstate_files

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->destroy_orphaned_tfstate_files();

Deletes all tfstate blobs marked as orphaned by C<get_orphaned_tfstate_files()>.
Sets the result of each blob to 'deleted' or 'failed'. Blobs which already have a result are skipped.
With OpenQA setting 'SDAF_CLEANUP_DRYRUN' enabled, no blob is deleted.

=cut

sub destroy_orphaned_tfstate_files ($self) {
    for my $file (@{$self->{results}{tfstate_files}}) {
        next if $file->{result};
        my $rc = get_var('SDAF_CLEANUP_DRYRUN') ? 0 :
          az_storage_blob_delete(
            container_name => 'tfstate',
            storage_account_name => $file->{storage_account},
            name => $file->{name},
            timeout => '300',
            failok => 1);
        $file->{result} = $rc ? 'failed' : 'deleted';
    }
}

=head2 _update_summary

    $self->_update_summary();

Counts resources in all categories of C<< $self->{results} >> and writes the counters
into C<< $self->{summary} >>.

=over

=item * B<found>: All resources marked as orphaned

=item * B<deleted>: Resources with result 'deleted'

=item * B<failed>: Resources with result 'failed'

=item * B<skipped>: Resources with result 'skipped'

=back

=cut

sub _update_summary ($self) {
    my @groups = map { @{$self->{results}{$_}} } keys(%{$self->{results}});
    my %count = (deleted => 0, failed => 0, skipped => 0);
    $count{$_->{result}}++ foreach grep { defined($_->{result}) } @groups;

    $self->{summary} = {
        found => scalar(@groups),
        deleted => $count{deleted},
        failed => $count{failed},
        skipped => $count{skipped}
    };
}

=head2 export_cleanup_report

    my $cleanup_result = sles4sap::sap_deployment_automation_framework::subscription_cleanup->new();
    $cleanup_result->export_cleanup_report();

Updates summary counter to keep data up to date.
Converts report data structure to json and uploads it as a log file.

=cut

sub export_cleanup_report ($self) {
    my $tmp_log = '/tmp/cleanup_result.json';
    $self->_update_summary();
    write_sut_file($tmp_log, encode_json({%$self}));
    upload_logs($tmp_log);
    assert_script_run("rm $tmp_log");
}

1;
