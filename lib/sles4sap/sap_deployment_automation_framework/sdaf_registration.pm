# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
# Maintainer: QE-SAP <qe-sap@suse.de>

package sles4sap::sap_deployment_automation_framework::sdaf_registration;

use Mojo::Base -base, -signatures;
use testapi;
use Carp qw(croak);

=head1 SYNOPSIS

Class holding the registration state of the system the test is currently connected to.
It runs registration related commands, stores their return codes and outputs and evaluates the results.

B<Usage example:>
C<use sles4sap::sap_deployment_automation_framework::sdaf_registration;>
C<my $registration = sles4sap::sap_deployment_automation_framework::sdaf_registration->new();>

=cut

=head1 ATTRIBUTES

=head2 registration_data

B<HASHREF> with one entry per check. Each instance has its own copy.
Every entry is a B<HASHREF> with following keys:

=over

=item * B<description>: What the check shows.

=item * B<command>: Command executed on the connected system.

=item * B<timeout>: Time in seconds after which the command is stopped on the connected system.

=item * B<rc>: Return code of the command. Default: B<undef> (not collected).

=item * B<cmd_out>: Output of the command, B<STDOUT> and B<STDERR> combined. Default: B<undef> (not collected).

=item * B<state>: Result of the evaluation: B<1> passed, B<0> failed. Default: B<undef> (not evaluated or data missing).

=back

=cut

has registration_data => sub {
    {
        zypper_lr => {
            description => 'List of repositories configured on the system',
            rc => undef,
            cmd_out => undef,
            state => undef,
            command => 'sudo zypper lr',
            timeout => 120
        },
        suseconnect => {
            description => 'Registration status of installed products',
            rc => undef,
            cmd_out => undef,
            state => undef,
            command => 'sudo SUSEConnect -s',
            timeout => 120
        },
        guestregister_state => {
            description => 'State of guestregister.service (exit code 0 means the service failed)',
            rc => undef,
            cmd_out => undef,
            state => undef,
            command => 'sudo systemctl is-failed guestregister.service',
            timeout => 60
        },
        guestregister_journal => {
            description => 'Log of guestregister.service since last boot',
            rc => undef,
            cmd_out => undef,
            state => undef,
            command => 'sudo journalctl --no-pager -b -u guestregister.service',
            timeout => 60
        },
        zypper_ref => {
            description => 'Refresh of all enabled repositories',
            rc => undef,
            cmd_out => undef,
            state => undef,
            command => 'sudo zypper --non-interactive --gpg-auto-import-keys refresh',
            timeout => 300
        },
    }
};

=head2 _collect_data

    $registration->_collect_data();

Executes every command defined in C<registration_data> on the connected system, in alphabetical order of the keys.
Stores the output (B<STDOUT> and B<STDERR> combined) in B<cmd_out> and the return code in B<rc>
of each entry. A failing command does not stop the test.
Each command is stopped on the connected system after a soft timeout using the C<timeout> command.
The return code is then B<124>. If the command is still running after a short delay, it is killed
and the return code is B<137>.
Croaks if the return code is not found in the output of a command.

=cut

sub _collect_data ($self) {
    my $rc_marker = '==RC==';
    for my $name (sort keys %{$self->registration_data}) {
        my $data = $self->registration_data->{$name};
        my $soft_timeout = 5;
        my $hard_timeout = $soft_timeout + $data->{timeout} + 5;
        my $timeout_cmd = "timeout -k $soft_timeout $data->{timeout}";
        # script_output runs the script with 'bash -e'. Without 'set +e' the script would stop at a failing command.
        my $script = join("\n", 'set +e', "$timeout_cmd $data->{command} 2>&1", "echo \"$rc_marker\$?\"");
        my $output = script_output($script, proceed_on_failure => 1, timeout => $hard_timeout);
        croak "Return code not found in output of '$data->{command}':\n$output"
          unless $output =~ s/\n?\Q$rc_marker\E(\d+)\s*\z//;
        $data->{rc} = $1;
        $data->{cmd_out} = $output;
    }
}

=head2 _present_data

    $registration->_present_data();

Shows all data from C<registration_data> in one B<record_info> titled B<REG STATE>.
Each check has its own section with description, command, return code, state and output.
Values which were not collected yet are shown as B<not collected>.
State is shown as B<passed>, B<failed> or B<not evaluated>.

=cut

