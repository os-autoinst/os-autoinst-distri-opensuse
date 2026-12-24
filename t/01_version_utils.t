use strict;
use warnings;
use Test::More;
use Test::Exception;
use Test::Warnings;
use Test::MockModule;

use testapi qw(check_var get_var set_var);

subtest 'check_version' => sub {
    # compare versions if possible
    ok version_utils::check_version($_, '15.5'), "check $_, 15.5" for qw(>15.0 <15.10);
    ok !version_utils::check_version($_, '15.5'), "check $_, 15.5" for qw(=15.50 >=15.10);

    # compare strings if not
    ok version_utils::check_version($_, 'klm'), "check $_, klm" for qw(abc+ 1+ =KLM);

    # die if regex does not match
    for (qw(1.3+ 11-sp1+)) {
        dies_ok { version_utils::check_version($_, '12-sp3', qr/^\d{2}/) } "check $_, 12-sp3, ^\\d{2}";
    }

    # die if compare symbols are wrong
    for (qw(=1.3+ >1.3+ <>1.3 > 12 abc)) {
        dies_ok { version_utils::check_version($_, '12-sp3') } "check $_, 12-sp3";
    }

    ok version_utils::check_version($_, '10.5.0-Maria'), "check $_, 15.5" for qw(>10.4.4 10.4+ >=10.4-Maria >10.3.0-MySQL);
    ok !version_utils::check_version($_, '10.5.1'), "check $_, 10.5.1" for qw(=10.4.9 <10.5.0);
    ok version_utils::check_version('>=10.4', '10.10'), "check that poo#120918 doesn't happen";
    ok version_utils::check_version('>=10.4', '10.10-mariadb'), "check that poo#120918 doesn't happen";
};

subtest 'is_agama' => sub {
    use version_utils 'is_agama';

    ok !is_agama, "check !is_agama by default";

    set_var('AGAMA', 1);
    ok is_agama, "check is_agama with AGAMA=1";
    set_var('AGAMA', undef);

    set_var('INST_AUTO', 1);
    ok is_agama, "check is_agama with INST_AUTO=1";
    set_var('INST_AUTO', undef);

    set_var('FLAVOR', 'agama');
    ok is_agama, "check is_agama with FLAVOR=agama";

    set_var('FLAVOR', 'agama-installer');
    ok is_agama, "check is_agama with FLAVOR=agama-installer";

    set_var('FLAVOR', 'online-installer');
    ok !is_agama, "check !is_agama with FLAVOR=online-installer without opensuse";

    set_var('DISTRI', 'opensuse');
    ok is_agama, "check is_agama with FLAVOR=online-installer and DISTRI=opensuse";

    set_var('FLAVOR', 'offline-install');
    ok is_agama, "check is_agama with FLAVOR=offline-install and DISTRI=opensuse";

    set_var('FLAVOR', 'Server-DVD');
    ok !is_agama, "check !is_agama with FLAVOR=Server-DVD and DISTRI=opensuse";

};


subtest 'is_headless_installation' => sub {
    use version_utils 'is_headless_installation';

    ok !is_headless_installation, "check !is_headless_installation by default";

    set_var('EXTRABOOTPARAMS', 'systemd.unit=multi-user.target');
    ok is_headless_installation, "check is_headless_installation with systemd.unit=multi-user.target";

    set_var('EXTRABOOTPARAMS', 'quiet systemd.unit=multi-user.target console=ttyS0');
    ok is_headless_installation, "check is_headless_installation surrounded by other boot params";

    set_var('EXTRABOOTPARAMS', 'something_else=1');
    ok !is_headless_installation, "check !is_headless_installation with non-matching params";

    set_var('EXTRABOOTPARAMS', undef);
};


subtest 'is_microos' => sub {
    use version_utils 'is_microos';

    set_var('DISTRI', 'microos');

    ok is_microos;

    set_var('DISTRI', undef);

    ok !is_microos;
};

subtest 'is_leap' => sub {
    use version_utils 'is_leap';

    set_var('DISTRI', 'opensuse');
    ok !is_leap, "check !is_leap";

    set_var('VERSION', '42.3');
    ok is_leap, "check is_leap";
    ok is_leap($_), "check $_" for qw(=42.3 <=15.0 >42.1 >=42.3 12+);
    ok !is_leap($_), "check $_" for qw(=15.0 >42.3 <42.3 <13.0 15+);
    dies_ok { is_leap $_ } "check $_" for (qw(42.1:S:A+ =42.3:S:A 12 15- =12+ >1 <15+));

    set_var('VERSION', '42.3:S:A');
    ok is_leap($_), "check $_" for qw(=42.3 <=15.0 <15);
};

