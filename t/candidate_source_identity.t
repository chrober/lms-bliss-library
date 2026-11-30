use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use DBI;
use lib 'lib';
use Plugins::BlissLibrary::SourceIdentity;

my $dir = tempdir(CLEANUP => 1);
my $lms = File::Spec->catfile($dir, 'library.db');
my $db = DBI->connect("dbi:SQLite:dbname=$lms", '', '', {RaiseError => 1});
$db->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, tracknum INTEGER, remote INTEGER, audio INTEGER)');
$db->do(q{INSERT INTO tracks VALUES (1, 'file:///music/a.flac', 0, 0, 1)});
$db->do('CREATE TABLE listening_history (playcount INTEGER)');
my $baseline = eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion') };
ok(defined $baseline, 'Lyrion candidate input receives an identity');
$db->do('INSERT INTO listening_history VALUES (1)');
my $unrelated = eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion') };
is($unrelated, $baseline, 'unrelated listening history does not alter candidate identity');
$db->do(q{UPDATE tracks SET url='file:///music/b.flac' WHERE id=1});
my $changed = eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion') };
isnt($changed, $baseline, 'a changed track URL changes candidate identity');
for my $change (
    ['tracknum', 2], ['remote', 1], ['audio', 0],
) {
    my ($column, $value) = @$change;
    $db->do("UPDATE tracks SET $column=? WHERE id=1", undef, $value);
    isnt(Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion'), $changed,
        "$column changes the candidate identity");
    $db->do("UPDATE tracks SET $column=? WHERE id=1", undef, $column eq 'audio' ? 1 : 0);
}
{
    my $watch = Plugins::BlissLibrary::SourceIdentity::begin_session([$lms]);
    local $Plugins::BlissLibrary::SourceIdentity::session = $watch;
    Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion');
    $db->do(q{UPDATE tracks SET url='file:///music/c.flac' WHERE id=1});
    my $accepted = eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lms, 'lyrion'); 1 };
    ok(!$accepted, 'a committed change invalidates a watched candidate identity');
}
$db->disconnect;

my $bliss = File::Spec->catfile($dir, 'bliss.db');
my $bd = DBI->connect("dbi:SQLite:dbname=$bliss", '', '', {RaiseError => 1});
$bd->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER, Features TEXT)');
$bd->do(q{INSERT INTO TracksV2 VALUES ('a.flac', 0, 'old')});
my $base_bliss = eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss') };
ok(defined $base_bliss, 'Bliss candidate input receives an identity');
$bd->do(q{UPDATE TracksV2 SET Features='new'});
is(eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss') }, $base_bliss,
    'acoustic feature changes do not change eligible file identity');
$bd->do('UPDATE TracksV2 SET Ignore=1');
isnt(eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss') }, $base_bliss,
    'ignoring a track changes candidate identity');
$bd->do('UPDATE TracksV2 SET Ignore=0');
$bd->do(q{UPDATE TracksV2 SET File='b.flac'});
isnt(Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss'), $base_bliss,
    'changing a Bliss file changes candidate identity');
$bd->do(q{UPDATE TracksV2 SET File='a.flac'});
$bd->do('UPDATE TracksV2 SET rowid=2');
isnt(Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss'), $base_bliss,
    'changing a Bliss row ID changes candidate identity');
$bd->disconnect;
ok(!eval { Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'unknown'); 1 },
    'unknown candidate source kinds fail closed');
done_testing();
