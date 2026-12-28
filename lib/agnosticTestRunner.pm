#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
# Summary: Generic helper for openQA-agnostic tests
#
# Runs standalone test artifacts (Go/Python/Java/shell) both inside openQA
# and on a bare SUT. The 'domain' constructor arg controls which data/
# subtree test files are fetched from (e.g. 'security', 'console').
# The 'shell' language expects a self-contained runtest emitting TAP and
# installs no test framework, so it also works on minimal images.
#
# Maintainer: QE Core <qe-core@suse.de>

package agnosticTestRunner;

use strict;
use warnings;
use testapi qw(assert_script_run script_run data_url parse_extra_log script_output upload_logs record_info record_soft_failure);
use Mojo::DOM;
use registration 'add_suseconnect_product', 'get_addon_fullname';
use package_utils 'install_package';
use utils 'zypper_call';
use version_utils qw(is_sle is_transactional);

sub new {
    my ($class, $args) = @_;

    die "Constructor requires a hashref" unless ref($args) eq 'HASH';
    die "Attribute 'name' is mandatory" unless defined $args->{name};
    die "Attribute 'language' is mandatory" unless defined $args->{language};
    die "Unsupported language '$args->{language}'. Supported: go, python, java, shell"
      unless $args->{language} =~ /^(go|python|java|shell)$/;

    $args->{domain} //= 'security';
    $args->{test_dir} //= '~/' . $args->{name};
    my $is_tap = $args->{language} =~ /^(java|shell)$/;
    $args->{result_format} //= $is_tap ? 'TAP' : 'XUnit';
    $args->{result_file} //= '/tmp/' . lc($args->{name}) . ($is_tap ? '_results.tap' : '_results.xml');
    $args->{data_url_path} //= $args->{domain} . '/openqa_agnostic/' . $args->{language} . '/' . $args->{name};
    $args->{helper_path} //= 'openqa_agnostic/lib/helper.sh';
    $args->{run_command} //= 'runtest';
    $args->{run_timeout} //= 90;
    $args->{skip_phub} //= 0;
    return bless $args, $class;
}

sub latest_java_devel {
    my $out = script_output(
        q{zypper --terse -n se  'java-*-openjdk-devel'},
        proceed_on_failure => 1);
    my @majors = sort { $a <=> $b } ($out =~ /\bjava-(\d+)-openjdk-devel\b/g);
    die 'No java-*-openjdk-devel package available in configured repos' unless @majors;
    return "java-$majors[-1]-openjdk-devel";
}

sub _python_version {
    my $out = script_output('python3 -c "import sys; print(sys.version_info[1])"',
        proceed_on_failure => 1, quiet => 1, timeout => 10);
    return ($out =~ /^(\d+)/) ? $1 + 0 : 0;
}

sub _install_python_deps {
    my ($self) = @_;
    return if script_run('python3 -m pytest --version', timeout => 10, quiet => 1) == 0;

    # python3-pytest from PackageHub requires python3-wcwidth, which on SLE 15
    # is shipped only in the Public Cloud Module. Activate it before installing;
    # on products without that module the dependency is in the regular
    # repositories, so a failure to activate it must not be fatal.
    if (is_sle('<16.0')) {
        eval { add_suseconnect_product(get_addon_fullname('pcm')) };
        record_info('pcm', "Could not activate the Public Cloud Module: $@") if $@;
        zypper_call('--gpg-auto-import-keys ref', retry_on_timeout => 1) unless $@;
    }

    eval { install_package('python3-pytest', trup_reboot => 1) };
    if ($@) {
        record_info('pkg fallback', "zypper cannot install python3-pytest, using pip3");
        my $pip_cmd = 'python3 -m pip install pytest';
        $pip_cmd .= ' --break-system-packages' if _python_version() >= 12;
        if (is_transactional) {
            # SL Micro has no python3-pip package, but python3-base ships ensurepip.
            # /usr is read-only and /usr/local is a separate subvolume that a snapshot
            # does not see, so install for root into ~/.local, which persists
            assert_script_run('python3 -m ensurepip --user');
            assert_script_run("$pip_cmd --user", timeout => 120);
        } else {
            install_package('python3-pip');
            assert_script_run($pip_cmd, timeout => 120);
        }
    }
}

