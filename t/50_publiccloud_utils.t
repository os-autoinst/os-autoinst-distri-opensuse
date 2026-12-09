use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::MockObject;
use Test::Exception;
use Test::Warnings;
use testapi 'set_var';

# Import publiccloud::utils so the functions under test are called by their
# imported (unqualified) names. This implicitly exercises the module's export
# boundary: exported helpers resolve here without a package prefix, while
# non-exported helpers must still be called fully-qualified.
use publiccloud::utils;

sub _unset { for my $k (@_) { set_var($k, undef) } }

# --- export boundary ----------------------------------------------------------
#
# Calling exported helpers unqualified below only works if they are actually
# exported. Assert the boundary explicitly so an accidental change to @EXPORT
# is caught here rather than as a confusing "Undefined subroutine" failure.
subtest '[export boundary] exported vs internal helpers' => sub {
    for my $exported (qw(
        is_byos is_ondemand is_ec2 is_ec2_xen is_azure is_gce
        is_container_host is_hardened is_cloudinit_supported
        get_python_exec get_ssh_key_algo get_ssh_private_key_path pc_data_url
        additional_repos calculate_custodian_ttl check_dns rotate_cloudregister_log
        CLOUDREGISTER_ARCHIVE
        )) {
        ok(__PACKAGE__->can($exported), "$exported is exported into caller");
    }

    # Internal helpers are intentionally NOT exported; they must be reached via
    # the fully-qualified name only.
    for my $internal (qw(venv_generate_runner_script)) {
        ok(!__PACKAGE__->can($internal), "$internal is not exported");
        ok(publiccloud::utils->can($internal), "$internal exists in the module");
    }
};

# --- provider / flavor predicates ---------------------------------------------

subtest '[is_byos]' => sub {
    set_var('PUBLIC_CLOUD', 1);

    set_var('FLAVOR', 'SLES-15-SP6-BYOS');
    ok is_byos(), 'BYOS detected (upper)';

    set_var('FLAVOR', 'sles-something-byos');
    ok is_byos(), 'BYOS detected (lower, /byos/i)';

    set_var('FLAVOR', 'SLES-15-SP6-On-Demand');
    ok !is_byos(), 'not BYOS when FLAVOR lacks token';

    set_var('PUBLIC_CLOUD', 0);
    ok !is_byos(), 'not BYOS outside public cloud';

    _unset(qw/PUBLIC_CLOUD FLAVOR/);
};

subtest '[is_ondemand]' => sub {
    set_var('PUBLIC_CLOUD', 1);

    set_var('FLAVOR', 'On-Demand-ish');
    ok is_ondemand(), 'on-demand when not BYOS';

    set_var('FLAVOR', 'BYOS');
    ok !is_ondemand(), 'not on-demand when BYOS';

    set_var('PUBLIC_CLOUD', 0);
    ok !is_ondemand(), 'not on-demand outside public cloud';

    _unset(qw/PUBLIC_CLOUD FLAVOR/);
};

subtest '[provider checks]' => sub {
    set_var('PUBLIC_CLOUD', 1);

    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    ok is_ec2(), 'EC2 true';
    ok !is_azure(), 'AZURE false';
    ok !is_gce(), 'GCE false';

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    ok is_azure(), 'AZURE true';
    ok !is_ec2(), 'EC2 false';
    ok !is_gce(), 'GCE false';

    set_var('PUBLIC_CLOUD_PROVIDER', 'GCE');
    ok is_gce(), 'GCE true';
    ok !is_ec2(), 'EC2 false';
    ok !is_azure(), 'AZURE false';

    set_var('PUBLIC_CLOUD', 0);
    ok !is_ec2(), 'EC2 false when not public cloud';
    ok !is_azure(), 'AZURE false when not public cloud';
    ok !is_gce(), 'GCE false when not public cloud';

    _unset(qw/PUBLIC_CLOUD PUBLIC_CLOUD_PROVIDER/);
};

