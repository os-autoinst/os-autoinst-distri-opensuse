# SUSE's openQA tests
#
# Copyright 2021 SUSE LLC
# SPDX-License-Identifier: FSFAP
#
# Summary: Install pynfs/cthon04 testsuite
# Maintainer: Yong Sun <yosun@suse.com>
package install;

use 5.018;
use Mojo::Base 'opensusebasetest';
use utils;
use testapi;
use serial_terminal 'select_serial_terminal';
use package_utils 'install_package';
use Kernel::nfs qw(create_export configure_nfs_server restart_nfs_server wait_nfs_grace_period);
use repo_tools 'add_qa_head_repo';
use version_utils qw(is_sle is_tumbleweed);

sub install_dependencies_pynfs {
    my @deps = qw(
      git
      krb5-devel
      python3-devel
      swig
      python3-gssapi
      python3-ply
      nfs-client
      nfs-kernel-server
    );
    push(@deps, 'python3-standard-xdrlib') if (is_sle('16+') || is_tumbleweed);
    install_package(join(' ', @deps), trup_apply => 1);
}

sub install_dependencies_cthon04 {
    my @deps = qw(
      git
      gcc
      make
      patch
      nfs-client
      nfs-kernel-server
      libtirpc-devel
      time
    );
    install_package(join(' ', @deps), trup_apply => 1);
}

sub install_from_repo {
    my $pkg = shift;

    add_qa_head_repo(priority => 100);
    install_package("$pkg nfs-client nfs-kernel-server", trup_apply => 1);
    record_info("$pkg version", script_output("rpm -q $pkg"));
}

sub install_testsuite {
    my $testsuite = shift;
    my ($url, $rel);

    if (get_var("PYNFS")) {
        return install_from_repo('pynfs') if get_var('PYNFS_INSTALL', 'from_repo') eq 'from_repo';

        $url = get_var('PYNFS_GIT_URL', 'git://git.linux-nfs.org/projects/cdmackay/pynfs.git');
        $rel = get_var('PYNFS_RELEASE');
        $rel = "-b $rel" if ($rel);

        install_dependencies_pynfs;
        assert_script_run("git clone $url $rel && cd ./pynfs");
        # workaround poo#178288 all pynfs fails in DELEG2
        assert_script_run('git checkout 81a4693305abb42ffd16e77a4808a1a607693476~');
        assert_script_run('./setup.py build && ./setup.py build_ext --inplace');
    }
    elsif (get_var("CTHON04")) {
        return install_from_repo('cthon04') if get_var('CTHON04_INSTALL', 'from_repo') eq 'from_repo';

        $url = get_var('CTHON04_GIT_URL', 'git://git.linux-nfs.org/projects/steved/cthon04.git');
        $rel = get_var('CTHON04_RELEASE');
        $rel = "-b $rel" if ($rel);

        install_dependencies_cthon04;
        assert_script_run("git clone -q --depth 1 $url && cd ./cthon04");
        assert_script_run('make');
    }
    else {
        die 'PYNFS or CTHON04 variable is mandatory';
    }

    record_info('git version', script_output('git log -1 --pretty=format:"git-%h" | tee'));
}

sub setup_nfs_server {
    my $nfsversion = shift;

    create_export('/var/exportdir', '*', 'rw,no_root_squash,insecure', mode => '755');
    configure_nfs_server($nfsversion, conf => '/etc/nfs.conf.local');
    restart_nfs_server();
    wait_nfs_grace_period();
}

sub run {
    my $version = get_required_var("NFSVERSION");

    select_serial_terminal;

    # Disable PackageKit
    quit_packagekit;

    install_testsuite;
    setup_nfs_server($version);
}

sub test_flags {
    return {fatal => 1};
}

1;