subtest 'is_sle' => sub {
    use version_utils 'is_sle';

    set_var('DISTRI', 'opensuse');
    ok !is_sle, "check !is_sle";

    set_var('DISTRI', 'sle');
    ok is_sle, "check is_sle";

    set_var('VERSION', '12');
    ok is_sle, "check is_sle";
    ok is_sle($_), "check $_" for qw(=12 >=12 <=12 12+ <12-sp1 <=15-sp2 <15 11+ >11 >=11 11-sp1+);
    ok !is_sle($_), "check $_" for qw(>12 <12 >12-sp1 15-sp1+ >=15 <=11 <11-sp2);
    dies_ok { is_sle $_ } "check $_" for (qw(12 15- =12+ >1 1-sp1+ <15+ 15-sp1));

    set_var('VERSION', '12-SP2');
    ok is_sle($_), "check $_" for qw(=12-sp2 =12-sP2 <=15 >11-sp3 <12-sp3 >12-sp1 <12-SP3 >12-SP1);

    set_var('VERSION', '16.0');
    ok is_sle($_), "check $_" for qw(=16 =16.0 <16.9 <=16.0 >=16.0 >15-SP2 15-SP7+);
    ok !is_sle($_), "check $_" for qw(>16.1 <15-sp9 <=15 >16 =16.9);
    dies_ok { is_sle $_ } "check $_" for (qw(12 15- =12+ <15+ 16.0 >15_sp2 =XY));
};

subtest 'package_version_cmp' => sub {
    use version_utils 'package_version_cmp';

    ok(package_version_cmp('1.2.3-4.5', '1.2.3-4.5') == 0, '1.2.3-4.5 == 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5.0', '1.2.3-4.5') == 0, '1.2.3-4.5.0 == 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3-4.5.0') == 0, '1.2.3-4.5 == 1.2.3-4.5.0');
    ok(package_version_cmp('1.2.3-4.5.1', '1.2.3-4.5') > 0, '1.2.3-4.5.1 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3-4.5.1') < 0, '1.2.3-4.5 < 1.2.3-4.5.1');
    ok(package_version_cmp('1.2.3-4.6', '1.2.3-4.5') > 0, '1.2.3-4.6 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3-4.6') < 0, '1.2.3-4.5 < 1.2.3-4.6');
    ok(package_version_cmp('1.2.3-5.1', '1.2.3-4.5') > 0, '1.2.3-5.1 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3-5.1') < 0, '1.2.3-4.5 < 1.2.3-5.1');

    ok(package_version_cmp('1.2.0-4.5', '1.2-4.5') == 0, '1.2.0-4.5 == 1.2-4.5');
    ok(package_version_cmp('1.2-4.5', '1.2.0-4.5') == 0, '1.2-4.5 == 1.2.0-4.5');
    ok(package_version_cmp('1.2.3.1-4.5', '1.2.3-4.5') > 0, '1.2.3.1-4.5 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3.1-4.5') < 0, '1.2.3-4.5 < 1.2.3.1-4.5');
    ok(package_version_cmp('1.2.4-4.5', '1.2.3-4.5') > 0, '1.2.4-4.5 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.4-4.5') < 0, '1.2.3-4.5 < 1.2.4-4.5');
    ok(package_version_cmp('1.2.3.4-4', '1.2.3-4.5') > 0, '1.2.3-4.5 > 1.2.3-4.5');
    ok(package_version_cmp('1.2.3-4.5', '1.2.3.4-4') < 0, '1.2.3-4.5 < 1.2.3-4.5');

    ok(package_version_cmp('1.2.3-4.5a', '1.2.3-4.5a') == 0, '1.2.3-4.5a == 1.2.3-4.5a');
    ok(package_version_cmp('1.2.3-4.5a', '1.2.3-4.5b') < 0, '1.2.3-4.5a < 1.2.3-4.5b');
    ok(package_version_cmp('1.2.3-4.5b', '1.2.3-4.5a') > 0, '1.2.3-4.5b > 1.2.3-4.5a');
    ok(package_version_cmp('1.2.3a-4.5', '1.2.3a-4.5') == 0, '1.2.3a-4.5 == 1.2.3-4.5');
    ok(package_version_cmp('1.2.3a-4.5', '1.2.3b-4.5') < 0, '1.2.3a-4.5 < 1.2.3-4.5');
    ok(package_version_cmp('1.2.3b-4.5', '1.2.3a-4.5') > 0, '1.2.3a-4.5 > 1.2.3-4.5');

    ok(package_version_cmp('5.3.18-198.1.g6b7890d', '5.3.18-200.1.g3e09edd') < 0,
        '5.3.18-198.1.g6b7890d < 5.3.18-200.1.g3e09edd ');
    ok(package_version_cmp('5.3.18-200.1.g3e09edd ', '5.3.18-198.1.g6b7890d') > 0,
        '5.3.18-200.1.g3e09edd > 5.3.18-198.1.g6b7890d');

    ok(package_version_cmp('1.2.10+20250410', '1.2.9+20250110') > 0, '1.2.10+20250410 > 1.2.9+20250110');
    ok(package_version_cmp('1.2.9+20250110', '1.2.10+20250410') < 0, '1.2.9+20250110 < 1.2.10+20250410');
    ok(package_version_cmp('1.2.10+20250410', '1.2.9') > 0, '1.2.10+20250410 > 1.2.9');
    ok(package_version_cmp('1.2.9', '1.2.10+20250410') < 0, '1.2.9 < 1.2.10+20250410');
};