subtest '[flavor flags] CHOST & Hardened' => sub {
    set_var('PUBLIC_CLOUD', 1);

    set_var('FLAVOR', 'SLE-CHOST-15-SP6');
    ok is_container_host(), 'CHOST detected';

    set_var('FLAVOR', 'SLE-Hardened-15-SP6');
    ok is_hardened(), 'Hardened detected';

    set_var('FLAVOR', 'SLE-Whatever');
    ok !is_container_host(), 'CHOST not detected';
    ok !is_hardened(), 'Hardened not detected';

    set_var('PUBLIC_CLOUD', 0);
    set_var('FLAVOR', 'SLE-CHOST-15-SP6');
    ok !is_container_host(), 'CHOST requires public cloud';
    set_var('FLAVOR', 'SLE-Hardened-15-SP6');
    ok !is_hardened(), 'Hardened requires public cloud';

    _unset(qw/PUBLIC_CLOUD FLAVOR/);
};

subtest '[is_cloudinit_supported]' => sub {
    set_var('PUBLIC_CLOUD', 1);
    set_var('DISTRI', 'sle');

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    ok is_cloudinit_supported(), 'AZURE + sle => supported';

    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    ok is_cloudinit_supported(), 'EC2 + sle => supported';

    set_var('PUBLIC_CLOUD_PROVIDER', 'GCE');
    ok !is_cloudinit_supported(), 'GCE + sle => not supported';

    set_var('DISTRI', 'sle-micro');

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    ok !is_cloudinit_supported(), 'AZURE + sle-micro => NOT supported';

    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    ok !is_cloudinit_supported(), 'EC2 + sle-micro => NOT supported';

    set_var('PUBLIC_CLOUD', 0);
    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    ok !is_cloudinit_supported(), 'not public cloud => NOT supported';

    _unset(qw/PUBLIC_CLOUD PUBLIC_CLOUD_PROVIDER DISTRI/);
};

subtest '[is_ec2_xen] instance type matching' => sub {
    set_var('PUBLIC_CLOUD', 1);
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');

    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 't2.micro');
    ok is_ec2_xen(), 't2 is Xen-based';
    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 'm4.large');
    ok is_ec2_xen(), 'm4 is Xen-based';
    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 'm5.large');
    ok !is_ec2_xen(), 'm5 is Nitro (not Xen)';
    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 'c6g.large');
    ok !is_ec2_xen(), 'c6g is Nitro (not Xen)';

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 't2.micro');
    ok !is_ec2_xen(), 'not Xen when provider is not EC2';

    # When PUBLIC_CLOUD is not defined the run is not a public cloud run,
    # so the predicate must be false regardless of provider/instance type.
    _unset('PUBLIC_CLOUD');
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    set_var('PUBLIC_CLOUD_INSTANCE_TYPE', 't2.micro');
    ok !is_ec2_xen(), 'not Xen when PUBLIC_CLOUD is undefined';

    _unset(qw/PUBLIC_CLOUD PUBLIC_CLOUD_PROVIDER PUBLIC_CLOUD_INSTANCE_TYPE/);
};

# --- pure helpers -------------------------------------------------------------

subtest '[get_python_exec] default version' => sub {
    like(get_python_exec(), qr{^python\d+\.\d+$}, 'returns pythonXX.YY');
};

subtest '[get_ssh_private_key_path] depends on provider/LTP' => sub {
    set_var('PUBLIC_CLOUD', 1);

    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    is(get_ssh_private_key_path(), '~/.ssh/id_rsa', 'azure uses rsa');

    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    set_var('PUBLIC_CLOUD_LTP', undef);
    is(get_ssh_private_key_path(), '~/.ssh/id_ed25519', 'ec2 uses ed25519');

    # rsa is only forced for azure/LTP; any other (even unknown) provider
    # falls through to ed25519, so the value here is not EC2-specific.
    set_var('PUBLIC_CLOUD_PROVIDER', 'DONALDUCK');
    is(get_ssh_private_key_path(), '~/.ssh/id_ed25519', 'non-azure provider uses ed25519');

    set_var('PUBLIC_CLOUD_LTP', 1);
    is(get_ssh_private_key_path(), '~/.ssh/id_rsa', 'LTP forces rsa');

    _unset(qw/PUBLIC_CLOUD PUBLIC_CLOUD_PROVIDER PUBLIC_CLOUD_LTP/);
};

