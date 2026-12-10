# Copyright 2023-2026 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Test Elemental container image
#   This image is used as a base to build an Elemental container image.
#   Then, that image will be used to build a Host OS on top, so
#   it includes the kernel, firmware, bootloader, etc.
#
# Maintainer: unified-core@suse.com, ldevulder@suse.com

use Mojo::Base 'opensusebasetest';
use testapi;
use elemental3;
use serial_terminal qw(select_serial_terminal);
use utils qw(file_content_replace);

=head2 prepare_config_script

 prepare_config_script( config_dir => <value>, config_file => <value> [, rootpwd => <value> ] );

Download and prepare configuration script for Elemental OS.

=cut

sub prepare_config_script {
    my (%args) = @_;

    assert_script_run("curl -sf -o $args{config_dir}/$args{config_file} "
          . data_url("elemental3/$args{config_file}"));
    if ($args{rootpwd}) {
        file_content_replace(
            "$args{config_dir}/$args{config_file}",
            '--sed-modifier' => 'g',
            '%TEST_PASSWORD%' => "$args{rootpwd}"
        );
    }
    assert_script_run("chmod 755 $args{config_dir}/$args{config_file}");
}

=head2 build_installer_cmd

 build_installer_cmd( config_dir => <value>, image => <value>, img_filename => <value>,
                      rootpwd => <value>, timeout => <value>, type => <value> );

Create an OS image with `build-installer` command by using the specified
containerized OS image.

=cut

sub build_installer_cmd {
    my (%args) = @_;
    my $krnlcmdline = get_required_var('KERNEL_CMD_LINE');
    my $isocmdline = get_var('ISO_CMD_LINE', '');
    my $config_file = 'config.sh';
    my $iso_config_file = 'config-iso.sh';
    my $device = get_var('INSTALL_DISK', '/dev/vda');

    # Configure the systemd sysexts
    my $overlay_dir = get_sysext(
        tmpdir => $args{config_dir},
        uri => $args{image},
        timeout => $args{timeout}
    );

    # Prepare configuration scripts
    prepare_config_script(
        config_dir => $args{config_dir},
        config_file => $config_file,
        rootpwd => $args{rootpwd}
    );
    prepare_config_script(
        config_dir => $args{config_dir},
        config_file => $iso_config_file
    );

    record_info('ISO', 'Generate and upload ISO image');

    # Generate OS image
    elemental3ctl_cmd(
        cmd => "--debug build-installer --type $args{type} --output /config --name $args{img_filename} --os-image $args{image} --cmdline '$isocmdline' --config /config/$iso_config_file --install-overlay dir:///extensions --install-config /config/$config_file --install-cmdline '$krnlcmdline' --install-target $device",
        uri => $args{image},
        config_dir => $args{config_dir},
        overlay_dir => $overlay_dir,
        timeout => $args{timeout}
    );

    # Move ISO image to current directory
    assert_script_run("mv $args{config_dir}/$args{img_filename}.iso .");

    # Return ISO image
    return ("$args{img_filename}.iso");
}

=head2 customize_cmd

 customize_cmd( config_dir => <value>, elemental3_uri => <value>, hddsize => <value>,
                k8s => <value>, manifest_uri => <value>, rootpwd => <value>,
                template => <value>, timeout => <value> );

Create an OS image with `customize` command by using the specified
release-manifest.

=cut

