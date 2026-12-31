use strict;
use warnings;
use Test::More;
use Test::Warnings;
use Test::MockModule;
use Test::Exception;
use virt_autotest::kernel;

my $header = <<'END';
S  | Name           | Type    | Version                 | Arch   | Repository
---+----------------+---------+-------------------------+--------+----------------
END

my $build = 'kernel-default-5.14.21-150400.24.255.1.x86_64';
my $last = "$build                    Tue 29 Dec 2026 08:00:00 PM EET\n";

subtest '[newest_installed_build]' => sub {
    is newest_installed_build($last), $build, 'single build';
    my $both = $last . "kernel-default-5.14.21-150400.24.252.1.x86_64   Mon 14 Dec 2026 10:00:00 AM EET\n";
    is newest_installed_build($both), $build, 'first line is the newest build';
    is newest_installed_build("package kernel-default is not installed\n"), undef, 'not installed';
    is newest_installed_build(''), undef, 'empty output';
    is newest_installed_build(undef), undef, 'undefined output';
};

subtest '[is_pkg_from_test_repo] released repository listed first' => sub {
    my $search = $header . <<'END';
i+ | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | 15-SP4-TERADATA
   | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_1
END
    ok is_pkg_from_test_repo($build, $search), 'same build in released and TEST repository';
};

subtest '[is_pkg_from_test_repo] build only in a released repository' => sub {
    my $search = $header . <<'END';
i+ | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | 15-SP4-TERADATA
END
    ok !is_pkg_from_test_repo($build, $search), 'no TEST repository offers the package';
};

subtest '[is_pkg_from_test_repo] older build installed' => sub {
    my $search = $header . <<'END';
v  | kernel-default | package | 5.14.21-150400.24.252.1 | x86_64 | 15-SP4-TERADATA
   | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_1
END
    ok !is_pkg_from_test_repo('kernel-default-5.14.21-150400.24.252.1.x86_64', $search), 'older build installed, TEST repository offers a newer one';
    ok !is_pkg_from_test_repo('kernel-default-5.14.21-150400.24.250.1.x86_64', $search), 'installed build differs from the TEST build';
};

subtest '[is_pkg_from_test_repo] several kernels offered' => sub {
    my $search = $header . <<'END';
i  | kernel-default | package | 5.14.21-150400.24.252.1 | x86_64 | TEST_1
i+ | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_2
END
    ok is_pkg_from_test_repo($build, $search), 'newest build is offered by TEST_2';
};

subtest '[is_pkg_from_test_repo] package not installed or not found' => sub {
    my $search = $header . "   | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_1\n";
    ok !is_pkg_from_test_repo(undef, $search), 'not installed';
    ok !is_pkg_from_test_repo($build, ''), 'empty search output';
};

subtest '[validate_mu_package]' => sub {
    my @cmds;
    my $search = $header . "   | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_1\n";
    my $mock = Test::MockModule->new('virt_autotest::kernel', no_auto => 1);
    $mock->redefine(validate_script_output => sub { push @cmds, $_[0] });
    $mock->redefine(script_output => sub {
            push @cmds, $_[0];
            return $_[0] =~ /rpm -q/ ? $last : $search;
    });
    validate_mu_package('kernel-default', target => 'guest1');
    like $cmds[0], qr/^ssh root\@guest1 zypper if kernel-default$/, 'up-to-date check runs on the guest';
    like $cmds[1], qr/^ssh root\@guest1 rpm -q --last kernel-default$/, 'installed builds are read on the guest';
    like $cmds[2], qr/^ssh root\@guest1 zypper search --match-exact --details kernel-default$/, 'offered builds are read on the guest';

    $mock->redefine(script_output => sub { return $_[0] =~ /rpm -q/ ? "kernel-default-5.14.21-150400.24.1.1.x86_64   Mon 01 Dec 2026 10:00:00 AM EET\n" : $search });
    throws_ok { validate_mu_package('kernel-default') } qr/Newest installed build kernel-default-5\.14\.21-150400\.24\.1\.1\.x86_64 on localhost is not offered by any TEST repository:\n.*TEST_1/s, 'dies when the build differs and names it';
};

subtest '[validate_mu_package] older build in TEST repository only' => sub {
    my $search = $header . <<'END';
i+ | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | 15-SP4-TERADATA
i  | kernel-default | package | 5.14.21-150400.24.252.1 | x86_64 | TEST_1
END
    my $both = $last . "kernel-default-5.14.21-150400.24.252.1.x86_64   Mon 14 Dec 2026 10:00:00 AM EET\n";
    my $mock = Test::MockModule->new('virt_autotest::kernel', no_auto => 1);
    $mock->redefine(validate_script_output => sub { });
    $mock->redefine(script_output => sub { return $_[0] =~ /rpm -q/ ? $both : $search });
    throws_ok { validate_mu_package('kernel-default') } qr/Newest installed build \Q$build\E on localhost/, 'old retained kernel in a TEST repository does not pass';

    my $search_ok = $header . <<'END';
i+ | kernel-default | package | 5.14.21-150400.24.255.1 | x86_64 | TEST_2
i  | kernel-default | package | 5.14.21-150400.24.252.1 | x86_64 | 15-SP4-TERADATA
END
    $mock->redefine(script_output => sub { return $_[0] =~ /rpm -q/ ? $both : $search_ok });
    lives_ok { validate_mu_package('kernel-default') } 'newest build in TEST repository passes, older one only released';
};

done_testing;