sub setup {
    my ($self) = @_;
    my $url = data_url($self->{data_url_path});

    # The shell language brings its own tooling, so nothing is installed.
    if ($self->{language} ne 'shell') {
        if ($self->{language} eq 'python') {
            # Version check before PackageHub to avoid wasting 30-60s
            my $minor = _python_version();
            if ($minor < 6) {
                record_info('skip', "Python 3.$minor < 3.6, skipping agnostic test");
                $self->{skipped} = 1;
                return $self;
            }
        }

        if (!$self->{skip_phub} && is_sle('<16.0')) {
            add_suseconnect_product(get_addon_fullname('phub'));
            zypper_call('--gpg-auto-import-keys ref', retry_on_timeout => 1);
        }

        if ($self->{language} eq 'python') {
            $self->_install_python_deps();
        } elsif ($self->{language} eq 'go') {
            install_package('go gotestsum', trup_reboot => 1);
        } elsif ($self->{language} eq 'java') {
            install_package(latest_java_devel(), trup_reboot => 1);
        }
    }

    # Create test_dir and sibling lib/ for shared helpers in one shot
    my $test_dir = $self->{test_dir};
    assert_script_run("mkdir -p $test_dir/../lib", quiet => 1);
    my $helper_url = data_url($self->{helper_path});
    assert_script_run("curl -s -o $test_dir/../lib/helper.sh $helper_url", quiet => 1);

    # Download and discover test files via runtest -f
    my $run_script = $self->{run_command};
    assert_script_run("curl -s -o $test_dir/$run_script $url/$run_script", quiet => 1);
    assert_script_run("chmod +x $test_dir/$run_script", quiet => 1);

    my $file_list_output = script_output("cd $test_dir && ./$run_script -f", quiet => 1);
    $file_list_output =~ s/^\s+|\s+$//g;
    if ($file_list_output) {
        my @files = split(/\s+/, $file_list_output);
        assert_script_run("cd $test_dir && curl -s " . join(' ', map { "-O $url/$_" } @files), quiet => 1) if @files;
    }

    return $self;
}

sub run_test {
    my ($self) = @_;
    return $self if $self->{skipped};
    my $run_script = $self->{run_command};
    $run_script = "./$run_script" unless $run_script =~ m{^/|^\./};
    my $result_src = $self->{result_format} eq 'TAP' ? 'results.tap' : 'results.xml';
    my $name = $self->{name};
    my $output_log = "/tmp/${name}_output.log";
    # openQA identifies XUnit results by the testsuite name. The default
    # pytest name is 'pytest', thus two agnostic tests in one job collide and
    # one of them can stay without a result. Set a unique name for each test.
    my $env = $self->{language} eq 'python' ? "PYTEST_ADDOPTS='-o junit_suite_name=${name}_pytest' " : '';
    # pytest is installed into ~/.local on transactional systems
    $env .= 'PATH=$HOME/.local/bin:$PATH ' if $self->{language} eq 'python' && is_transactional;
    my $command = 'cd ' . $self->{test_dir} . ' && chmod +x ' . $run_script
      . ' && ( set -o pipefail; ' . $env . $run_script . " 2>&1 | tee $output_log )"
      . ' && mv ' . $result_src . ' ' . $self->{result_file};
    assert_script_run($command, timeout => $self->{run_timeout}, quiet => 1);
    upload_logs($output_log, failok => 1);
    script_run('reset');
    return $self;
}

sub parse_results {
    my ($self) = @_;
    return $self if $self->{skipped};
    parse_extra_log($self->{result_format}, $self->{result_file});

    my $content = script_output('cat ' . $self->{result_file}, quiet => 1);
    my $has_failures = 0;

    if ($self->{result_format} eq 'TAP') {
        for my $line (split /\n/, $content) {
            if ($line =~ /^ok\s+\d+\s*-?\s*(.*)/) {
                record_info("PASSED: $1", '', result => 'ok');
            } elsif ($line =~ /^not ok\s+\d+\s*-?\s*(.*)/) {
                $has_failures = 1;
                record_info("FAILED: $1", $line, result => 'fail');
            }
        }
    } else {
        my $dom = Mojo::DOM->new->xml(1)->parse($content);
        for my $tc ($dom->find('testcase')->each) {
            my $name = $tc->{name};
            my $failure = $tc->at('failure');
            my $error = $tc->at('error');
            my $skipped = $tc->at('skipped');
            if ($failure || $error) {
                $has_failures = 1;
                my $node = $failure || $error;
                my $msg = $node->{message} || $node->text || '';
                record_info("FAILED: $name", $msg, result => 'fail');
            } elsif ($skipped) {
                my $msg = $skipped->{message} || '';
                record_info("SKIPPED: $name", $msg, result => 'ok');
            } else {
                record_info("PASSED: $name", '', result => 'ok');
            }
        }
    }

    if ($has_failures) {
        $autotest::current_test->{result} = 'fail';
    }
    return $self;
}

# pytest records an expected failure (xfail) as a skipped testcase in JUnit,
# and parse_results() shows that skip as a pass, so the job would stay green.
# Report every xfail as a soft failure instead, using the ticket reference from
# its reason. A plain skip is a real skip and is left alone.
sub record_expected_failures {
    my ($self) = @_;
    return $self if $self->{skipped} || $self->{result_format} ne 'XUnit';
    my $dom = Mojo::DOM->new->xml(1)->parse(script_output('cat ' . $self->{result_file}, quiet => 1));
    for my $testcase ($dom->find('testcase')->each) {
        my $skipped = $testcase->at('skipped') or next;
        next unless ($skipped->{type} // '') eq 'pytest.xfail';
        my $reason = $skipped->{message} // '';
        record_soft_failure("$testcase->{name}: $reason");
    }
    return $self;
}

sub cleanup {
    my ($self) = @_;
    assert_script_run('cd ~ && rm -rf ' . $self->{test_dir}, quiet => 1) unless $self->{skipped};
    return $self;
}

1;