sub customize_cmd {
    my (%args) = @_;
    my $crypto_policy = get_var('CRYPTO_POLICY', '');
    my $device = get_var('INSTALL_DISK', '/dev/vda');
    my $krnlcmdline = get_required_var('KERNEL_CMD_LINE');
    my $type = get_required_var('IMAGE_TYPE');
    my $initial_hddsize = '4';
    my $out = "$args{img_filename}.iso";

    # Download build configuration files
    assert_script_run("cd $args{config_dir}");
    assert_script_run('curl ' . data_url("elemental3/templates/$args{template}/") . ' | cpio -ivd');

    # Redefine configuration path
    $args{config_dir} .= "/data";

    # Add 'oci://' in release-manifest URI if nothing is set
    $args{manifest_uri} = 'oci://' . $args{manifest_uri}
      unless $args{manifest_uri} =~ /:\/\//;

    # Configure the build
    $out = "$args{img_filename}.qcow2" if ($type =~ m/raw/);
    # NOTE: some variables can be empty/undef, so double-quotes are expected here!
    file_content_replace(
        "$args{config_dir}/butane.yaml",
        '--sed-modifier' => 'g',
        '%TEST_PASSWORD%' => "$args{rootpwd}",
        '%K8S%' => "$args{k8s}"
    );
    file_content_replace(
        "$args{config_dir}/install.yaml",
        '--sed-modifier' => 'g',
        '%CRYPTO_POLICY%' => "$crypto_policy",
        '%HDDSIZE%' => "$initial_hddsize",
        '%INSTALL_DISK%' => "$device",
        '%KERNEL_CMD_LINE%' => "$krnlcmdline"
    );
    file_content_replace(
        "$args{config_dir}/release.yaml",
        '--sed-modifier' => 'g',
        '%RELEASE_MANIFEST_URI%' => "$args{manifest_uri}",
        '%K8S%' => "$args{k8s}"
    );
    if ($args{template} =~ m/default/) {
        file_content_replace(
            "$args{config_dir}/kubernetes/helm/values/elemental-lifecycle-manager.yaml",
            '--sed-modifier' => 'g',
            '%LCM_REGISTRY%' => get_var('LCM_REGISTRY', 'registry.suse.com/elemental/elemental-lifecycle-manager'),
            # Optional image tag, 'latest' if not set
            '%LCM_TAG%' => get_var('LCM_TAG', 'latest')
        );
    }

    if ($args{template} =~ m/recovery/) {
        # NOTE: some variables can be empty/undef, so double-quotes are expected here!
        file_content_replace(
            "$args{config_dir}/custom/scripts/50-firstboot.sh",
            '--sed-modifier' => 'g',
            '%INSTALL_DISK%' => "$device"
        );
    } else {
        if (get_var('CLUSTER_TYPE', '') =~ /(singlenode|multinode)/) {
            my $cluster_yaml = "$args{config_dir}/kubernetes/cluster.yaml";

            # K8s configuration file
            assert_script_run(
                "curl -sf -o $cluster_yaml "
                  . data_url('elemental3/cluster.yaml')
            );

            # For single-node
            if (check_var('CLUSTER_TYPE', 'singlenode')) {
                # Keep configuration for first node only
                assert_script_run(
                    "sed -i -e '/- hostname: node02/,/^network:/ { /^network:/!d }' $cluster_yaml"
                );
                assert_script_run("rm -f $args{config_dir}/network/node0[2-9]*.yaml");
            }
        } else {
            # Remove network configuration and k8s-preinstall service, as this is only useful
            # for the single-node and multi-node tests
            assert_script_run("rm -rf $args{config_dir}/network");
            assert_script_run(
                "sed -i '/name: k8s-preinstall.service/,\$d' $args{config_dir}/butane.yaml"
            );
        }

        # We need to add SUSE CA into generated OS image,
        # as Dev artifacts does not have the standard CA
        # NOTE: we can't use file_content_replace here as the
        # CA line has too many characters, so the function fails
        my $ca = '/usr/share/pki/trust/anchors/SUSE_Trust_Root.crt.pem';
        my $ca_cmd = "printf '%0.1s' ' '{1..4}; base64 -w0 $ca";
        # Kubernetes secret, used by the pods (e.g. LCM)
        assert_script_run(
            "($ca_cmd) >> $args{config_dir}/kubernetes/manifests/internal-suse-ca.yaml"
        );
        # Host file, used by containerd to pull images from the internal registries
        # NOTE: '|' is used as sed delimiter, as base64 output can contain '/'
        assert_script_run(
            "sed -i \"s|%INTERNAL_CA%|\$(base64 -w0 $ca)|\" $args{config_dir}/butane.yaml"
        );

        # In multi-machine mode we don't have access to internal DNS, so we need
        # to create a hosts file for K8s cluster (done in K8s cluster tests)
        # NOTE: maybe not the more elegant way to do this but it works
        # (and it can be improved later)
        # TODO: use a support-server to add a DNS server with internal LAN access?
        # NOTE: the first toolbox call pulls the container image, this can be slow
        assert_script_run('toolbox -- zypper -n in bind-utils', timeout => 600);
        my $static_hosts = '';
        foreach my $s (split(',', get_var('STATIC_HOSTS', ''))) {
            my $ip = script_output("toolbox -- dig +short ${s} | grep ^[1-9]") =~ s/\R//r;
            # Add some spaces in front to comply with yaml
            $static_hosts .= " " x 12 . "${ip} ${s}\\n";
        }
        # Remove the last newline, otherwise sed will fail
        $static_hosts =~ s@\\n$@@;
        # NOTE: some variables can be empty/undef, so double-quotes are expected here!
        file_content_replace(
            "$args{config_dir}/butane.yaml",
            '%STATIC_HOSTS%' => "$static_hosts"
        );
    }

    # Generate OS image
    elemental3_cmd(
        config_dir => $args{config_dir},
        cmd => "--debug customize --type $type --output /config/uc_image.$type",
        uri => $args{elemental3_uri},
        timeout => $args{timeout}
    );

    # Convert RAW to QCOW2 if needed
    # NOTE: './' is needed in front of $out as the filename contains a ':' in it
    if ($type =~ m/raw/) {
        assert_script_run(
            "qemu-img convert -p -f raw -O qcow2 $args{config_dir}/uc_image.$type ./$out",
            timeout => $args{timeout}
        );

        # Extend HDD image to needed size
        assert_script_run(
            "qemu-img resize ./$out $args{hddsize}G",
            timeout => $args{timeout}
        );
    }
    elsif ($type =~ m/iso/) {
        assert_script_run("mv $args{config_dir}/uc_image.$type '$out'");
    }

    # Return OS image
    return ($out);
}