subtest '[get_ssh_key_algo] PUBLIC_CLOUD_SSH_KEY_ALGO overrides the default' => sub {
    set_var('PUBLIC_CLOUD', 1);

    # Unset and empty behave alike: fall back to the provider/LTP default.
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    set_var('PUBLIC_CLOUD_SSH_KEY_ALGO', undef);
    is(get_ssh_key_algo(), 'ed25519', 'unset falls back to the default');
    set_var('PUBLIC_CLOUD_SSH_KEY_ALGO', '');
    is(get_ssh_key_algo(), 'ed25519', 'empty string falls back to the default');

    # The override wins over the ed25519 default ...
    set_var('PUBLIC_CLOUD_SSH_KEY_ALGO', 'rsa');
    is(get_ssh_key_algo(), 'rsa', 'rsa override on a ed25519-by-default provider');
    is(get_ssh_private_key_path(), '~/.ssh/id_rsa', 'key path follows the override');

    # ... over the azure rsa default ...
    set_var('PUBLIC_CLOUD_PROVIDER', 'AZURE');
    set_var('PUBLIC_CLOUD_SSH_KEY_ALGO', 'ed25519');
    is(get_ssh_key_algo(), 'ed25519', 'ed25519 override beats the azure rsa default');
    is(get_ssh_private_key_path(), '~/.ssh/id_ed25519', 'key path follows the override');

    # ... and over the LTP rsa default.
    set_var('PUBLIC_CLOUD_PROVIDER', 'EC2');
    set_var('PUBLIC_CLOUD_LTP', 1);
    is(get_ssh_key_algo(), 'ed25519', 'ed25519 override beats the LTP rsa default');
    _unset(qw/PUBLIC_CLOUD_LTP/);

    # Anything else is a hard error: a silently wrong algorithm would only
    # surface much later as an unexplained ssh timeout. The match is
    # case-sensitive on purpose, so the setting has exactly one spelling.
    for my $bogus (qw(dsa ecdsa id_rsa 1 ED25519 RSA Rsa)) {
        set_var('PUBLIC_CLOUD_SSH_KEY_ALGO', $bogus);
        throws_ok { get_ssh_key_algo() } qr/Unsupported PUBLIC_CLOUD_SSH_KEY_ALGO/, "'$bogus' is rejected";
    }

    _unset(qw/PUBLIC_CLOUD PUBLIC_CLOUD_PROVIDER PUBLIC_CLOUD_LTP PUBLIC_CLOUD_SSH_KEY_ALGO/);
};

subtest '[pc_data_url] github/gitlab/gitea URL conversion' => sub {
    set_var('TEST_GIT_HASH', 'abc123');

    set_var('TEST_GIT_URL', 'git@github.com:foo/bar.git');
    is(pc_data_url('x/y.sh'),
        'https://github.com/foo/bar/raw/abc123/data/x/y.sh', 'github ssh url converted');

    set_var('TEST_GIT_URL', 'https://gitlab.suse.de/foo/bar.git');
    is(pc_data_url('x/y.sh'),
        'https://gitlab.suse.de/foo/bar/-/raw/abc123/x/y.sh', 'gitlab url converted');

    set_var('TEST_GIT_URL', 'https://src.suse.de/foo/bar');
    is(pc_data_url('x/y.sh'),
        'https://src.suse.de/foo/bar/src/commit/abc123/x/y.sh', 'gitea fallback');

    _unset(qw/TEST_GIT_URL TEST_GIT_HASH/);
};