subtest 'has_selinux_by_default' => sub {
    use version_utils 'has_selinux_by_default';

    # Test Leap (SELinux not enabled by default)
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', '42.3');
    ok !has_selinux_by_default, "check !has_selinux_by_default for Leap";

    # Test MicroOS (SELinux enabled by default)
    set_var('DISTRI', 'microos');
    set_var('VERSION', '0');
    ok has_selinux_by_default, "check has_selinux_by_default for MicroOS";

    # Test SLE Micro invalid version (SELinux not enabled by default)
    set_var('DISTRI', 'sle-micro');
    set_var('VERSION', '0');
    ok !has_selinux_by_default, "check !has_selinux_by_default for invalid sle-micro";

    # Test SLE Micro 5.3 (SELinux not enabled by default)
    set_var('VERSION', '5.3');
    ok !has_selinux_by_default, "check !has_selinux_by_default for sle-micro 5.3";

    # Test SLE Micro 5.4 (SELinux enabled by default)
    set_var('VERSION', '5.4');
    ok has_selinux_by_default, "check has_selinux_by_default for sle-micro 5.4";

    # Test Tumbleweed (SELinux enabled by default)
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', 'Tumbleweed');
    ok has_selinux_by_default, "check has_selinux_by_default for Tumbleweed";
};

subtest 'has_selinux' => sub {
    use version_utils 'has_selinux';

    # Test SLE Micro 5.4 (enabled by default)
    set_var('DISTRI', 'sle-micro');
    set_var('VERSION', '5.4');
    ok has_selinux, "check has_selinux with default settings (sle-micro 5.4)";

    # Test SLE Micro 5.3 (not enabled by default)
    set_var('VERSION', '5.3');
    ok !has_selinux, "check !has_selinux with default settings (sle-micro 5.3)";

    # Test Tumbleweed (default enabled)
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', 'Tumbleweed');
    ok has_selinux, "check has_selinux for Tumbleweed without SELINUX=1 environment";
    set_var('SELINUX', '1');
    ok has_selinux, "check has_selinux for Tumbleweed with SELINUX=1";
    set_var('SELINUX', '0');
    ok !has_selinux, "check !has_selinux for Tumbleweed with SELINUX=0";

    set_var('SELINUX', '1');
    set_var('SECURITY_MAC', 'apparmor');
    ok !has_selinux, "check !has_selinux for Tumbleweed with SECURITY_MAC=apparmor";

    set_var('SECURITY_MAC', 'selinux');
    ok has_selinux, "check has_selinux for Tumbleweed with SECURITY_MAC=selinux";

};

subtest 'has_yast_by_default' => sub {
    # MicroOS / transactional (is_micro)
    set_var('DISTRI', 'microos');
    ok !version_utils::has_yast_by_default, "";

    # SLE boundary (<16 vs 16.0+)
    set_var('DISTRI', 'sle');
    set_var('VERSION', '15-SP6');
    ok version_utils::has_yast_by_default, "Old SLE versions have yast in patterns_base";
    set_var('VERSION', '16.0');
    ok !version_utils::has_yast_by_default, "New SLE versions don't have yast in patterns_base";

    # Leap boundary (<16.0 vs 16.0+)
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', '15.6');
    ok version_utils::has_yast_by_default, "Old Leap versions have yast in patterns_base";
    set_var('VERSION', '16.0');
    ok !version_utils::has_yast_by_default, "New Leap versions don't have yast in patterns_base";

    # Tumbleweed
    set_var('VERSION', 'Tumbleweed');
    ok !version_utils::has_yast_by_default, "Tumbleweed doesn't have yast in patterns_base";

    set_var('DISTRI', undef);
    set_var('VERSION', undef);
};