=head2 extract_iso

 extract_iso( image=> <value>, img_filename => <value>, timeout => <value> );

Extract ISO image from container.

=cut

sub extract_iso {
    my (%args) = @_;

    my $runtime = get_required_var('CONTAINER_RUNTIMES');
    my $out = "$args{img_filename}.iso";
    my $iso_dir = 'iso_out';

    # Copy the full '/iso' directory, so the ISO file name is not needed
    assert_script_run("$runtime pull $args{image}", timeout => $args{timeout});
    my $run_id = script_output("$runtime create $args{image}");
    assert_script_run("$runtime cp ${run_id}:/iso ${iso_dir}");
    assert_script_run("$runtime rm ${run_id}");

    # The container must have only one ISO image
    my @isos = split(/\n/, script_output("ls -1 ${iso_dir}/*.iso"));
    die("Expected one ISO image in '$args{image}', found " . scalar(@isos))
      unless (@isos == 1);
    assert_script_run("mv $isos[0] '$out'");

    # Return OS image
    return ($out);
}

=head2 install_cmd

 install_cmd( hddsize => <value>, config_dir => <value>, image => <value>,
              img_filename => <value>, rootpwd => <value>, timeout => <value> );

Create an OS image with `install` command by using the specified
containerized OS image.

=cut

sub install_cmd {
    my (%args) = @_;
    my $krnlcmdline = get_required_var('KERNEL_CMD_LINE');
    my $config_file = 'config.sh';
    my $device = '/dev/nbd0';

    # Configure the systemd sysexts
    my $overlay_dir = get_sysext(
        tmpdir => $args{config_dir},
        uri => $args{image},
        timeout => $args{timeout}
    );

    # OS configuration script
    prepare_config_script(
        config_dir => $args{config_dir},
        config_file => $config_file,
        rootpwd => $args{rootpwd}
    );

    record_info('QCOW2', 'Generate and upload QCOW2 image');

    # Create a qcow2 image and mount it
    assert_script_run(
        "qemu-img create -f qcow2 $args{config_dir}/$args{img_filename}.qcow2 $args{hddsize}G"
    );
    assert_script_run('modprobe nbd max_part=16');
    assert_script_run(
        "qemu-nbd -c $device $args{config_dir}/$args{img_filename}.qcow2");

    # Generate OS image
    elemental3ctl_cmd(
        cmd => "--debug install --cmdline '$krnlcmdline' --os-image $args{image} --overlay dir:///extensions --config /config/$config_file --target $device",
        uri => $args{image},
        device => $device,
        config_dir => $args{config_dir},
        overlay_dir => $overlay_dir,
        timeout => $args{timeout}
    );

    # Disconnect the qcow2 image
    assert_script_run("sync ; qemu-nbd -d $device");

    # Return HDD image
    return ("$args{config_dir}/$args{img_filename}.qcow2");
}