sub _present_data ($self) {
    my @sections;
    for my $name (sort keys %{$self->registration_data}) {
        my $data = $self->registration_data->{$name};
        (my $title = $name) =~ s/_/ /g;
        push @sections, join("\n",
            "###### $title ######",
            "description: $data->{description}",
            "cmd: $data->{command}",
            'rc: ' . ($data->{rc} // 'not collected'),
            'state: ' . ($data->{state} ? 'passed' : defined $data->{state} ? 'failed' : 'not evaluated'),
            'output:',
            $data->{cmd_out} // 'not collected');
    }
    record_info('REG STATE', join("\n\n", @sections));
}

=head2 _evaluate_data

    $registration->_evaluate_data();

Evaluates collected B<rc> and B<cmd_out> of each check in C<registration_data> and sets its B<state>:
B<1> if the check passed, B<0> if it failed. B<state> stays B<undef> if B<rc> or B<cmd_out> was not collected.
Criteria for passing:

=over

=item * B<zypper_lr>: B<rc> is 0 and at least one repository is listed.

=item * B<zypper_ref>: B<rc> is 0.

=item * B<suseconnect>: B<rc> is 0, B<Not Registered> is not present and B<Registered> is present.

=item * B<guestregister_state>: the service state is B<active> or B<inactive>. B<rc> is not checked,
because C<systemctl is-failed> returns 0 only if the service B<is> failed.

=item * B<guestregister_journal>: B<rc> is 0. The output is collected for troubleshooting.

=back

Croaks if a check is missing `state` data.

=cut

sub _evaluate_data ($self) {
    my %criteria = (
        zypper_lr => sub ($data) { $data->{rc} == 0 and $data->{cmd_out} =~ /^\s*\d+\s*\|/m },
        zypper_ref => sub ($data) { $data->{rc} == 0 },
        suseconnect => sub ($data) {
            $data->{rc} == 0 and $data->{cmd_out} !~ /Not Registered/ and $data->{cmd_out} =~ /Registered/;
        },
        guestregister_state => sub ($data) { $data->{cmd_out} =~ /^(active|inactive)$/ },
        guestregister_journal => sub ($data) { $data->{rc} == 0 },
    );

    for my $name (sort keys %{$self->registration_data}) {
        my $data = $self->registration_data->{$name};
        croak "No criteria defined for check '$name'" unless $criteria{$name};
        $data->{state} = undef;
        next unless defined $data->{rc} and defined $data->{cmd_out};
        $data->{state} = $criteria{$name}->($data) ? 1 : 0;
    }
}

=head2 is_registered

    $registration->is_registered([quiet => 1]);

Checks if system registration is working.
Collects data from the connected system, evaluates it and shows the result in B<record_info> B<REG STATE>.
Returns B<1> (true) if all checks passed, B<0> (false) if system shows signs of registration problems.
A check with missing data (B<state> is B<undef>) counts as not passed.
Croaks if the return code is not found in the output of a command or if a check has no criteria defined.

=over

=item * B<quiet>: Do not show B<record_info> B<REG STATE>. Boolean. Default: B<0>

=back

=cut

sub is_registered ($self, %args) {
    $self->_collect_data();
    $self->_evaluate_data();
    $self->_present_data() unless $args{quiet};
    for my $data (values %{$self->registration_data}) {
        return 0 unless $data->{state};
    }
    return 1;
}

=head2 registercloudguest_clean

    $registration->registercloudguest_clean([quiet => 1, retry => 3, sudo => 1, dies_ok => 1]);

Runs C<registercloudguest --clean> on the connected system. Repeats until the command returns B<0>.
Waits a few seconds between attempts. Only the return code is checked.
Returns B<1> (true) if the cleanup succeeded.
If all attempts failed, returns B<0> (false) when B<dies_ok> is set. Otherwise croaks with
C<Registration cleanup attempts failed after $retry attempts with RC $rc>.
B<$rc> is the return code of the last attempt.

=over

=item * B<quiet>: Passed to C<script_run>. Boolean. Default: B<0>

=item * B<retry>: Maximum number of attempts. Integer. Default: B<3>

=item * B<sudo>: Run the command with C<sudo>. Boolean. Default: B<0>

=item * B<dies_ok>: Return B<0> instead of croaking if all attempts failed. Boolean. Default: B<0>

=back

=cut

sub registercloudguest_clean ($self, %args) {
    my $retries = $args{retry} // 3;
    my $command = join(' ', $args{sudo} ? 'sudo' : (), 'registercloudguest --clean');
    my $rc;
    for my $attempt (1 .. $retries) {
        $rc = script_run($command, timeout => 180, quiet => $args{quiet});
        return 1 if $rc == 0;
        sleep 5 if $attempt < $retries;
    }
    return 0 if $args{dies_ok};
    croak "Registration cleanup attempts failed after $retries attempts with RC $rc\nCheck command output for details.";
}

=head2 registration_repair

    $registration->registration_repair([retries => 5, sleep => 30, sudo => 1]);

Repairs broken registration of the connected system. Does nothing if L</is_registered> passes.
Otherwise cleans the existing registration, registers the system again and checks the result.
Restarts C<guestregister.service> after the registration if its state check did not pass, so its state
shows the result of a new run and an old failure does not break the check. Repeats until the registration works or the attempts run out.
Does not die if the registration cannot be repaired, the caller decides what to do.
Returns B<1> (true) if the system is registered, B<0> (false) if the repair was not successful.

=over

=item * B<retries>: Maximum number of repair attempts. Integer. Default: B<5>

=item * B<sleep>: Seconds to wait after each attempt, before the registration is checked. Integer. Default: B<30>

=item * B<sudo>: Run the registration commands with C<sudo>. Boolean. Default: B<0>

=back

=cut

sub registration_repair ($self, %args) {
    my $retries = $args{retries} // 5;
    my $sleep = $args{sleep} // 30;
    my $reg_command = join(' ', $args{sudo} ? 'sudo' : (), 'registercloudguest --force-new');
    my $reg_service_restart = join(' ', $args{sudo} ? 'sudo' : (), 'systemctl restart guestregister.service');

    my $attempt = 0;
    while (!$self->is_registered) {
        return 0 if ++$attempt > $retries;
        $self->registercloudguest_clean(sudo => $args{sudo}, dies_ok => 1);
        script_run($reg_command, timeout => 180);
        script_run($reg_service_restart, timeout => 180) unless $self->registration_data->{guestregister_state}{state};
        sleep $sleep;
    }
    return 1;
}

1;