subtest 'has_yast' => sub {
    use version_utils 'has_yast';

    set_var('DISTRI', 'opensuse');
    set_var('VERSION', 'Tumbleweed');
    ok !has_yast, "Tumbleweed doesn't have yast in patterns_base";
    set_var('HAS_YAST', '1');
    ok has_yast, "check has_yast with HAS_YAST=1";

    set_var('HAS_YAST', undef);
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', '16.0');
    ok !has_yast, "Leap 16.X doesn't have yast in patterns_base";

    set_var('DISTRI', 'sle');
    set_var('VERSION', '15-SP6');
    ok has_yast, "SLE 15-SP6 has yast in patterns_base";

    set_var('HAS_YAST', '0');
    ok !has_yast, "HAS_YAST=0 can overriden for older systems that have yast in patterns_base";

    set_var('DISTRI', undef);
    set_var('VERSION', undef);
    set_var('HAS_YAST', undef);
};

subtest 'bootloader_tests' => sub {
    use version_utils qw(get_default_bootloader get_bootloader);

    set_var('DISTRI', 'opensuse');
    set_var('FLAVOR', 'Server-DVD');
    set_var('VERSION', 'Tumbleweed');
    set_var('UEFI', '0');
    ok get_default_bootloader eq 'grub2', "Tumbleweed no UEFI is grub2";

    set_var('UEFI', '1');
    ok get_default_bootloader eq 'systemd-boot', "Tumbleweed on UEFI is systemd-boot";

    set_var('DUALBOOT', 1);
    ok get_default_bootloader eq 'systemd-boot', "Tumbleweed on UEFI with DUALBOOT is systemd-boot";
    set_var('DUALBOOT', 0);

    set_var('VERSION', 'Slowroll');
    ok get_default_bootloader eq 'grub2', "Slowroll on UEFI is grub2";

    set_var('VERSION', '16.1');
    ok get_default_bootloader eq 'grub2', "SLE/Leap 16.1 on UEFI is grub2";

    set_var('VERSION', '16.2');
    ok get_default_bootloader eq 'systemd-boot', "SLE/Leap 16.2 on UEFI is systemd-boot";

    set_var('UEFI', '1');
    set_var('VERSION', '16.2');
    set_var('VERSION_UPGRADE_FROM', '15-SP5');
    ok get_bootloader eq 'grub2', "Migration from 15-SP5 to 16.2 on UEFI is grub2";

    set_var('UEFI', '1');
    set_var('VERSION', '16.2');
    set_var('VERSION_UPGRADE_FROM', '15-SP6');
    ok get_bootloader eq 'grub2', "Migration from 15-SP6 to 16.2 on UEFI is grub2";

    set_var('UEFI', '1');
    set_var('VERSION', '16.2');
    set_var('VERSION_UPGRADE_FROM', '15-SP7');
    ok get_bootloader eq 'grub2', "Migration from 15-SP7 to 16.2 on UEFI is grub2";

    set_var('UEFI', '1');
    set_var('VERSION', '16.2');
    set_var('VERSION_UPGRADE_FROM', undef);
    ok get_bootloader eq 'systemd-boot', "SLE/Leap 16.2 with VERSION_UPGRADE_FROM unset on UEFI is systemd-boot";

    set_var('UEFI', '0');
    ok get_default_bootloader eq 'grub2', "SLE 16.2/Leap non UEFI is grub2";

    set_var('IPXE_UEFI', '1');
    ok get_default_bootloader eq 'systemd-boot', "SLE 16.2 UEFI via IPXE_UEFI is systemd-boot";
    set_var('IPXE_UEFI', '0');

    set_var('UEFI', '1');
    set_var('DISTRI', 'sle-micro');
    set_var('VERSION', '5.5');
    set_var('FLAVOR', 'Default-Updates');
    ok get_default_bootloader eq 'grub2', "SLE Micro 5.5 is grub2";

    set_var('DISTRI', 'microos');
    set_var('VERSION', 'Tumbleweed');
    set_var('FLAVOR', 'MicroOS-Image-ContainerHost');
    ok get_default_bootloader eq 'grub2', "Container host image is grub2";

    set_var('FLAVOR', 'MicroOS-Image');
    ok get_default_bootloader eq 'grub2', "MicroOS-Image image is grub2";

    set_var('FLAVOR', 'JeOS-for-RISCV');
    ok get_default_bootloader eq 'grub2', "JeOS-for-RISCV image is grub2";

    set_var('DISTRI', 'opensuse');
    set_var('FLAVOR', 'Server-DVD');
    set_var('UPGRADE', 1);
    ok get_default_bootloader eq 'systemd-boot', "Upgrading Tumbleweed on UEFI is systemd-boot";
    set_var('UPGRADE', undef);

    set_var('UEFI', '0');
    ok get_default_bootloader eq 'grub2', "Tumbleweed non UEFI is grub2";

    set_var('DISTRI', 'microos');
    ok get_default_bootloader eq 'grub2', "Microos non UEFI is grub2";

    set_var('UEFI', '1');
    ok get_default_bootloader eq 'systemd-boot', "Microos on UEFI is systemd-boot";

    set_var('UPGRADE', 1);
    ok get_default_bootloader eq 'systemd-boot', "Microos upgrades on UEFI is systemd-boot";
    set_var('UPGRADE', 0);

    set_var('FLAVOR', 'WSL');
    ok get_bootloader eq 'wsl', "WSL uses a custom bootloader";
    set_var('FLAVOR', 'Server-DVD');

    set_var('BOOTLOADER', 'does-not-exist');
    dies_ok { get_default_bootloader } "Bootloader variable set, non existant bootloader, causes failure";

    set_var('BOOTLOADER', 'grub2');
    ok get_default_bootloader eq 'grub2', "Forcing bootloader works";
};