sub run {
    my $arch = get_required_var('ARCH');
    my $k8s = get_required_var('K8S');
    my $hddsize = get_var('HDDSIZEGB', '30');
    my $rootpwd = get_required_var('TEST_PASSWORD');
    my $img_filename = get_required_var('IMG_NAME');
    # TODO: remove the TOTEST_PATH fallback
    my $totest_path = get_var('TOTEST_PATH');
    my $template = get_var('TEMPLATE', 'default');
    my $timeout = 900;
    my $out_file;

    # Clean image filename (useful for cloned jobs)
    $img_filename =~ tr/\/#/_/;

    # Disambiguate image filename if CLUSTER_TYPE is set to prevent
    # concurrent generator jobs from overwriting each other's assets
    if (my $cluster_type = get_var('CLUSTER_TYPE')) {
        $img_filename .= "-$cluster_type" unless $img_filename =~ /$cluster_type/;
    }

    # No GUI, easier and quicker to use the serial console
    select_serial_terminal();

    # NOTE: there is not enough space on /tmp, so we need to change TMPDIR.
    my $tmpdir = '/root/tmp';
    assert_script_run("mkdir -m 1777 -p $tmpdir && export TMPDIR=$tmpdir");

    # Use a crypted password
    my $hashpwd = script_output("openssl passwd -6 $rootpwd");

    # Create HDD image with different commands
    if (check_var('TESTED_CMD', 'install')
        || check_var('TESTED_CMD', 'build_installer_iso'))
    {
        my $kernel_type = get_required_var('KERNEL_TYPE');
        my $kernel = "base-os-kernel-$kernel_type-";
        my $uri = get_var('CONTAINER_IMAGE_TO_TEST') || get_artifact_uri(
            url => $totest_path,
            arch => $arch,
            regex => ".*${kernel}\([0-9]*\\..*\)-\(.*\)"
        );

        $out_file = install_cmd(
            arch => $arch,
            config_dir => $tmpdir,
            hddsize => $hddsize,
            image => $uri,
            img_filename => $img_filename,
            rootpwd => $hashpwd,
            timeout => $timeout,
        ) if (check_var('TESTED_CMD', 'install'));

        $out_file = build_installer_cmd(
            config_dir => $tmpdir,
            image => $uri,
            img_filename => $img_filename,
            rootpwd => $hashpwd,
            timeout => $timeout,
            type => 'iso'
        ) if (check_var('TESTED_CMD', 'build_installer_iso'));
    }

    if (check_var('TESTED_CMD', 'customize')
        || check_var('TESTED_CMD', 'customize_recovery'))
    {
        my $k8s = get_required_var('K8S');
        my $k8s_version_prefix = get_required_var('K8S_VERSION_PREFIX');
        my $uri = get_var('CONTAINER_IMAGE_TO_TEST') || get_artifact_uri(
            url => $totest_path,
            arch => $arch,
            regex =>
              ".*${k8s}-manifest-\(${k8s_version_prefix}.*\)-\(.*\)"
        );

        my $elemental3_uri = get_var('ELEMENTAL_IMAGE_TO_TEST') || get_artifact_uri(
            url => $totest_path,
            arch => $arch,
            regex => ".*elemental-\([0-9]\\..*\)-\(.*\)"
        );

        $out_file = customize_cmd(
            config_dir => $tmpdir,
            elemental3_uri => $elemental3_uri,
            hddsize => $hddsize,
            img_filename => $img_filename,
            k8s => $k8s,
            manifest_uri => $uri,
            rootpwd => $hashpwd,
            template => $template,
            timeout => $timeout
        );
    }

    if (check_var('TESTED_CMD', 'extract_iso')) {
        my $kernel_type = get_required_var('KERNEL_TYPE');
        my $kernel = "base-os-kernel-$kernel_type-iso-";
        my $uri = get_var('CONTAINER_IMAGE_TO_TEST') || get_artifact_uri(
            url => $totest_path,
            arch => $arch,
            regex => ".*${kernel}\([0-9]*\\..*\)-\(.*\)"
        );

        $out_file = extract_iso(
            image => $uri,
            img_filename => $img_filename,
            timeout => $timeout
        );
    }

    # Upload OS image
    upload_asset("$out_file", 1);
}

sub post_run {
    my ($self) = @_;
    $self->{post_run} = 1;

    # NOTE: '/root/tmp' is hardcoded for now
    my $tmpdir = '/root/tmp';

    # Upload files modified during the test run for debugging purposes.
    my @files_to_upload = split(/\n/, script_output("find $tmpdir -type f ! -name '*.raw*' ! -name '*.qcow2*'", proceed_on_failure => 1));
    upload_logs($_, failok => 1) foreach (@files_to_upload);

    # Create a tarball file with all and upload it
    # NOTE: NAME variable is the only value that is unique per job!
    my $tar_file = get_required_var('NAME') . '_manifest.tar.bz2';
    script_run("cd ${tmpdir} ; tar --exclude='*.raw*' --exclude='*.qcow2*' --exclude='*.iso*' -cvjf $tar_file *", timeout => 240);
    upload_asset("$tar_file", 1);
}

sub post_fail_hook {
    my ($self) = @_;
    $self->post_run() unless $self->{post_run};

    # Execute the common part
    record_info(__PACKAGE__ . ':' . 'post_fail_hook');
    $self->SUPER::post_fail_hook;
}

sub post_run_hook {
    my ($self) = @_;
    $self->post_run() unless $self->{post_run};

    # Execute the common part
    record_info(__PACKAGE__ . ':' . 'post_run_hook');
    $self->SUPER::pre_run_hook;
}

sub test_flags {
    return {fatal => 1, milestone => 1};
}

1;
