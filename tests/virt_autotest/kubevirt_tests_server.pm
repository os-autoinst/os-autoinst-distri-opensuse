# SUSE's openQA tests
#
# Copyright 2022 SUSE LLC
# SPDX-License-Identifier: FSFAP

# Summary: This kubevirt test relies on the upstream test code, which is downstreamed as virt-tests.
#          This is the part running on server node.
# Maintainer: Nan Zhang <nan.zhang@suse.com> qe-virt@suse.de

use Mojo::Base 'multi_machine_job_base';
use testapi;
use lockapi;
use transactional;
use utils;
use mmapi;
use version_utils;
use File::Basename;
use Utils::Systemd;
use Utils::Backends 'use_ssh_serial_console';
use Utils::Logging qw(save_and_upload_log save_and_upload_systemd_unit_log);
use Config::Tiny;
use virt_autotest::kubevirt_utils;

our $if_case_fail;
my @full_tests = (
    'vmi_lifecycle_test',
    'vm_test',
    'vmipreset_test',
    'vmi_configuration_test',
    'vmi_headless_test',
    'access_test',
    'storage_test',
    'container_disk_test',
    'datavolume_test',
    'hotplug_test',
    'vmi_cloudinit_test',
    'vmi_iothreads_test',
    'vmi_multiqueue_test',
    'primary_pod_network_test',
    'vmi_multus_test',
    'vmi_networking_test',
    'networkpolicy_test',
    'vmi_monitoring_test',
    'vnc_test',
    'console_test',
    'credentials_test',
    'expose_test',
    'replicaset_test',
    'network_services_test',
    'vmi_kernel_boot_test',
    'infra_test',
    'operator_test',
    'migration_test',
    'subresource_api_test',
    'virt_control_plane_test'
);
my @core_tests = (
    'vmi_lifecycle_test',
    'datavolume_test',
    'container_disk_test',
    'storage_test',
    'console_test',
    'vnc_test',
    'expose_test',
    'replicaset_test',
    'migration_test'
);

sub run {
    my ($self) = shift;

    if (check_var('RUN_TEST_ONLY', 0)) {
        use_ssh_serial_console;
        set_grub_timeout;

        # Synchronize the server & agent node before setup
        barrier_wait('kubevirt_test_setup');

        my $agent_ip = $self->get_var_from_child("SUT_IP");
        record_info('Agent IP', $agent_ip);

        $self->rke2_server_setup($agent_ip);
        $self->deploy_kubevirt_manifests();
    } else {
        reset_consoles;
        select_console 'sol', await_console => 0;
        use_ssh_serial_console;
    }

    $self->run_virt_tests();
    barrier_wait('kubevirt_test_done');
    die "Testing failed, please check details." if ($if_case_fail);
}

sub rke2_server_setup {
    my ($self, $agent_ip) = @_;

    record_info('RKE2 Server Setup', '');
    unless (is_transactional) {
        disable_and_stop_service('apparmor.service') if (script_run('systemctl is-active apparmor') == 0);
        disable_and_stop_service('firewalld.service') if (script_run('systemctl is-active firewalld') == 0);
    }
    # Enable NTP service
    systemctl('enable --now chronyd', timeout => 180);

    $self->setup_passwordless_ssh_login($agent_ip);

    # rebootmgr has to be turned off as prerequisity for this to work
    script_run('rebootmgrctl set-strategy off') if (is_transactional);
    # Check if the package 'ca-certificates-suse' are installed on the node
    ensure_ca_certificates_suse_installed();

    transactional::process_reboot(trigger => 1) if (is_transactional);
    record_info('Installed certificates packages', script_output('rpm -qa | grep certificates'));
    # Set kernel hostname to avoid x509 server connection issue
    assert_script_run('hostnamectl set-hostname $(hostname -f)');

    $self->install_kubevirt_packages();

    # RKE2 deployment on server node
    # Default is to setup service with the latest RKE2 version, the parameter INSTALL_RKE2_VERSION allows to setup with a specified version.
    my $rke2_ver = get_var('INSTALL_RKE2_VERSION');
    if ($rke2_ver) {
        record_info('RKE2 version', $rke2_ver);
        assert_script_run("curl -sfL https://get.rke2.io | INSTALL_RKE2_VERSION=$rke2_ver sh -", timeout => 180);
    } else {
        assert_script_run('curl -sfL https://get.rke2.io | sh -', timeout => 180);
    }

    # Add kubectl command to $PATH environment varibable
    my $rke2_bin_path = "export PATH=\$PATH:/opt/rke2/bin:/var/lib/rancher/rke2/bin";
    assert_script_run("echo '$rke2_bin_path' >> \$HOME/.bashrc; source \$HOME/.bashrc");

    # For network multus backend testing
    # Current rke2 keeps the unit under /usr/local/lib/systemd/system (older builds drop it in /etc), so resolve the real unit file
    my $rke2_server_unit = script_output('systemctl show -p FragmentPath --value rke2-server.service');
    assert_script_run("sed -i '/ExecStart=/s/server\$/server --cni=multus,canal/' $rke2_server_unit");

    # Setup cnv-bridge containernetworking plugin
    $self->install_cni_plugins();

    # Enable rke2-server service
    systemctl('enable --now rke2-server.service', timeout => 180);
    $self->check_service_status();

    # Start rke2-server service ready
    barrier_wait('rke2_server_start_ready');
    record_info('Start RKE2 Server', '');

    assert_script_run('mkdir -p ~/.kube');
    assert_script_run('cp /etc/rancher/rke2/rke2.yaml ~/.kube/config');
    assert_script_run('kubectl config view');
    assert_script_run('kubectl get nodes');

    # Configure rke2-server service
    assert_script_run("echo 'nonroot-devices: true' > /etc/rancher/rke2/config.yaml");

    # Create registries ready
    our $local_registry_fqdn = get_required_var("LOCAL_REGISTRY_FQDN");
    our $local_registry_ip = script_output("nslookup $local_registry_fqdn|sed -n '5,1p'|awk -F' ' '{print \$2}'");
    assert_script_run(qq(cat > /etc/rancher/rke2/registries.yaml <<__END
mirrors:
  "$local_registry_fqdn:5000":
    endpoint:
      - "http://$local_registry_fqdn:5000"
  "$local_registry_ip:5000":
    endpoint:
      - "http://$local_registry_ip:5000"
__END
(exit \$?)));

    # Wait for rke2-agent service to be ready
    my $children = get_children();
    mutex_wait('rke2_agent_start_ready', (keys %$children)[0]);

    assert_script_run("scp /etc/rancher/rke2/registries.yaml root\@$agent_ip:/etc/rancher/rke2/registries.yaml");

    # Restart RKE2 service and check the service is active well after restart
    systemctl('restart rke2-server.service', timeout => 180);
    $self->check_service_status();

    # Restart rke2-server service complete
    barrier_wait('rke2_server_restart_complete');
    record_info('Restart RKE2 Server', '');

    mutex_wait('rke2_agent_restart_complete', (keys %$children)[0]);

    script_retry('! kubectl get nodes | grep NotReady', retry => 14, delay => 20, timeout => 300);
    assert_script_run('kubectl get nodes');
}

