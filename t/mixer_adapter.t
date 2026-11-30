use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use DBI;
use JSON::PP ();
use Time::HiRes ();
use POSIX ();
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::BuildLock;
use Plugins::BlissLibrary::SourceIdentity;
use Plugins::BlissLibrary::MixerAdapter;

my $dir = tempdir(CLEANUP => 1);
my $path = File::Spec->catfile($dir, 'bliss.db');
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', {RaiseError => 1});
$db->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER)');
$db->do(q{INSERT INTO TracksV2(rowid,File,Ignore) VALUES (1,'inside.flac',0), (2,'inside.flac',0), (3,'outside.flac',0), (4,'ignored.flac',1), (5,'album.cue.CUE_TRACK.3',0)});
$db->disconnect;
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($path, 'bliss'), scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
sub inventory { return Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => $_[0]) }
my $value = inventory([1, 2, 5]);
my %args = (inventory => $value, scope => $scope, source => $source, bliss_path => $path);
my $files = eval { Plugins::BlissLibrary::MixerAdapter::files(%args) };
is_deeply($files, ['album.cue.CUE_TRACK.3', 'inside.flac'], 'mixer receives exact usable file paths, including CUE identities');
my $cached = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir) };
is($cached && $cached->{state}, 'built', 'mixer file conversion is published once');
my $reused = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir) };
is($reused && $reused->{state}, 'cached', 'subsequent mixer request reuses the file conversion');
is_deeply($reused && $reused->{files}, ['album.cue.CUE_TRACK.3', 'inside.flac'], 'reused mixer file conversion preserves exact identities');
my $held = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source);
my $busy = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir) };
is($busy && $busy->{state}, 'busy', 'mixer conversion does not block on a held generation lock');
$held->release;
my $wrong_cached_scope = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir, scope => {kind => 'all'}); 1 };
ok(!$wrong_cached_scope, 'cached mixer paths cannot be used for another scope');
if ($reused && $reused->{path}) {
    open my $f, '>:raw', $reused->{path} or die $!;
    print {$f} '{"files":["outside.flac"]}';
    close $f;
    my $repaired = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir) };
    ok($repaired && $repaired->{state} eq 'built'
        && join('|', @{$repaired->{files}}) eq 'album.cue.CUE_TRACK.3|inside.flac',
        'corrupt cached mixer paths are quarantined and rebuilt without admitting outside files');
} else {
    fail('corrupt cached mixer paths fail closed');
}
my $native = eval { Plugins::BlissLibrary::MixerAdapter::native_artifact(%args, dir => $dir) };
ok($native && $native->{path} && -r $native->{path}, 'mixer receives a readable native-format artifact');
my $native_paths;
if ($native && $native->{path} && open(my $native_fh, '<:raw', $native->{path})) {
    $native_paths = eval { JSON::PP->new->utf8->decode(do { local $/; <$native_fh> }) };
    close $native_fh;
}
is_deeply($native_paths, ['album.cue.CUE_TRACK.3', 'inside.flac'], 'native mixer artifact is a plain array of permitted paths');
if ($native && $native->{path}) {
    open my $f, '>:raw', $native->{path} or die $!;
    print {$f} '["outside.flac"]';
    close $f;
    my $repaired = eval { Plugins::BlissLibrary::MixerAdapter::native_artifact(%args, dir => $dir) };
    ok($repaired && $repaired->{path} && -r $repaired->{path}, 'damaged native mixer artifact is rebuilt');
    if ($repaired && $repaired->{path}) {
        open my $f2, '<:raw', $repaired->{path} or die $!;
        my $restored = JSON::PP->new->utf8->decode(do { local $/; <$f2> });
        close $f2;
        is_deeply($restored, ['album.cue.CUE_TRACK.3', 'inside.flac'], 'rebuilt native artifact excludes outside files');
    } else { fail('rebuilt native artifact excludes outside files') }
} else {
    fail('damaged native mixer artifact is rebuilt');
    fail('rebuilt native artifact excludes outside files');
}
SKIP: {
    skip 'concurrent publication requires fork', 2 if $^O eq 'MSWin32';
    my $race_dir = tempdir(CLEANUP => 1);
    my $other_scope = {kind => 'library', id => 'rock'};
    my $other_inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(
        scope => $other_scope, source => $source, row_ids => [1, 2, 5]);
    my @requests = (\%args, {inventory => $other_inventory, scope => $other_scope, source => $source, bliss_path => $path});
    Plugins::BlissLibrary::MixerAdapter::cached_files(%$_, dir => $race_dir) for @requests;
    my @pids;
    for my $index (0..1) {
        my $pid = fork();
        die 'fork failed' unless defined $pid;
        if (!$pid) {
            my $original = \&Plugins::BlissLibrary::MixerAdapter::tempfile;
            no warnings 'redefine';
            local *Plugins::BlissLibrary::MixerAdapter::tempfile = sub {
                my @out = $original->(@_);
                if ($_[0] =~ /^mixer-native-/) {
                    my $marker = File::Spec->catfile($race_dir, "ready-$index");
                    open my $fh, '>', $marker or die $!; close $fh;
                    my $until = Time::HiRes::time() + 10;
                    while (Time::HiRes::time() < $until && !-f File::Spec->catfile($race_dir, 'ready-' . (1 - $index))) {
                        Time::HiRes::sleep(0.01);
                    }
                    die 'publication barrier timed out' unless -f File::Spec->catfile($race_dir, 'ready-' . (1 - $index));
                }
                return @out;
            };
            my $ok = eval { Plugins::BlissLibrary::MixerAdapter::native_artifact(%{$requests[$index]}, dir => $race_dir); 1 };
            POSIX::_exit($ok ? 0 : 1);
        }
        push @pids, $pid;
    }
    my @exit = map { waitpid($_, 0); $? >> 8 } @pids;
    is_deeply(\@exit, [0, 0], 'different scopes can concurrently publish an identical native artifact');
    my @native = glob File::Spec->catfile($race_dir, 'mixer-files-*.json');
    is(scalar @native, 1, 'identical native paths share one content-addressed artifact');
}
for my $bad ([1, 5], [1, 2, 4], [1, 2, 999]) {
    my $ok = eval { Plugins::BlissLibrary::MixerAdapter::files(%args, inventory => inventory($bad)); 1 };
    ok(!$ok, 'partial duplicate, ignored, or absent row fails closed');
}
my $wrong_scope = eval { Plugins::BlissLibrary::MixerAdapter::files(%args, scope => {kind => 'all'}); 1 };
ok(!$wrong_scope, 'different library cannot use the snapshot');
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', {RaiseError => 1});
$db->do(q{UPDATE TracksV2 SET File='changed.flac' WHERE rowid=3});
$db->disconnect;
my $stale = eval { Plugins::BlissLibrary::MixerAdapter::files(%args); 1 };
ok(!$stale, 'changed Bliss database cannot use the old row IDs');
my $stale_cached = eval { Plugins::BlissLibrary::MixerAdapter::cached_files(%args, dir => $dir); 1 };
ok(!$stale_cached && $@ =~ /database changed/i, 'cached mixer paths reject a changed Bliss database');
done_testing();