subtest 'is_staging tests' => sub {
    use version_utils qw(is_staging);
    is is_staging, undef, "No staging variable means it isn't staging";

    set_var('STAGING', 'foo');
    ok is_staging, "foo is a staging project";
    isnt is_staging('bar'), 0, "bar is not this staging";
    is is_staging('foo'), 1, "foo is the current staging";
};

subtest 'is_ltss' => sub {
    use version_utils 'is_ltss';
    my $my_ver = Test::MockModule->new('version_utils', no_auto => 1);
    my $my_fake_today;

    $my_ver->redefine(strftime => sub { return $my_fake_today });

    # Test 1: SLE 15-SP6 and older are always LTSS (regardless of date)
    set_var('DISTRI', 'sle');
    set_var('VERSION', '15-SP6');
    $my_fake_today = '20260702';    # Today - way before LTSS
    ok is_ltss(), "SLE 15-SP6 is LTSS even before lifecycle date";

    set_var('VERSION', '15-SP5');
    $my_fake_today = '20260702';
    ok is_ltss(), "SLE 15-SP5 is LTSS";

    set_var('VERSION', '12-SP5');
    $my_fake_today = '20260702';
    ok is_ltss(), "SLE 12-SP5 is LTSS";

    # Test 2: Future versions before their lifecycle date
    set_var('VERSION', '15-SP7');
    $my_fake_today = '20310730';    # One day before 20310731
    ok !is_ltss(), "SLE 15-SP7 is not yet LTSS (one day before)";

    set_var('VERSION', '16.0');
    $my_fake_today = '20271129';    # One day before 20271130
    ok !is_ltss(), "SLE 16.0 is not yet LTSS (one day before)";

    # Test 3: Future versions on their lifecycle date
    set_var('VERSION', '15-SP7');
    $my_fake_today = '20310731';    # Exactly on lifecycle date
    ok is_ltss(), "SLE 15-SP7 is LTSS on lifecycle date";

    set_var('VERSION', '16.0');
    $my_fake_today = '20271130';    # Exactly on lifecycle date
    ok is_ltss(), "SLE 16.0 is LTSS on lifecycle date";

    # Test 4: Future versions after their lifecycle date
    set_var('VERSION', '15-SP7');
    $my_fake_today = '20310801';    # One day after 20310731
    ok is_ltss(), "SLE 15-SP7 is LTSS (one day after)";

    set_var('VERSION', '16.1');
    $my_fake_today = '20321201';    # After 20281130
    ok is_ltss(), "SLE 16.1 is LTSS (years after)";

    # Test 5: Undefined SLE version should die
    set_var('VERSION', '42.0');
    dies_ok { is_ltss() } "SLE 42.0 (undefined version) should die";

    # Test 6: openSUSE products return false (not LTSS)
    set_var('DISTRI', 'opensuse');
    set_var('VERSION', 'Tumbleweed');
    ok !is_ltss(), "Tumbleweed is not LTSS";

    set_var('DISTRI', 'microos');
    set_var('VERSION', '6.0');
    ok !is_ltss(), "MicroOS is not LTSS";

    # Cleanup
    set_var('DISTRI', undef);
    set_var('VERSION', undef);
};

done_testing;