sub check_service_status {
    my $self = shift;
    # Check RKE2 service status and error message
    record_info('Check RKE2 service status and error message', '');
    assert_script_run("systemctl status rke2-server.service | grep 'active (running)'");
    assert_script_run("journalctl -u rke2-server | grep 'Started Rancher Kubernetes Engine v2 (server)'");
    assert_script_run("! journalctl -u rke2-server | grep \'\"level\":\"error\"\'");
}

sub _virtctl_package {
    # SLE 16 names virtctl after the stream of its tests package: kubevirt1.9-tests
    # is accompanied by kubevirt1.9-virtctl (bsc#1252126).
    my ($tests_pkg) = @_;
    my ($stream) = $tests_pkg =~ /^(kubevirt[0-9]+\.[0-9]+)-tests$/;
    die "Unexpected KubeVirt tests package name: $tests_pkg" unless $stream;
    return "$stream-virtctl";
}

sub install_kubevirt_packages {
    my $self = shift;
    # Install required kubevirt packages
    my $os_version = get_var('VERSION');
    my $virt_manifests_repo;
    my $virt_tests_repo;
    my $virt_manifests_pkgs = 'containerized-data-importer-manifests kubevirt-manifests kubevirt-virtctl';
    my $virt_tests_pkg = 'kubevirt-tests';
    my $virtctl_pkg;
    my $kubevirt_ver_pkg = 'kubevirt-manifests';
    our $cdi_manifests_pkg = 'containerized-data-importer-manifests';
    our $incident_component;
    our $kubevirt_share_prefix = '/usr/share/kube-virt';
    my $search_manifests;

    # SLE 15-SP7 takes the versioned kubevirt RPM names, which do
    # not Provide the legacy unversioned names, so those cannot select the incident builds
    my $kubevirt_rel = get_versioned_kubevirt_release();
    if ($kubevirt_rel) {
        $virt_manifests_pkgs = "containerized-data-importer-manifests kubevirt-$kubevirt_rel-manifests kubevirt-$kubevirt_rel-virtctl";
        $virt_tests_pkg = "kubevirt-$kubevirt_rel-tests";
        $kubevirt_ver_pkg = "kubevirt-$kubevirt_rel-manifests";
        $kubevirt_share_prefix = "/usr/share/kube-virt-$kubevirt_rel";
    }

    record_info('Install kubevirt packages', '');
    # Development Tools repo for OBS Module, e.g. http://download.suse.de/download/ibs/SUSE/Products/SLE-Module-Development-Tools-OBS/15-SP4/x86_64/product/
    # Development product test repo for SLE official product OSD testing, e.g. http://download.suse.de/ibs/SUSE:/SLE-15-SP4:/GA/standard/
    # Devel test repo, e.g. http://download.suse.de/download/ibs/Devel:/Virt:/SLE-15-SP4/SUSE_SLE-15-SP4_Update_standard/
    # MU product test (SLE official MU channel+incidents)
    if (get_var('INCIDENT_REPO')) {
        # SLE 16.x dropped the unversioned kubevirt and CDI packages (bsc#1252126);
        # select the versioned packages from the incident repo the same way as in
        # the non-incident branch below.
        if (is_sle('>=16.0')) {
            my $repo_label = 'INCIDENT_REPO ' . get_var('INCIDENT_REPO');
            ($virt_tests_pkg, $cdi_manifests_pkg) = select_kubevirt_packages($repo_label);
            $virt_manifests_pkgs = $cdi_manifests_pkg;
            $kubevirt_ver_pkg = $virt_tests_pkg;
            $virtctl_pkg = _virtctl_package($virt_tests_pkg);
            # BUILD names the incident component, it does not carry the version:
            # the installed RPMs provide the VERSION-RELEASE that the maintenance
            # registry tags its images with (bsc#1252126).
            $incident_component = get_var('BUILD') =~ /kubevirt/ ? 'kubevirt'
              : get_var('BUILD') =~ /cdi-cloner-container/ ? 'cdi'
              : undef;
            die "Unsupported SLE 16 incident BUILD '" . get_var('BUILD') . "': expected kubevirt or cdi-cloner-container"
              unless $incident_component;
        }
        my @pkgs_to_install = (split(' ', $virt_manifests_pkgs), $virt_tests_pkg, ($virtctl_pkg // ()));
        zypper_call("in -f @pkgs_to_install");

        # Check if at least one installed kubevirt package is from the incident repo
        my $pkgs_from_incident_repo;
        my %from_incident_repo;
        foreach my $pkg (@pkgs_to_install) {
            $from_incident_repo{$pkg} = script_output("zypper info $pkg | awk -F': ' '/^Repository/{print \$2}'") =~ /^TEST_/ ? 1 : 0;
            $pkgs_from_incident_repo += $from_incident_repo{$pkg};
        }
        if ($pkgs_from_incident_repo < 1) {
            die "No kubevirt packages were installed from incident repository.";
        } else {
            record_info("$pkgs_from_incident_repo package(s) installed from incident repository.", script_output("zypper lr -u; zypper se -s @pkgs_to_install"));
        }

        if (is_sle('>=16.0')) {
            # The component this incident is about must be the incident build; the
            # other component may legitimately come from the product repositories.
            my @must_be_incident = $incident_component eq 'kubevirt' ? ($virt_tests_pkg, $virtctl_pkg) : ($cdi_manifests_pkg);
            foreach my $pkg (@must_be_incident) {
                die "SLE 16 $incident_component incident package $pkg was not installed from the incident repository"
                  unless $from_incident_repo{$pkg};
            }
        }

        # Patch the kubevirt or cdi manifest for incident build to use images from the SUSE internal registry
        # SLE 16 ships no packaged release manifests (bsc#1252126): deploy_kubevirt_manifests
        # writes the images of the versioned manifests itself.
        if (!is_sle('>=16.0')) {
            my $incident_id = get_required_var('INCIDENT_ID');
            my $src_repo = "registry.suse.com";
            my $dst_repo = "registry.suse.de/suse/maintenance/$incident_id/containerfile";
            my $manifest;
            if (get_var('BUILD') =~ /kubevirt/) {
                $manifest = "$kubevirt_share_prefix/manifests/release/kubevirt-operator.yaml";
                record_info("Patch kubevirt-operator to suse.de");
            } elsif (get_var('BUILD') =~ /cdi-cloner-container/) {
                $manifest = "/usr/share/cdi/manifests/release/cdi-operator.yaml";
                record_info("Patch cdi-operator to suse.de");
            }
            assert_script_run("sed -i 's|$src_repo|$dst_repo|g' $manifest");
        }
    } else {
        $virt_manifests_repo = get_var('VIRT_MANIFESTS_REPO');
        $virt_tests_repo = get_var('VIRT_TESTS_REPO');

        transactional::enter_trup_shell(global_options => '--drop-if-no-change') if (is_transactional);

        zypper_call("lr -d");
        zypper_call("ar $virt_manifests_repo Virt-Manifests-Repo") if ($virt_manifests_repo);
        zypper_call("ar $virt_tests_repo Virt-Tests-Repo") if ($virt_tests_repo);
        zypper_call("--gpg-auto-import-keys ref");

        # SLE 16.x dropped the unversioned kubevirt and CDI packages (bsc#1252126);
        # the versioned RPMs live in VIRT_TESTS_REPO, so they are only visible here,
        # after the repo is added and refreshed (and inside the trup shell above on
        # transactional hosts).
        if (is_sle('>=16.0')) {
            my $repo_label = $virt_tests_repo ? "VIRT_TESTS_REPO $virt_tests_repo" : 'VIRT_TESTS_REPO';
            # Restrict the search to the repositories that the install uses.
            # Thus the selection and the installation cannot disagree.
            ($virt_tests_pkg, $cdi_manifests_pkg)
              = select_kubevirt_packages($repo_label, $virt_tests_repo ? 'Virt-Tests-Repo' : undef, $virt_manifests_repo ? 'Virt-Manifests-Repo' : undef);
            $virt_manifests_pkgs = $cdi_manifests_pkg;
            $kubevirt_ver_pkg = $virt_tests_pkg;
            $virtctl_pkg = _virtctl_package($virt_tests_pkg);
        }

        if ($virt_manifests_repo) {
            zypper_call("in -f -r Virt-Manifests-Repo $virt_manifests_pkgs");
        } else {
            zypper_call("in -f $virt_manifests_pkgs");
        }

        # The stream-matched virtctl lives in the same repository as its tests
        # package, never in the manifests repository.
        my $virtctl_arg = $virtctl_pkg ? " $virtctl_pkg" : '';
        if ($virt_tests_repo) {
            zypper_call("in -f -r Virt-Tests-Repo $virt_tests_pkg$virtctl_arg");
        } else {
            zypper_call("in -f $virt_tests_pkg$virtctl_arg");
        }

        record_info('Installed kubevirt package version', script_output("zypper lr -u; zypper se -s $virt_manifests_pkgs $virt_tests_pkg$virtctl_arg"));
    }

    # Install Longhorn dependencies
    our $kubevirt_ver = script_output("rpm -q --qf \%{VERSION} $kubevirt_ver_pkg");
    record_info('Kubevirt test version', $kubevirt_ver);
    if (is_sle('>=16.0')) {
        our $cdi_ver = script_output("rpm -q --qf \%{VERSION} $cdi_manifests_pkg");
        record_info('CDI version', $cdi_ver);
        # The maintenance registry tags its images with the VERSION-RELEASE of the
        # installed RPM, so the release part is kept too (bsc#1252126).
        our $kubevirt_rpm_tag = script_output("rpm -q --qf \%{VERSION}-%{RELEASE} $kubevirt_ver_pkg");
        our $cdi_rpm_tag = script_output("rpm -q --qf \%{VERSION}-%{RELEASE} $cdi_manifests_pkg");
        # SLE 16 ships virtctl as kubevirt<major>.<minor>-virtctl; use the selected tests stream.
        record_info('virtctl package', script_output("rpm -q $virtctl_pkg"));
    }
    zypper_call('in jq open-iscsi') if (script_run('rpmquery jq open-iscsi') && ($kubevirt_ver ge "0.50.0"));

    # Install required packages perl-CPAN-Changes and ant-junit
    my $repo_name = '';
    my $inst_pkgs = '';
    if (is_transactional) {
        if (get_var("INSTALL_OTHER_REPOS")) {
            foreach (split(/,/, get_var("INSTALL_OTHER_REPOS"))) {
                $repo_name = (split(/\//, $_))[-1] . "-" . bmwqemu::random_string(8);
                zypper_call("--gpg-auto-import-keys ar --enable --refresh $_ $repo_name");
                save_screenshot;
            }
            zypper_call("--gpg-auto-import-keys refresh");
            save_screenshot;
            $inst_pkgs = $inst_pkgs . " $_" foreach (split(/,/, get_required_var("INSTALL_OTHER_PACKAGES")));
            zypper_call('in -f' . $inst_pkgs);
            save_screenshot;
        }
    } else {
        zypper_call('in git ant-junit') if (script_run('rpmquery git ant-junit'));
    }

    transactional::exit_trup_shell_and_reboot() if (is_transactional);

    # Enable iscsid service
    systemctl('enable --now iscsid', timeout => 180) if ($kubevirt_ver ge "0.50.0");

    # Install kubevirt packages complete
    barrier_wait('kubevirt_packages_install_complete');
}

sub deploy_kubevirt_manifests {
    my $self = shift;
    our $kubevirt_ver;
    our $cdi_ver;
    our $cdi_manifests_pkg;
    our $incident_component;
    our $kubevirt_rpm_tag;
    our $cdi_rpm_tag;
    our $kubevirt_share_prefix;
    our $local_registry_fqdn;
    # Selected registry path and tag per component, for the runtime image check
    my ($kubevirt_image, $cdi_image);
    my $losetup_patched = 0;

    # Workaround for failure 'MountVolume.SetUp failed for volume "local-storage" : mkdir /mnt/local-storage: read-only file system'
    assert_script_run('mkdir -p /root/tmp && mount -o bind /root/tmp /mnt') if (is_transactional);

    # SLE 16.x dropped the kubevirt-manifests package (bsc#1252126), so take the
    # manifests from the upstream kubevirt release matching the installed tests RPM
    my $operator_manifest = "$kubevirt_share_prefix/manifests/release/kubevirt-operator.yaml";
    my $cr_manifest = "$kubevirt_share_prefix/manifests/release/kubevirt-cr.yaml";
    my $cdi_operator_manifest = '/usr/share/cdi/manifests/release/cdi-operator.yaml';
    my $cdi_cr_manifest = '/usr/share/cdi/manifests/release/cdi-cr.yaml';
    my @testing_manifests = map { "$kubevirt_share_prefix/manifests/testing/$_" } qw(rbac-for-testing.yaml disks-images-provider.yaml uploadproxy-nodeport.yaml);
    if (is_sle('>=16.0')) {
        my $release_base = "https://github.com/kubevirt/kubevirt/releases/download/v$kubevirt_ver";
        assert_script_run("curl -fsSLO $release_base/kubevirt-operator.yaml");
        assert_script_run("curl -fsSLO $release_base/kubevirt-cr.yaml");
        # The versioned tests package ships the testing manifests (bsc#1252126).
        # There is no upstream fallback: a missing file fails the test.
        my ($kubevirt_minor) = $kubevirt_ver =~ /^(\d+\.\d+)/;
        # default-config.json is not applied: the suite runs with the Longhorn
        # storage classes (run_virt_tests). The package must still ship it.
        packaged_testing_manifests("/usr/share/kube-virt-$kubevirt_minor/manifests/testing", 'default-config.json');
        @testing_manifests = packaged_testing_manifests("/usr/share/kube-virt-$kubevirt_minor/manifests/testing",
            qw(rbac-for-testing.yaml disks-images-provider.yaml uploadproxy-nodeport.yaml));

        # Image source rules live in kubevirt_utils::operator_image (incident,
        # SLFO test registry or released); this module only consumes the result.
        my %image_args = (
            os_version => get_var('VERSION'),
            incident_component => $incident_component,
            use_slfo_test => check_var('KUBEVIRT_IMAGE_SOURCE', 'slfo-test'),
        );
        my $kubevirt_source = kubevirt_image_source('kubevirt', $incident_component, $image_args{use_slfo_test});
        my $cdi_source = kubevirt_image_source('cdi', $incident_component, $image_args{use_slfo_test});
        my ($registry_host, $registry_base, $tag) = operator_image(%image_args,
            component => 'kubevirt', image => 'virt-operator', version => $kubevirt_ver, rpm_tag => $kubevirt_rpm_tag);
        replace_operator_images($registry_host, $registry_base, $tag, 'virt-operator', 'kubevirt-operator.yaml');
        # sed exits 0 when it replaces nothing, so assert the expected reference
        assert_script_run("grep -Fq '$registry_host/$registry_base/virt-operator:$tag' kubevirt-operator.yaml");
        assert_manifest_images("$registry_host/$registry_base", 'kubevirt-operator.yaml', 'kubevirt-cr.yaml');
        # The operator derives the operand images from its own registry path and
        # tag, but the tag was picked from the virt-operator tags only. The test
        # registry must publish it for every image that the deployment pulls.
        $kubevirt_image = {host => $registry_host, base => $registry_base, tag => $tag};
        assert_registry_image_tags($registry_host, $registry_base, $tag,
            qw(virt-operator virt-api virt-controller virt-handler virt-launcher),
            manifest_image_names("$registry_host/$registry_base", 'kubevirt-operator.yaml', 'kubevirt-cr.yaml')) if $kubevirt_source eq 'slfo-test';

        # The versioned CDI manifests RPM installs under /usr/share/cdi-<version> and
        # references registry.suse.com images (alp/kubevirt/<image>:<version>-<release>
        # or suse/sles/<os version>/<image>:<version>), so rewrite every cdi-* image
        # reference to the selected build like the kubevirt one
        die "Unexpected CDI manifests package name: $cdi_manifests_pkg" unless $cdi_manifests_pkg =~ /containerized-data-importer([0-9.]+)-manifests/;
        assert_script_run("cp /usr/share/cdi-$1/manifests/release/cdi-operator.yaml /usr/share/cdi-$1/manifests/release/cdi-cr.yaml .");
        $cdi_operator_manifest = 'cdi-operator.yaml';
        $cdi_cr_manifest = 'cdi-cr.yaml';
        my ($cdi_registry_host, $cdi_registry_base, $cdi_tag) = operator_image(%image_args,
            component => 'cdi', image => 'cdi-operator', version => $cdi_ver, rpm_tag => $cdi_rpm_tag);
        # The manifests carry the image on the operator image: line AND in
        # the CONTROLLER/IMPORTER/CLONER/OVIRT_POPULATOR/APISERVER/UPLOAD_SERVER/
        # UPLOAD_PROXY env values; rewrite every cdi-* reference component-wise so
        # no operand is left pointing at another registry or tag
        replace_operator_images($cdi_registry_host, $cdi_registry_base, $cdi_tag, 'cdi-[a-z-]+', 'cdi-operator.yaml');
        assert_script_run("grep -Fq '$cdi_registry_host/$cdi_registry_base/cdi-operator:$cdi_tag' cdi-operator.yaml");
        # every cdi-* image reference must now point at the selected registry path
        assert_manifest_images("$cdi_registry_host/$cdi_registry_base", 'cdi-operator.yaml', 'cdi-cr.yaml');
        $cdi_image = {host => $cdi_registry_host, base => $cdi_registry_base, tag => $cdi_tag};
        assert_registry_image_tags($cdi_registry_host, $cdi_registry_base, $cdi_tag, 'cdi-operator',
            manifest_image_names("$cdi_registry_host/$cdi_registry_base", 'cdi-operator.yaml', 'cdi-cr.yaml')) if $cdi_source eq 'slfo-test';

        $operator_manifest = 'kubevirt-operator.yaml';
        $cr_manifest = 'kubevirt-cr.yaml';

        # The 16.x smoke must not pull from quay.io (poo#195341): the kernel-boot
        # demo and disks-images-provider images come from the private mirror,
        # tagged with the full x.y.z version of the tests RPM, without the v.
        # Fail early, naming the image and tag, when the mirror lacks one.
        assert_mirror_image_tags($local_registry_fqdn, $kubevirt_ver, qw(alpine-ext-kernel-boot-demo disks-images-provider));
        # The packaged manifest is read-only, so rewrite a copy and apply that
        foreach my $manifest (@testing_manifests) {
            next unless basename($manifest) eq 'disks-images-provider.yaml';
            assert_script_run("cp $manifest .");
            $manifest = 'disks-images-provider.yaml';
            replace_mirror_image($local_registry_fqdn, 'disks-images-provider', $kubevirt_ver, $manifest);
            # util-linux 2.42 dropped losetup --verbose, which the entrypoint uses (poo#195341)
            $losetup_patched = patch_losetup_verbose($manifest);
        }
        assert_no_quay_images($operator_manifest, $cr_manifest, $cdi_operator_manifest, $cdi_cr_manifest, @testing_manifests);
    }

    # Workaround for bsc#1199448
    my $image1 = "quay.io/kubevirt/alpine-ext-kernel-boot-demo:v$kubevirt_ver";
    $image1 = mirror_image($local_registry_fqdn, 'alpine-ext-kernel-boot-demo', $kubevirt_ver) if (is_sle('>=16.0'));
    my $tag1 = "registry:5000/kubevirt/alpine-ext-kernel-boot-demo:devel";
    assert_script_run("curl -JLO https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/pre-pull.sh");
    # pre-pull.sh greps the operator manifests to derive the images to pre-pull
    my $pre_pull_sed = "-e 's|^KUBEVIRT_OPERATOR=.*|KUBEVIRT_OPERATOR=$operator_manifest|'";
    $pre_pull_sed .= " -e 's|^CDI_OPERATOR=.*|CDI_OPERATOR=$cdi_operator_manifest|'" if (is_sle('>=16.0'));
    assert_script_run("sed -i $pre_pull_sed pre-pull.sh");
    # SUSE publishes the image as virt-pr-helper, not as the upstream pr-helper
    use_virt_pr_helper_image('pre-pull.sh') if (is_sle('>=16.0'));
    my $pre_pull = script_output('sh pre-pull.sh');
    assert_script_run("curl -JLO https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/node-helper.yaml.in");
    assert_script_run("sed -e 's#__IMAGE1__#$image1#g' -e 's#__TAG1__#$tag1#g' -e 's#__PRE_PULL__#$pre_pull#g' node-helper.yaml.in > node-helper.yaml");
    # The rendered node-helper carries the demo image and the pre-pull list
    if (is_sle('>=16.0')) {
        assert_no_quay_images('node-helper.yaml');
        use_plain_http_pull('node-helper.yaml');
    }
    assert_script_run("kubectl apply -f node-helper.yaml");

    my $node_helper_patch = "node-helper-patch.yaml";
    assert_script_run("curl " . data_url("virt_autotest/kubevirt_tests/$node_helper_patch") . " -o $node_helper_patch");
    # The patch replaces the init container command, so it needs the plain HTTP pull as well
    use_plain_http_pull($node_helper_patch) if (is_sle('>=16.0'));
    assert_script_run("kubectl -n kubevirt-ci patch daemonset node-helper --patch-file $node_helper_patch");
    assert_script_run("kubectl -n kubevirt-ci rollout status daemonset node-helper --timeout=40m", timeout => 2400);

    # Deploy required kubevirt manifests
    record_info('Deploy kubevirt manifests', '');
    assert_script_run("kubectl apply -f $cdi_operator_manifest");
    assert_script_run("kubectl apply -f $cdi_cr_manifest");
    assert_script_run("kubectl -n cdi wait cdis cdi --for condition=available --timeout=30m", timeout => 1800);

    assert_script_run("kubectl apply -f $operator_manifest");
    assert_script_run("kubectl apply -f $cr_manifest");
    if (is_sle('>=16.0')) {
        # The operator derives the virt-template operand images with a 'v'-prefixed
        # tag (v0.2.3) while the SUSE builds of those components are tagged
        # 0.2.3-<rev> and carry no v-prefixed tag at all, so
        # virt-template-apiserver/-controller sit in ImagePullBackOff and the
        # KubeVirt CR never reaches Available. The template component is not
        # exercised by these tests, so switch its deployment off on the applied
        # CR and record what the API actually stores instead of asserting on it
        assert_script_run("kubectl -n kubevirt patch kv kubevirt --type merge -p '{\"spec\":{\"configuration\":{\"virtTemplateDeployment\":{\"enabled\":false}}}}'");
        # -n kubevirt: without it kubectl looks in default and exits 1 even though
        # the patch succeeded; proceed_on_failure keeps a future shape change a
        # log line instead of a dead run
        record_info('virt-template', script_output("kubectl -n kubevirt get kv kubevirt -o jsonpath='{.spec.configuration.virtTemplateDeployment.enabled}'", proceed_on_failure => 1));
    }
    assert_script_run("kubectl -n kubevirt wait kv kubevirt --for condition=available --timeout=30m", timeout => 1800);
    if (is_sle('>=16.0')) {
        # Both operators report Available: prove that the pods run the selected
        # SUSE images and that nothing in the cluster comes from quay.io (poo#195341)
        assert_cluster_images(namespace => 'kubevirt', prefix => "$kubevirt_image->{host}/$kubevirt_image->{base}", tag => $kubevirt_image->{tag});
        assert_cluster_images(namespace => 'cdi', prefix => "$cdi_image->{host}/$cdi_image->{base}", tag => $cdi_image->{tag});
        assert_no_quay_pod_images();
    }

    assert_script_run("kubectl apply -f $_") foreach (@testing_manifests);
    assert_losetup_workaround() if $losetup_patched;

    if ($kubevirt_ver lt "0.50.0") {
        my $hostname = script_output('hostname');
        assert_script_run("curl -JLO https://github.com/kubevirt/kubevirt/releases/download/v${kubevirt_ver}/local-block-storage.yaml");
        assert_script_run("sed -i 's/node01/$hostname/g' local-block-storage.yaml");
        assert_script_run("kubectl apply -f local-block-storage.yaml");
    }
    else {
        $self->setup_longhorn_csi();
    }

    assert_script_run("kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/master/deploy/local-path-storage.yaml");
    assert_script_run("kubectl -n local-path-storage wait deployment/local-path-provisioner --for condition=available --timeout=15m", timeout => 900);

    # Check if the local block device is available
    script_retry('losetup /dev/loop0', retry => 8, delay => 20, timeout => 180);

    record_info('List host images', script_output('ls /tmp/hostImages/ -l -R'));
    record_info('List local storage', script_output('ls /mnt/local-storage -R -l'));
    record_info('Check the loop device "loop0"', script_output('losetup /dev/loop0'));
    record_info('Check all loop devices', script_output('losetup -l -a'));

    $self->apply_test_config();
}

sub setup_longhorn_csi {
    my $self = shift;

    record_info('Install Longhorn CSI', '');

    # Install Longhorn CSI
    my $longhorn_ver = get_var('LONGHORN_VERSION');
    assert_script_run("kubectl apply -f https://raw.githubusercontent.com/longhorn/longhorn/v$longhorn_ver/deploy/longhorn.yaml");

    # Ensure successful Longhorn deployment
    my @deployments = split(/\n/, script_output("kubectl get --no-headers deployments -n longhorn-system -o custom-columns=:.metadata.name"));
    assert_script_run("kubectl rollout status deployment --timeout=20m -n longhorn-system $_", timeout => 1200) foreach (@deployments);
    my @daemonsets = split(/\n/, script_output("kubectl get --no-headers daemonsets -n longhorn-system -o custom-columns=:.metadata.name"));
    assert_script_run("kubectl rollout status daemonset --timeout=40m -n longhorn-system $_", timeout => 2400) foreach (@daemonsets);

    # Adjust Longhorn settings (lhs)
    script_retry('kubectl get -n longhorn-system lhs', retry => 8, delay => 10, timeout => 90);
    assert_script_run(qq(kubectl patch -n longhorn-system lhs storage-minimal-available-percentage --type merge -p '{"value": "5"}'));

    # Create storage classes
    assert_script_run("kubectl apply -f https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/storage/longhorn-sc.yaml");

    # Ensure only one default storage class exists
    assert_script_run(qq(kubectl patch storageclass longhorn-default -p '{"metadata": {"annotations":{"storageclass.kubernetes.io/is-default-class":"true"}}}'));
    assert_script_run("kubectl delete --ignore-not-found configmaps -n longhorn-system longhorn-storageclass");
    assert_script_run("kubectl delete --ignore-not-found storageclass longhorn");

    # Update storage profiles (give CDI some time to reconcile)
    script_retry('kubectl get StorageProfile longhorn-default longhorn-migratable longhorn-wffc', retry => 8, delay => 10, timeout => 90);
    assert_script_run("curl -kJLO https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/storage/longhorn-sp-patch.yaml");
    assert_script_run("kubectl patch StorageProfile longhorn-default --type merge --patch-file longhorn-sp-patch.yaml");
    assert_script_run("kubectl patch StorageProfile longhorn-migratable --type merge --patch-file longhorn-sp-patch.yaml");
    assert_script_run(qq(kubectl patch StorageProfile longhorn-wffc --type merge -p '{"spec": {"claimPropertySets": [{"accessModes": ["ReadWriteOnce"], "volumeMode": "Filesystem"}]}}'));

    # Enable snapshots support
    my @crd = (
        'snapshot.storage.k8s.io_volumesnapshotclasses.yaml',
        'snapshot.storage.k8s.io_volumesnapshotcontents.yaml',
        'snapshot.storage.k8s.io_volumesnapshots.yaml'
    );
    assert_script_run("kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/release-6.0/client/config/crd/$_") foreach (@crd);

    my @snapshot_controller = (
        'rbac-snapshot-controller.yaml',
        'setup-snapshot-controller.yaml'
    );
    assert_script_run("kubectl apply -f https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/release-6.0/deploy/kubernetes/snapshot-controller/$_") foreach (@snapshot_controller);

    # Create a backup target
    assert_script_run("kubectl apply -f https://raw.githubusercontent.com/longhorn/longhorn/v$longhorn_ver/deploy/backupstores/nfs-backupstore.yaml");

    # Set backup target URL to nfs://longhorn-test-nfs-svc.default:/opt/backupstore
    assert_script_run(qq(kubectl patch -n longhorn-system lhs backup-target --type merge -p '{"value": "nfs://longhorn-test-nfs-svc.default:/opt/backupstore"}'));

    # Add a default VolumeSnapshotClass
    assert_script_run("kubectl apply -f - <<EOF
kind: VolumeSnapshotClass
apiVersion: snapshot.storage.k8s.io/v1
metadata:
  name: longhorn-default
driver: driver.longhorn.io
deletionPolicy: Delete
parameters:
    type: snap
EOF
(exit \$?)");

    # Setup access to Longhorn UI (useful for debugging)
    assert_script_run("curl -kJLO https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/storage/longhorn-auth");
    assert_script_run("kubectl -n longhorn-system create secret generic basic-auth --from-file=auth=longhorn-auth || true");
    assert_script_run("kubectl -n longhorn-system apply -f https://gitlab.suse.de/virtualization/kubevirt-ci/-/raw/c41969bca710335f7966b1588abca9958a33ff24/storage/longhorn-ingress.yaml");
}

sub apply_test_config {
    my $self = shift;

    record_info('Apply test config', '');

    # bsc#1210696, 1210863
    our $local_registry_fqdn;
    our $local_registry_ip;
    assert_script_run("cat > 1210696_1210863.yaml <<EOF
spec:
  config:
    dataVolumeTTLSeconds: -1
    featureGates:
    - HonorWaitForFirstConsumer
    insecureRegistries:
    - registry:5000
    - fakeregistry:5000
    - $local_registry_fqdn:5000
    - $local_registry_ip:5000
    uploadProxyURLOverride: https://127.0.0.1:31001
EOF
(exit \$?)");
    assert_script_run("kubectl patch cdi cdi --type merge --patch-file 1210696_1210863.yaml");

    # bsc#1210856
    mount_host_disk_tmpfs();

    # bsc#1210884
    assert_script_run(qq(kubectl -n kubevirt patch kubevirt kubevirt --type merge --patch '{"spec": {"configuration": {"developerConfiguration": {"pvcTolerateLessSpaceUpToPercent": 30}}}}'));

    # bsc#1210906
    assert_script_run("sysctl -w vm.unprivileged_userfaultfd=1");
    # Installing Whereabouts plugin
    assert_script_run("git clone --depth 1 https://github.com/k8snetworkplumbingwg/whereabouts && cd whereabouts", 600);
    assert_script_run("kubectl apply -f doc/crds/daemonset-install.yaml " .
          "-f doc/crds/whereabouts.cni.cncf.io_ippools.yaml " .
          "-f doc/crds/whereabouts.cni.cncf.io_overlappingrangeipreservations.yaml && cd");
}

sub run_virt_tests {
    my $self = shift;
    my $test_suite_conf;
    my $test_scope_conf;
    my @kubevirt_tests;
    our $kubevirt_ver;

    record_info('Run kubevirt tests', $kubevirt_ver);

    # Create a valid config for the test suite
    # Default testing config path: /usr/share/kube-virt[-<rel>]/manifests/testing/default-config.json
    if ($kubevirt_ver lt "0.50.0") {
        $test_suite_conf = '/tmp/local-config.json';
        assert_script_run(qq(cat > $test_suite_conf <<EOF
{
    "storageClassLocal":       "local-path",
    "storageClassHostPath":    "host-path",
    "storageClassHostPathSeparateDevice":    "host-path-sd",
    "storageClassBlockVolume": "block-volume",
    "storageClassRhel":        "rhel",
    "storageClassWindows":     "windows",
    "manageStorageClasses":     true
}
EOF
(exit \$?)));
    } else {
        $test_suite_conf = '/tmp/longhorn-config.json';
        assert_script_run(qq(cat > $test_suite_conf <<EOF
{
    "storageClassRhel":        "longhorn-default",
    "storageClassWindows":     "longhorn-default",
    "storageRWXFileSystem":    "longhorn-default",
    "storageRWXBlock":         "longhorn-migratable",
    "storageRWOFileSystem":    "longhorn-wffc",
    "storageRWOBlock":         "longhorn-migratable",
    "storageSnapshot":         "longhorn-default"
}
EOF
(exit \$?)));
    }

    my $result_dir = '/tmp/artifacts';
    record_info('Create artifacts path', $result_dir);
    assert_script_run("mkdir -p $result_dir");

    # Run virt-tests command for each go test files
    if (check_var('KUBEVIRT_TEST', 'full')) {
        $test_scope_conf = 'full-tests.conf';
        @kubevirt_tests = @full_tests;
    } elsif (check_var('KUBEVIRT_TEST', 'core')) {
        $test_scope_conf = 'core-tests.conf';
        @kubevirt_tests = @core_tests;
    }
    # SLE 16.0 has no Config::Tiny for the SUT, so parse the test sections on
    # the worker, the same way as config_parser.pl does
    my $test_config = Config::Tiny->read_string(get_test_data("virt_autotest/kubevirt_tests/$test_scope_conf"));

    my ($ginkgo_focus, $ginkgo_skip, $extra_opt, $specific_test, $ginkgo_v2);
    my ($go_test, $skip_test, $server_ip, $nic_name);
    my ($artifacts, $junit_xml, $test_log, $test_cmd, $num_of_skipped);
    my $retry_times = get_var('FAILED_RETRY');
    my $pre_rel_reg = get_required_var('PREVIOUS_RELEASE_REGISTRY');
    my $pre_rel_tag = get_required_var('PREVIOUS_RELEASE_TAG');
    my $additional_reg_tag = "-previous-release-registry=$pre_rel_reg -previous-release-tag=$pre_rel_tag";

    our $local_registry_fqdn;
    my ($private_reg, $container_tag, $utility_container_tag);
    $private_reg = "$local_registry_fqdn:5000";
    # Dynamically get the value of the parameter "-container-tag" and "-previous-utility-container-tag or -utility-container-tag"
    $container_tag = (split('-', $kubevirt_ver))[0];
    # Up to 1.7.0 the previous release provides the utility images. Later releases use the tested version.
    $utility_container_tag = package_version_cmp($kubevirt_ver, '1.7.0') > 0 ? $container_tag : (split('-', $pre_rel_tag))[0];
    # Check if the container tag exists in local private registry
    my $reg_tags = script_output("curl $private_reg/v2/alpine-container-disk-demo/tags/list | jq -r '.tags[]' | sort -V");
    die "Container tag $container_tag is not mirrored in the private registry $private_reg, present tags:\n$reg_tags" if ($reg_tags !~ /^\Q$container_tag\E$/m);

    if (package_version_cmp($kubevirt_ver, '0.50.0') >= 0 && package_version_cmp($kubevirt_ver, '1.7.0') <= 0) {
        $additional_reg_tag = "$additional_reg_tag " .
          "-container-prefix=$private_reg -container-tag=$container_tag " .
          "-previous-utility-container-registry=$private_reg " .
          "-previous-utility-container-tag=$utility_container_tag";
    } elsif (package_version_cmp($kubevirt_ver, '1.7.0') > 0) {
        # The utility image carries the test tooling of the tested version, so it must be mirrored too
        my $util_tags = script_output("curl $private_reg/v2/alpine-with-test-tooling-container-disk/tags/list | jq -r '.tags[]' | sort -V");
        die "Utility container tag $utility_container_tag is not mirrored in the private registry $private_reg, present tags:\n$util_tags" if ($util_tags !~ /^\Q$utility_container_tag\E$/m);
        $additional_reg_tag = "$additional_reg_tag " .
          "-container-prefix=$private_reg -container-tag=$container_tag " .
          "-utility-container-prefix=$private_reg " .
          "-utility-container-tag=$utility_container_tag";
    }

    $ginkgo_focus = get_var('GINKGO_FOCUS');
    if ($ginkgo_focus) {
        $ginkgo_skip = get_var('GINKGO_SKIP');
        $extra_opt = get_var('EXTRA_OPT');
        $specific_test = 'test' . int(rand(999));

        $ginkgo_skip = "|$ginkgo_skip" if (defined($ginkgo_skip));
        record_info($specific_test, $ginkgo_focus);
        $result_dir = "$result_dir/$specific_test";
        assert_script_run("mkdir -p $result_dir");

        $junit_xml = "$result_dir/$specific_test.xml";
        $test_log = "$result_dir/$specific_test.log";

        if ($kubevirt_ver lt "1.0.0") {
            $ginkgo_v2 = "--ginkgo.focus='$ginkgo_focus' " .
              "--ginkgo.skip='QUARANTINE$ginkgo_skip' " .
              "--ginkgo.slow-spec-threshold 60s " .
              "--ginkgo.v=true --ginkgo.trace=true " .
              "--ginkgo.progress=true";
        } else {
            $ginkgo_v2 = "--ginkgo.focus='$ginkgo_focus' " .
              "--ginkgo.skip='QUARANTINE$ginkgo_skip' " .
              "--ginkgo.poll-progress-after 60s " .
              "--ginkgo.v=true --ginkgo.trace=true " .
              "--ginkgo.show-node-events";
        }

        $test_cmd = "virt-tests $ginkgo_v2 -kubeconfig=/root/.kube/config " .
          "-kubectl-path=`which kubectl` -virtctl-path=`which virtctl` " .
          "-installed-namespace=kubevirt -deploy-testing-infra=false " .
          "-config=$test_suite_conf -dns-service-name=rke2-coredns-rke2-coredns " .
          "$extra_opt $additional_reg_tag " .
          "-test.v=true -apply-default-e2e-configuration " .
          "-artifacts=$artifacts -junit-output=$junit_xml " .
          "2>&1 | tee $test_log";

        record_info("Run test cmd", $test_cmd);
        script_run($test_cmd, timeout => 7200);
        send_key 'ctrl-c';
        save_screenshot;
        $if_case_fail = 1 if (script_output("tail -1 $test_log") eq 'FAIL');
    } else {
        foreach my $section (@kubevirt_tests) {
            my $section_config = $test_config->{$section};
            $go_test = $section_config->{GINKGO_FOCUS} // '';
            # Keep the '|' separator before GINKGO_SKIP like config_parser.pl
            $skip_test = exists $section_config->{GINKGO_SKIP} ? "|$section_config->{GINKGO_SKIP}" : '';
            $extra_opt = $section_config->{EXTRA_OPT} // '';
            record_info($section, join("\n", $go_test, $skip_test, $extra_opt));

            if ($section eq 'migration_test') {
                assert_script_run("kubectl delete net-attach-def migration-cni -n kubevirt") if (!script_run("kubectl get net-attach-def -A | grep migration-cni"));
                $server_ip = script_output("nslookup " . get_required_var('SUT_IP') . "|sed -n '5,1p'|awk -F' ' '{print \$2}'");
                $nic_name = script_output("ip addr | grep $server_ip/ | awk -F' ' '{print \$NF}'");
                $extra_opt = "-migration-network-nic=$nic_name";
            }

            $artifacts = "$result_dir/$section";
            $junit_xml = "$result_dir/${section}.xml";
            $test_log = "$result_dir/${section}.log";

            if ($go_test =~ /\.go$/) {
                $ginkgo_focus = "--ginkgo.focus-file='$go_test' ";
            } else {
                $ginkgo_focus = "--ginkgo.focus='$go_test' ";
            }

            if ($kubevirt_ver lt "1.0.0") {
                $ginkgo_v2 = $ginkgo_focus .
                  "--ginkgo.skip='QUARANTINE$skip_test' " .
                  "--ginkgo.slow-spec-threshold 60s " .
                  "--ginkgo.v=true --ginkgo.trace=true " .
                  "--ginkgo.progress=true " .
                  "--ginkgo.timeout=24h";
            } else {
                $ginkgo_v2 = $ginkgo_focus .
                  "--ginkgo.skip='QUARANTINE$skip_test' " .
                  "--ginkgo.poll-progress-after 60s " .
                  "--ginkgo.v=true --ginkgo.trace=true " .
                  "--ginkgo.show-node-events " .
                  "--ginkgo.timeout=24h";
            }

            $test_cmd = "virt-tests $ginkgo_v2 -kubeconfig=/root/.kube/config " .
              "-kubectl-path=`which kubectl` -virtctl-path=`which virtctl` " .
              "-installed-namespace=kubevirt -deploy-testing-infra=false " .
              "-config=$test_suite_conf -dns-service-name=rke2-coredns-rke2-coredns " .
              "$extra_opt $additional_reg_tag " .
              "-test.v=true -apply-default-e2e-configuration " .
              "-artifacts=$artifacts -junit-output=$junit_xml " .
              "2>&1 | tee $test_log";

            $retry_times = 1 unless ($retry_times);
            my $n_runs = 1;
            while ($n_runs <= $retry_times) {
                record_info("Run count: $n_runs", $test_cmd);
                script_run($test_cmd, timeout => 7200);
                send_key 'ctrl-c';
                save_screenshot;
                last if (script_output("tail -1 $test_log") eq 'PASS');
                $n_runs++;
            }
            send_key 'ctrl-c';
            assert_script_run("sed -i 's/\\(KubeVirt Tests Suite\\|Tests Suite\\)/$section/g' $junit_xml");
            $if_case_fail = 1 if (script_output("tail -1 $test_log") eq 'FAIL');
        }
    }

    $self->generate_test_report($result_dir);
    $self->upload_test_results($result_dir);
}

sub generate_test_report {
    my ($self, $result_dir) = @_;

    my $build_xml = "/tmp/buildTestReports.xml";
    my $html_dir = "$result_dir/html";

    # Remove duplicate skipped testcases from xml result files
    my $deduplication_script = "remove_dup_skipped_tests.py";
    assert_script_run("curl " . data_url("virt_autotest/kubevirt_tests/$deduplication_script") . " -o $deduplication_script");
    assert_script_run("python3 $deduplication_script $result_dir");

    my $xsl_file = "junit-noframes.xsl";
    assert_script_run("curl " . data_url("virt_autotest/kubevirt_tests/$xsl_file") . " -o $xsl_file");
    assert_script_run("mv $xsl_file /tmp");

    record_info('Generate test report', '');
    assert_script_run(qq(cat > $build_xml <<__END
<project name="genTestReport" default="gen" basedir="$result_dir">
    <description>
        Generate the HTML report from JUnit XML files
    </description>
    <target name="gen">
        <property name="genReportDir" location="$result_dir"/>
        <delete dir="$html_dir"/>
        <mkdir dir="$html_dir"/>
        <junitreport todir="$result_dir">
            <fileset dir="$result_dir">
                <include name="*.xml" />
            </fileset>
            <report format="noframes" todir="$html_dir" styledir="/tmp">
                <param name="TITLE" expression="KubeVirt Test Results"/>
            </report>
        </junitreport>
    </target>
</project>
__END
(exit \$?)));

    # Generate the reports and register their cases in openQA.
    assert_script_run("ant -buildfile $build_xml");
    parse_extra_log(XUnit => "$result_dir/TESTS-TestSuites.xml");
}

sub upload_test_results {
    my ($self, $result_dir) = @_;

    my $test_artifacts = "/tmp/test_result_artifacts.tar.gz";
    my $html_dir = "$result_dir/html";

    record_info('Upload results', '');
    assert_script_run("rm -f $test_artifacts") if (!script_run("ls $test_artifacts"));

    if (!script_run("ls $result_dir")) {
        # Compress test artifacts & logs as a tarball and upload to openqa job logs & assets
        assert_script_run("tar czvf $test_artifacts $result_dir");
        upload_logs($test_artifacts, log_name => basename($test_artifacts));

        my @log_files = split(/\n/, script_output("ls $result_dir | grep .log"));
        upload_logs("$result_dir/$_", log_name => "$_") foreach @log_files;

        my @html_files = split(/\n/, script_output("ls -1 -F $html_dir"));
        my ($orig_filename, $new_filename);
        foreach (@html_files) {
            # Workaround for the uploaded file name with space
            if ($_ =~ /\s+/) {
                $orig_filename = $_;
                $_ =~ s/\s+/_/g;
                $new_filename = $_;
                assert_script_run("mv '$html_dir/$orig_filename' $html_dir/$_");
                assert_script_run("sed -i 's/$orig_filename/$new_filename/g' $html_dir/*");
            }
            upload_logs("$html_dir/$_", log_name => "$_");
        }

        my $openqa_url = get_var('OPENQA_URL');
        my $job_id = get_current_job_id();
        record_info('HTML report URL', "$openqa_url/tests/$job_id/file/junit-noframes.html");
    }
}

sub upload_cluster_diagnostics {
    # Collect the state of the cluster to find out why a pod does not become
    # ready, for example a node-helper init container that cannot pull an image.
    # Every command only reads, so it cannot die and does not change the result.
    script_run('export PATH=$PATH:/opt/rke2/bin:/var/lib/rancher/rke2/bin KUBECONFIG=/etc/rancher/rke2/rke2.yaml');
    # kubectl is missing when the RKE2 setup failed early
    return if script_run('command -v kubectl');

    my $kubectl = 'kubectl --request-timeout=30s';
    my %opts = (screenshot => 0, timeout => 180);
    my @reports = (
        ['nodes', "$kubectl get nodes -o wide"],
        ['pods', "$kubectl get pods -A -o wide"],
        ['events', "$kubectl get events -A --sort-by=.lastTimestamp"],
        ['kubevirt_ci_pods', "$kubectl -n kubevirt-ci describe pods"],
        ['kubevirt_pods', "$kubectl -n kubevirt describe pods"],
        ['cdi_pods', "$kubectl -n cdi describe pods"]
    );
    # Logs of the node-helper pods and of the KubeVirt pods, for example the
    # crash looping disks-images-provider.
    push @reports, pod_log_reports($kubectl, 'kubevirt-ci', 'kubevirt_ci_logs');
    push @reports, pod_log_reports($kubectl, 'kubevirt', 'kubevirt_logs');

    foreach my $report (@reports) {
        save_and_upload_log("($report->[1]) 2>&1", "/tmp/cluster_$report->[0].log", {%opts});
    }
}

sub pod_log_reports {
    my ($kubectl, $namespace, $name) = @_;
    # Logs of all containers, including the init containers, of all pods in
    # the namespace. The previous containers do not always exist, so errors
    # are kept.
    my @reports;
    foreach my $log ('', '--previous') {
        my $suffix = $log ? '_previous' : '';
        push @reports, ["$name$suffix", "for p in \$($kubectl -n $namespace get pods -o name); do echo \"=== \$p\"; $kubectl -n $namespace logs \$p --all-containers --prefix --timestamps $log; done"];
    }
    return @reports;
}

sub post_fail_hook {
    my $self = shift;

    select_console 'log-console';
    save_and_upload_log('dmesg', '/tmp/dmesg.log', {screenshot => 0});
    save_and_upload_log('systemctl list-units -l', '/tmp/systemd_units.log', {screenshot => 0});
    save_and_upload_systemd_unit_log('rke2-server.service');
    upload_cluster_diagnostics();
    upload_node_logs();
    upload_host_selinux_report();
}

1;
