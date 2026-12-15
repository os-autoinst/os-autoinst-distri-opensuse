use strict;
use warnings;
use Test::More;
use Test::MockModule;
use Test::Warnings;
use Test::Exception;
use Mojo::File qw(tempdir);
use Utils::Logging;

my $tmp = tempdir;
my $orig = Mojo::File->new('.')->to_abs;
chdir $tmp;
$tmp->child('ulogs')->make_path;
my (@cmds, @uploads, @i);
{
    package FakeInst;
    sub ssh_script_run { push @i, $_[1]; 0 }
    sub upload_log { my %a = @_[2 .. $#_]; push @i, "$_[1]|$a{log_name}"; $tmp->child('ulogs', $a{log_name})->spew('x') }
}
my $log = Test::MockModule->new('Utils::Logging');
$log->redefine(script_run => sub { push @cmds, shift; 0 });
$log->redefine(upload_logs => sub { my ($f, %a) = @_; push @uploads, $a{log_name}; $tmp->child('ulogs', $a{log_name})->spew('x'); });

subtest 'local' => sub {
    Utils::Logging::upload_sut_packages();
    like $cmds[0], qr/rpm -qa \| LC_ALL=C sort > \/tmp\/sut_packages\.txt/, 'command';
    is_deeply \@uploads, ['sut_packages.txt'], 'uploaded';
    ok -e 'sut_packages.txt', 'moved to result dir';
    ok !-e 'ulogs/sut_packages.txt', 'removed from ulogs';
};

subtest 'instance' => sub {
    unlink 'sut_packages.txt';
    Utils::Logging::upload_sut_packages(instance => bless {}, 'FakeInst');
    like $i[0], qr/LC_ALL=C sort/, 'ssh command';
    is $i[1], '/tmp/sut_packages.txt|sut_packages.txt', 'upload_log';
    ok -e 'sut_packages.txt', 'moved';
};

subtest 'submissions' => sub {
    unlink 'tested_submissions.txt';
    @uploads = ();
    Utils::Logging::upload_submissions('S:M:1:2  pkg-a', 'S:M:3:?  (packages unknown)  EMBARGOED');
    is_deeply \@uploads, ['tested_submissions.txt'], 'uploaded as a result file';
    is(Mojo::File->new('/tmp/tested_submissions.txt')->slurp, "S:M:1:2  pkg-a\nS:M:3:?  (packages unknown)  EMBARGOED\n", 'lines written verbatim');
    ok !-e 'ulogs/tested_submissions.txt', 'removed from ulogs';

    @uploads = ();
    Utils::Logging::upload_submissions();
    is_deeply \@uploads, [], 'nothing uploaded without lines';
};

subtest 'save and read ulog' => sub {
    throws_ok { save_ulog('only contents') } qr/filename must be specified/, "save_ulog throws when no filename is defined";
    throws_ok { read_ulog('does_not_exist') } qr/No such file or directory/, 'dies when the file does not appear in time';

    my $saved_file = save_ulog("bar", "foo");
    my $saved_file_size = $saved_file->stat->size;
    my $saved_file_contents = $saved_file->slurp;
    is $tmp->child('ulogs/foo')->stat->size, $saved_file_size, "File has correct size";

    ok my $read_file = read_ulog('foo'), "Existing file can be read";
    is $read_file->slurp, $saved_file_contents, 'File has the right contents';
    is $read_file->stat->size, $saved_file_size, "Read file has the correct size";

};

subtest 'permissive AVCs are ignored' => sub {
    my (@avc_lines, @avc_info);
    $log->redefine(current_console => sub { 'root' });
    $log->redefine(script_output => sub { join "\n", @avc_lines });
    $log->redefine(_load_avc_whitelist => sub { [] });
    $log->redefine(record_info => sub { push @avc_info, [@_] });
    $log->redefine(get_var => sub { 0 });

    my @cases = (
        {
            permissive => 0,
            line => 'type=AVC msg=audit(1794816604.007:19): avc: denied { read } tclass=file permissive=0',
            reported => 1,
        },
        {
            permissive => 1,
            line => 'type=AVC msg=audit(1794816604.007:19): avc: denied { read } tclass=file permissive=1',
            reported => 0,
        },
    );

    for my $case (@cases) {
        push @avc_lines, $case->{line};
        my $before = @avc_info;
        Utils::Logging::record_avc_selinux_alerts({post_fail_hook_running => 0});
        is @avc_info - $before, $case->{reported}, "permissive=$case->{permissive}";
        is $avc_info[-1][1], $case->{line}, 'reported AVC line' if $case->{reported};
    }
};

chdir $orig;
done_testing;