subtest '[additional_repos] xfs repo composition' => sub {
    set_var('PUBLIC_CLOUD_XFS', undef);
    my @none = additional_repos();
    is(scalar @none, 0, 'no extra repos without PUBLIC_CLOUD_XFS');

    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    # plain is_sle() true, but version-qualified is_sle(">=16.0") false => SLE prefix
    $utils->redefine(is_sle => sub { return @_ ? 0 : 1 });
    $utils->redefine(is_sle_micro => sub { 0 });
    set_var('PUBLIC_CLOUD_XFS', 1);
    set_var('VERSION', '15-SP6');
    my @repos = additional_repos();
    is(scalar @repos, 1, 'one repo added for xfs');
    like($repos[0], qr{QA:/Head/SLE-15-SP6/}, 'repo path uses SLE prefix and version');

    _unset(qw/PUBLIC_CLOUD_XFS VERSION/);
};

subtest '[register_addons_in_pc] discriminates the no-enabled-repos cause' => sub {
    # poo#205965
    my $zypper = Test::MockModule->new('publiccloud::zypper', no_auto => 1);
    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    $utils->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)) });
    set_var('SCC_ADDONS', '');

    my $output;
    my $mock_instance = sub {
        my $inst = Test::MockObject->new;
        $inst->mock(username => sub { 'susetest' });
        $inst->mock(public_ip => sub { '1.2.3.4' });
        $inst->mock(ssh_script_output => sub {
                my (undef, %args) = @_;
                return $args{cmd} =~ /SUSEConnect/ ? ($output // '') : '';
        });
        return $inst;
    };

    $zypper->redefine(pc_refresh => sub { return publiccloud::zypper::EXIT_OK });
    lives_ok { register_addons_in_pc($mock_instance->()) } 'EXIT_OK does not die';

    $zypper->redefine(pc_refresh => sub { return publiccloud::zypper::EXIT_NO_REPOS });
    $output = "SLES15-SP6-x86_64 is not managed by SUSEConnect (Not Registered)\n";
    throws_ok {
        register_addons_in_pc($mock_instance->());
    }
    qr/not registered/, 'unregistered system is named as the cause';
    unlike($@, qr/bsc#1245651/, 'the unregistered case does not claim to be bsc#1245651');

    $output = "SUSE Linux Enterprise Server 15 SP6 x86_64 (Activated)\n";
    throws_ok {
        register_addons_in_pc($mock_instance->());
    }
    qr/registered system \(bsc#1245651\)/, 'registered system is named as the cause';

    _unset(qw/SCC_ADDONS/);
};

subtest '[is_undetermined_registration] bsc#1275998 log pair' => sub {
    my $log = '';
    my $mock_instance = sub {
        my $inst = Test::MockObject->new;
        $inst->mock(ssh_script_run => sub {
                my (undef, $cmd) = @_;
                return ($log =~ /undetermined/ ? 0 : 1) if $cmd =~ /grep -qE/;
                return ($log =~ /Registration failed/ ? 0 : 1) if $cmd =~ /grep -qF/;
                return 1;
        });
        return $inst;
    };

    $log = "Registration of sle-module-containers/15.7/x86_64 succeeded\n";
    ok(!publiccloud::utils::is_undetermined_registration($mock_instance->()), 'clean registration is not the bug');
    $log = "Module registration status for sle-module-containers/15.7/x86_64 undetermined\n";
    ok(!publiccloud::utils::is_undetermined_registration($mock_instance->()), 'undetermined alone is not the bug');
    $log = "Registration failed(repository), see /var/log/cloudregister for details\n";
    ok(!publiccloud::utils::is_undetermined_registration($mock_instance->()), 'registration failure alone is not the bug');
    $log .= "Module registration status for sle-module-containers/15.7/x86_64 undetermined\n";
    ok(publiccloud::utils::is_undetermined_registration($mock_instance->()), 'the log pair is the bug');
};

subtest '[recover_undetermined_registration] bounded re-registration' => sub {
    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    my @softfails;
    $utils->redefine(record_soft_failure => sub { push @softfails, $_[0] });
    $utils->redefine(record_info => sub { note(join(' ', 'RECORD_INFO -->', @_)) });
    $utils->redefine(is_byos => sub { 0 });
    set_var('SCC_REGCODE', 'regcode');

    my ($log, $status, $drop_pair) = ('', 'Not Registered', 0);
    my (@registers, @uploads);
    my $mock_instance = sub {
        my $inst = Test::MockObject->new;
        $inst->mock(ssh_script_run => sub {
                my (undef, @a) = @_;
                my $cmd = @a == 1 ? $a[0] : $a[1];    # positional or (cmd => ...)
                return ($log =~ /undetermined/ ? 0 : 1) if $cmd =~ /grep -qE/;
                return ($log =~ /Registration failed/ ? 0 : 1) if $cmd =~ /grep -qF/;
                return 1 if $cmd =~ /test -s/;
                push @registers, $cmd;
                $log = '' if $drop_pair;
                return 0;
        });
        $inst->mock(ssh_script_output => sub { return $status });
        $inst->mock(upload_log => sub { my (undef, undef, %args) = @_; push @uploads, $args{log_name}; return 0 });
        return $inst;
    };

    $log = "Registration of sle-module-containers/15.7/x86_64 succeeded\n";
    publiccloud::utils::recover_undetermined_registration($mock_instance->());
    is(scalar @softfails, 0, 'no soft failure without the log pair');
    is(scalar @registers, 0, 'no re-registration without the log pair');

    $log = "Module registration status for sle-module-containers/15.7/x86_64 undetermined\nRegistration failed(repository)\n";
    $status = 'Activated';
    lives_ok { publiccloud::utils::recover_undetermined_registration($mock_instance->()) } 'recovers on the first attempt';
    is(scalar @softfails, 1, 'exactly one soft failure recorded');
    is(scalar @registers, 2, 'registration is reset and run again');
    is(scalar @uploads, 1, 'the broken log of the attempt is uploaded');
    like($registers[0], qr/^sudo registercloudguest --clean$/, 'registration is reset before the retry');
    like($registers[1], qr/^sudo registercloudguest /, 'system is registered again');
    unlike($registers[1], qr/--force-new|--smt-/, 'no --force-new and no SMT flags by default');

    set_var($_, 'value') for qw(PUBLIC_CLOUD_SMT_IP PUBLIC_CLOUD_SMT_FQDN PUBLIC_CLOUD_SMT_FP);
    @softfails = @registers = @uploads = ();
    publiccloud::utils::recover_undetermined_registration($mock_instance->());
    like($registers[1], qr/--smt-ip value --smt-fqdn value --smt-fp value/, 'SMT flags are passed to the retry');
    _unset(qw/PUBLIC_CLOUD_SMT_IP PUBLIC_CLOUD_SMT_FQDN PUBLIC_CLOUD_SMT_FP/);

    @softfails = @registers = @uploads = ();
    publiccloud::utils::recover_undetermined_registration($mock_instance->(), program => 'SUSEConnect');
    is(scalar @registers, 1, 'SUSEConnect is run once');
    unlike($registers[0], qr/--clean|--force-new/, 'SUSEConnect gets no registercloudguest options');

    @softfails = @registers = @uploads = ();
    $status = 'Not Registered';
    throws_ok { publiccloud::utils::recover_undetermined_registration($mock_instance->()) } qr/still not registered after 5 attempts/, 'gives up after five attempts';
    is(scalar @registers, 10, 'clean and registration for each of five attempts');

    @softfails = @registers = @uploads = ();
    $drop_pair = 1;
    throws_ok { publiccloud::utils::recover_undetermined_registration($mock_instance->()) } qr/still not registered after 5 attempts/, 'a differently worded failure does not stop the retries';
    is(scalar @registers, 10, 'all attempts are made');
    $drop_pair = 0;
    $log = "Module registration status for sle-module-containers/15.7/x86_64 undetermined\nRegistration failed(repository)\n";

    @softfails = @registers = @uploads = ();
    set_var('PUBLIC_CLOUD_REGISTRATION_ATTEMPTS', 2);
    throws_ok { publiccloud::utils::recover_undetermined_registration($mock_instance->()) } qr/still not registered after 2 attempts/, 'PUBLIC_CLOUD_REGISTRATION_ATTEMPTS bounds the retries';
    is(scalar @registers, 4, 'clean and registration for each of two attempts');
    _unset(qw/PUBLIC_CLOUD_REGISTRATION_ATTEMPTS/);

    _unset(qw/SCC_REGCODE/);
};

subtest '[rotate_cloudregister_log] moves a non-empty log into the archive' => sub {
    my @calls;
    my $rc = 1;
    my $mock_instance = sub {
        my $inst = Test::MockObject->new;
        $inst->mock(ssh_script_run => sub { my (undef, $cmd) = @_; push @calls, $cmd; return $rc; });
        $inst->mock(ssh_assert_script_run => sub { my (undef, $cmd) = @_; push @calls, $cmd; return 0; });
        return $inst;
    };

    rotate_cloudregister_log($mock_instance->());
    is(scalar @calls, 1, 'empty or missing log is not rotated');

    @calls = ();
    $rc = 0;
    rotate_cloudregister_log($mock_instance->());
    is(scalar @calls, 4, 'non-empty log is moved, recreated and archived');
    like($calls[1], qr/sudo mv \/var\/log\/cloudregister \/var\/log\/cloudregister\d+/, 'log is moved aside');
    like($calls[3], qr/sudo tar --append --file=\/var\/log\/cloudregister_logs\.tar/, 'rotated log is archived');
};

subtest '[check_dns] resolv.conf and a host, retries and optional failure' => sub {
    # poo#207630
    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    my @infos;
    $utils->redefine(record_info => sub { push @infos, [@_] });
    my (%rc, @cmds);
    my $inst = Test::MockObject->new;
    my (%retries, %delays);
    $inst->mock(ssh_script_retry => sub {
            my (undef, %args) = @_;
            push @cmds, $args{cmd};
            my $check = $args{cmd} =~ /resolv/ ? 'resolv' : 'getent';
            $retries{$check} = $args{retry};
            $delays{$check} = $args{delay};
            return $rc{$check} // 0;
    });
    $inst->mock(ssh_script_output => sub { my (undef, %args) = @_; push @cmds, $args{cmd}; 'DIAG' });
    my $reset = sub { %rc = @_; @cmds = (); @infos = (); %retries = (); %delays = () };
    # The host check_dns resolves: the setting, or scc.suse.com by default.
    my $host;
    my $expect_host = sub { $host = testapi::get_var('PUBLIC_CLOUD_DNS_CHECK_HOST', 'scc.suse.com') };

    _unset(qw/PUBLIC_CLOUD_DNS_CHECK_HOST/);
    $expect_host->();
    $reset->();
    lives_ok { check_dns($inst) } 'a valid resolv.conf and a resolving default host pass';
    like($cmds[0], qr{/etc/resolv\.conf.*nameserver}, 'resolv.conf is checked for a nameserver');
    is_deeply(\%retries, {resolv => 6, getent => 6}, 'both checks use the default retries');
    is_deeply(\%delays, {resolv => 10, getent => 10}, 'both checks use the default delay');
    ok(grep(/getent ahosts \Q$host\E/, @cmds), 'scc.suse.com is resolved by default');

    $reset->();
    lives_ok { check_dns($inst, retry => 12, delay => 2) } 'custom retry settings are accepted';
    is_deeply(\%retries, {resolv => 12, getent => 12}, 'custom retries apply to both checks');
    is_deeply(\%delays, {resolv => 2, getent => 2}, 'custom delay applies to both checks');

    set_var('PUBLIC_CLOUD_DNS_CHECK_HOST', 'smt.example.org');
    $expect_host->();
    $reset->();
    check_dns($inst);
    ok(grep(/getent ahosts \Q$host\E/, @cmds), 'PUBLIC_CLOUD_DNS_CHECK_HOST overrides the host');

    $reset->(resolv => 1);
    throws_ok { check_dns($inst) } qr{/etc/resolv\.conf}, 'an invalid resolv.conf dies';
    is($infos[0][1], 'DIAG', 'diagnostics are recorded before dying');

    $reset->();
    lives_ok { check_dns($inst) } 'a resolving host passes';
    ok(grep(/getent ahosts \Q$host\E/, @cmds), 'the host is resolved with getent');

    $reset->(getent => 2);
    throws_ok { check_dns($inst) } qr/\Q$host\E did not resolve/, 'a host that never resolves dies';
    ok(grep(/getent ahosts \Q$host\E/, @cmds[1 .. $#cmds]), 'diagnostics include the failed lookup');

    $reset->(resolv => 1);
    lives_ok { check_dns($inst, die => 0) } 'an invalid resolv.conf is non-fatal with die => 0';
    is($infos[0][1], 'DIAG', 'non-fatal resolver failure still records diagnostics');
    like($infos[-1][1], qr{/etc/resolv\.conf}, 'non-fatal resolver failure records its reason');

    $reset->(getent => 2);
    lives_ok { check_dns($inst, die => 0) } 'an unresolved host is non-fatal with die => 0';
    is($infos[0][1], 'DIAG', 'non-fatal lookup failure still records diagnostics');
    like($infos[-1][1], qr/\Q$host\E did not resolve/, 'non-fatal lookup failure records its reason');

    set_var('PUBLIC_CLOUD_DNS_CHECK_HOST', 'x; rm -rf /');
    $reset->();
    throws_ok { check_dns($inst) } qr/not a host name/, 'a setting that is not a host name is refused';
    throws_ok { check_dns($inst, die => 0) } qr/not a host name/, 'die => 0 does not bypass host validation';
    ok(!@cmds, 'nothing runs on the instance for a bad setting');

    _unset(qw/PUBLIC_CLOUD_DNS_CHECK_HOST/);
};

subtest '[ssh_allow_openqa_port_selinux] addresses $instance directly, not the current console' => sub {
    # poo#207027/#206808: must not depend on any interactive console, so it can run before
    # the interactive ssh tunnel exists and any reboot it triggers takes softreboot()'s
    # simple untunneled path instead of the fragile tunneled leave/reconnect dance.
    my $zypper = Test::MockModule->new('publiccloud::zypper', no_auto => 1);
    my @zypper_calls;
    $zypper->redefine(pc_pkg_call => sub {
            my (undef, $cmd) = @_;
            push @zypper_calls, $cmd;
            return 0;
    });
    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    $utils->redefine(is_transactional => sub { 1 });
    set_var('QEMUPORT', 20222);

    my @instance_calls;
    my $inst = Test::MockObject->new;
    $inst->mock(ssh_assert_script_run => sub { my (undef, $cmd) = @_; push @instance_calls, $cmd; return 0; });
    $inst->mock(softreboot => sub { push @instance_calls, 'softreboot' });

    ssh_allow_openqa_port_selinux($inst);

    is(scalar @zypper_calls, 1, 'installs the semanage package via pc_pkg_call (instance-addressed, transactional-aware)');
    like($zypper_calls[0], qr/in policycoreutils-python-utils/, 'installs policycoreutils-python-utils');
    ok((grep { /^sudo semanage port -a -t ssh_port_t -p tcp 20223$/ } @instance_calls), 'labels QEMUPORT+1 via $instance->ssh_assert_script_run, with sudo');
    is((grep { $_ eq 'softreboot' } @instance_calls), 1, 'reboots once (on top of pc_pkg_call\'s own reboot) on a transactional system');

    # idempotent: a second call must not repeat any of the work
    @zypper_calls = ();
    @instance_calls = ();
    ssh_allow_openqa_port_selinux($inst);
    is(scalar @zypper_calls, 0, 'second call is a no-op (package already installed/port already allowed)');
    is(scalar @instance_calls, 0, 'second call does not touch the instance again');

    _unset(qw/QEMUPORT/);
};

subtest '[prepare_ssh_tunnel] patches every sshd config file on the instance' => sub {
    # poo#208953: hardened images set PermitRootLogin/AllowTcpForwarding in an sshd_config.d drop-in
    # that sshd reads before any drop-in the test adds, so the test must edit that file itself.
    my $utils = Test::MockModule->new('publiccloud::utils', no_auto => 1);
    $utils->redefine(assert_script_run => sub { 0 });
    $utils->redefine(record_info => sub { 1 });
    set_var('PUBLIC_CLOUD', 1);
    set_var('DISTRI', 'sle');
    $testapi::username = 'bernhard';
    $testapi::password = 'secret';

    my @cmds;
    my $inst = Test::MockObject->new;
    $inst->mock(ssh_assert_script_run => sub { push @cmds, $_[1]; return 0; });
    $inst->mock(ssh_script_output => sub { '' });
    $inst->mock(wait_for_ssh => sub { 1 });
    $inst->mock(public_ip => sub { '192.0.2.1' });
    $inst->{username} = 'susetest';

    my $find = q(sudo find /etc/ssh -maxdepth 2 -type f -path '/etc/ssh/sshd_config*' -exec sed -i );
    my $root = qr/^\Q$find\E"s\/PermitRootLogin no\/PermitRootLogin prohibit-password\/g" \{\} \+$/;
    my $fwd = qr/^\Q$find\E"\/\^AllowTcpForwarding\/c\\AllowTcpForwarding yes" \{\} \+$/;
    my $dropin = qr/sudo tee \/etc\/ssh\/sshd_config\.d\/10-/;

    for my $case ({version => '15-SP7', flavor => 'GCE-BYOS-Hardened-Incidents', fwd => 1, dropin => 0},
        {version => '16.0', flavor => 'GCE-BYOS-Hardened-Incidents', fwd => 1, dropin => 2},
        {version => '15-SP7', flavor => 'GCE-BYOS-Incidents', fwd => 0, dropin => 0},
        {version => '16.0', flavor => 'GCE-BYOS-Incidents', fwd => 0, dropin => 1}) {
        @cmds = ();
        set_var('VERSION', $case->{version});
        set_var('FLAVOR', $case->{flavor});
        prepare_ssh_tunnel($inst);
        my $name = "$case->{version} $case->{flavor}";
        is((grep { $_ =~ $root } @cmds), 1, "$name: PermitRootLogin patched in any sshd config file");
        is((grep { $_ =~ $fwd } @cmds), $case->{fwd}, "$name: AllowTcpForwarding patched in any sshd config file only on hardened");
        is((grep { $_ =~ $dropin } @cmds), $case->{dropin}, "$name: drop-in files written only on SLE16");
        my ($patch) = grep { $_ =~ $root } @cmds;
        my ($reload) = grep { /systemctl reload sshd/ } @cmds;
        ok(index(join("\n", @cmds), $patch) < index(join("\n", @cmds), $reload), "$name: sshd reloaded after the patch");
    }

    _unset(qw/PUBLIC_CLOUD DISTRI VERSION FLAVOR/);
};

subtest '[calculate_custodian_ttl] ISO 8601 with offset' => sub {
    my $res = calculate_custodian_ttl(3600);
    like($res, qr{^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$}, 'ISO 8601 Z format');

    # The difference between two ttls should equal the difference in offsets.
    use Time::Local qw(timegm);
    my $parse = sub {
        my ($Y, $M, $D, $h, $m, $s) = $_[0] =~ m{^(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)Z$};
        return timegm($s, $m, $h, $D, $M - 1, $Y);
    };
    my $t0 = $parse->(calculate_custodian_ttl(0));
    my $t1 = $parse->(calculate_custodian_ttl(7200));
    cmp_ok($t1 - $t0, '>=', 7199, 'ttl offset reflected (lower bound, allows 1s clock tick)');
    cmp_ok($t1 - $t0, '<=', 7201, 'ttl offset reflected (upper bound)');
};

done_testing;
