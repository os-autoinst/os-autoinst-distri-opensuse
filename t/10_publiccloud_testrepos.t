use strict;
use warnings;
use Test::More;
use Test::Exception;
use Test::Warnings;

use publiccloud::testrepos;

subtest '[repo_path]' => sub {
    is repo_path('http://dist.suse.de/ibs/SUSE:/SLFO:/Products:/SLES:/16.0:/TEST/product/repo/SLES-16.0-x86_64'),
      'SUSE:/SLFO:/Products:/SLES:/16.0:/TEST/product/repo/SLES-16.0-x86_64', 'increment repository path';
    is repo_path('https://download.suse.de/ibs/SUSE:/ALP:/Products:/Marble:/6.0:/ToTest/product/repo/SL-Micro-6.0-x86_64/'),
      'SUSE:/ALP:/Products:/Marble:/6.0:/ToTest/product/repo/SL-Micro-6.0-x86_64', 'trailing slash stripped';
    is repo_path('https://download.suse.de/ibs/QA:/Head/SLES-16.0/'), 'QA:/Head/SLES-16.0', 'QA:/Head repository';
    is repo_path('http://dist.suse.de:8080/ibs/SUSE:/foo/'), 'SUSE:/foo', 'URL with port';
    is repo_path('https://example.com/some/path/'), 'some/path', 'URL without /ibs/';
};

subtest '[metadata_prepared]' => sub {
    is metadata_prepared(), 0, 'no metadata prepared at the start of the job';
};

subtest '[parse_transaction]' => sub {
    my $xml = <<'EOF';
<?xml version="1.0"?>
<stream>
  <install-summary download-size="1024">
    <to-upgrade>
      <solvable type="package" name="kernel-default" edition="6.12.0-160000.42.1" arch="x86_64" repository="ToTest_0" />
    </to-upgrade>
    <to-install>
      <solvable type="package" name="bubblewrap" edition="0.11.0-160000.3.1" arch="x86_64" repository="ToTest_0" />
      <solvable type="package" name="appstream-glib" edition="0.8.3-160000.2.2" arch="noarch" />
      <solvable type="patch" name="SUSE-SLES-16.0-2435" edition="1" arch="noarch" />
    </to-install>
    <to-remove>
      <solvable type="package" name="cron" edition="4.2-160000.2.2" arch="x86_64" />
    </to-remove>
  </install-summary>
</stream>
EOF
    my $packages = publiccloud::testrepos::_parse_transaction($xml);
    is scalar @$packages, 3, 'packages are returned, patches and removals are ignored';
    is join(',', sort map { "$_->{name}-$_->{arch}" } @$packages),
      'appstream-glib-noarch,bubblewrap-x86_64,kernel-default-x86_64', 'package names and architectures';
    is join(',', sort map { $_->{edition} } @$packages),
      '0.11.0-160000.3.1,0.8.3-160000.2.2,6.12.0-160000.42.1', 'editions are kept';
    my ($bubblewrap) = grep { $_->{name} eq 'bubblewrap' } @$packages;
    is $bubblewrap->{repository}, 'ToTest_0', 'repository alias is kept';
};

subtest '[parse_transaction] legacy package elements' => sub {
    my $xml = '<stream><to-install><package name="a" version="1" release="2.1" arch="x86_64"/></to-install></stream>';
    my $packages = publiccloud::testrepos::_parse_transaction($xml);
    is scalar @$packages, 1, 'legacy package element is parsed';
    is $packages->[0]{edition}, '1-2.1', 'version and release are combined';
};

subtest '[parse_transaction] dedupe' => sub {
    my $xml = '<stream><to-upgrade><solvable type="package" name="a" edition="1-1" arch="x86_64"/></to-upgrade>'
      . '<to-install><solvable type="package" name="a" edition="1-1" arch="x86_64"/></to-install></stream>';
    is scalar @{publiccloud::testrepos::_parse_transaction($xml)}, 1, 'duplicate package entries collapsed';
};

subtest '[parse_transaction] invalid output' => sub {
    dies_ok { publiccloud::testrepos::_parse_transaction('') } 'empty output dies';
};

done_testing;
