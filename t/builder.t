use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use DBI;
use lib 'lib';
use Plugins::BlissLibrary::Builder;
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::SourceIdentity;

my $dir = tempdir(CLEANUP => 1);
my $lyrion = File::Spec->catfile($dir, 'library.db');
my $bliss = File::Spec->catfile($dir, 'bliss.db');
my $lms = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
$lms->do('PRAGMA journal_mode=WAL');
$lms->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, tracknum INTEGER, remote INTEGER, audio INTEGER)');
$lms->do('CREATE TABLE library_track (library TEXT, track INTEGER)');
$lms->do(q{INSERT INTO tracks VALUES (1,'file:///music/a.flac',0,0,1), (2,'file:///music/b.flac',0,0,1), (3,'http://stream',0,1,1), (4,'file:///music/album.cue#3',3,0,1), (5,'file:///music/a.flac',0,0,0)});
$lms->do(q{INSERT INTO library_track VALUES ('jazz',1), ('jazz',3), ('jazz',4), ('rock',2)});
$lms->disconnect;
my $db = DBI->connect("dbi:SQLite:dbname=$bliss", '', '', {RaiseError => 1});
$db->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER)');
$db->do(q{INSERT INTO TracksV2(rowid,File,Ignore) VALUES (11,'a.flac',0), (12,'b.flac',0), (13,'album.cue.CUE_TRACK.3',0), (14,'missing.flac',0), (15,'a.flac',1), (16,'A.flac',0)});
$db->disconnect;
my $source = { lyrion_database => 'lms-1', bliss_database => 'bliss-1', scan_generation => 'scan-1', media_roots => 'roots-1' };
my $mapper = sub {
    my ($url, $tracknum) = @_;
    return unless $url =~ m{^file:///music/([^#]+)};
    my $file = $1;
    return $file . ($url =~ /#/ && $tracknum ? '.CUE_TRACK.' . $tracknum : '');
};
my %args = (lyrion_path => $lyrion, bliss_path => $bliss, source => $source, file_for_track => $mapper);
my $scope = {kind => 'library', id => 'jazz'};
my $result = Plugins::BlissLibrary::Builder::build(%args, scope => $scope, library_exists => sub { $_[0] eq 'jazz' });
is_deeply($result->{row_ids}, [11, 13], 'named library intersects local audio and non-ignored exact Bliss identities, including CUE');
is($result->{source}->{membership}, Plugins::BlissLibrary::CandidateInventory::membership_digest($scope, [1, 3, 4]), 'membership identity includes all library members');
ok(Plugins::BlissLibrary::CandidateInventory::validate_inventory($result, scope => $scope, source => $result->{source}), 'built inventory validates against its captured source');
my $all = Plugins::BlissLibrary::Builder::build(%args, scope => {kind => 'all'});
is_deeply($all->{row_ids}, [11, 12, 13], 'unrestricted scope considers all local audio tracks');
my $verified = Plugins::BlissLibrary::Builder::build_verified(%args, scope => {kind => 'all'});
is($verified->{source}->{lyrion_database}, Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($lyrion, 'lyrion'), 'verified build binds actual Lyrion candidate identity, not caller placeholder');
is($verified->{source}->{bliss_database}, Plugins::BlissLibrary::SourceIdentity::candidate_fingerprint($bliss, 'bliss'), 'verified build binds actual Bliss candidate identity');
is_deeply($verified->{row_ids}, [11, 12, 13], 'verified build preserves the eligible set');
my $capture_named = eval { Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => $scope, library_exists => sub { $_[0] eq 'jazz' }) };
ok($capture_named, 'source can be captured without mapping Bliss candidates');
my @captured_members;
Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => $scope,
    library_exists => sub { 1 }, on_member => sub { push @captured_members, $_[0] });
is_deeply(\@captured_members, [1, 3, 4], 'source capture can stream ordered member IDs to a host without another query');
my $verified_named = Plugins::BlissLibrary::Builder::build_verified(%args, scope => $scope, library_exists => sub { $_[0] eq 'jazz' });
is_deeply($capture_named, $verified_named->{source}, 'captured named-library identity matches a verified build');
my $capture_all = eval { Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => {kind => 'all'}) };
is_deeply($capture_all, $verified->{source}, 'captured unrestricted identity matches a verified build');
{
    my $keeper = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
    $keeper->selectrow_array('SELECT COUNT(*) FROM tracks');
    my $before_unrelated = Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => $scope,
        library_exists => sub { 1 });
    my $writer = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
    $writer->do('CREATE TABLE listening_history (play_count INTEGER)');
    $writer->do('INSERT INTO listening_history VALUES (1)');
    $writer->disconnect;
    my $after = eval { Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => $scope,
        library_exists => sub { 1 }) };
    diag("capture after unrelated write: $@") unless $after;
    is_deeply($after, $before_unrelated, 'unrelated Lyrion writes do not invalidate the candidate identity');
    $keeper->disconnect;
}
my $capture_missing = eval { Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => {kind => 'library', id => 'deleted'}, library_exists => sub { 0 }); 1 };
ok(!$capture_missing, 'capturing identity of a missing library fails closed');
my $missing = eval { Plugins::BlissLibrary::Builder::build(%args, scope => {kind => 'library', id => 'deleted'}, library_exists => sub { 0 }); 1 };
ok(!$missing, 'unknown library fails closed');
my $unchecked = eval { Plugins::BlissLibrary::Builder::build(%args, scope => $scope); 1 };
ok(!$unchecked, 'named scope requires explicit library existence check');
my $before = $result->{source}->{membership};
$lms = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
$lms->do(q{DELETE FROM library_track WHERE library='jazz' AND track=1});
$lms->do(q{INSERT INTO library_track VALUES ('jazz',2)});
$lms->disconnect;
my $changed = Plugins::BlissLibrary::Builder::build(%args, scope => $scope, library_exists => sub { 1 });
is_deeply($changed->{row_ids}, [12, 13], 'membership update changes the eligible set');
isnt($changed->{source}->{membership}, $before, 'same-count membership change gets a different digest');
my $capture_changed = eval { Plugins::BlissLibrary::Builder::capture_source_verified(%args, scope => $scope, library_exists => sub { 1 }) };
ok($capture_changed && $capture_named && $capture_changed->{membership} ne $capture_named->{membership}, 'captured source notices same-count membership changes');
my $nonexistent = File::Spec->catfile($dir, 'missing.db');
my $missing_db = eval { Plugins::BlissLibrary::Builder::build(%args, lyrion_path => $nonexistent, scope => {kind => 'all'}); 1 };
ok(!$missing_db && !-e $nonexistent, 'missing source fails without creating a database');
my $wrote;
my $revision = 0;
my $racing_mapper = sub {
    if (!$wrote++) {
        my $writer = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
        $writer->do('UPDATE tracks SET url=? WHERE id=2', undef, 'file:///music/changed' . ++$revision . '.flac');
        $writer->disconnect;
    }
    return $mapper->(@_);
};
my $racing = eval { Plugins::BlissLibrary::Builder::build(%args, scope => {kind => 'all'}, file_for_track => $racing_mapper); 1 };
ok(!$racing && $@ =~ /changed during inventory build/, 'concurrent committed Lyrion changes invalidate the build');
$wrote = 0;
my $verified_race = eval { Plugins::BlissLibrary::Builder::build_verified(%args, scope => {kind => 'all'}, file_for_track => $racing_mapper); 1 };
ok(!$verified_race, 'verified builds reject a database change while reading');
my $alias_lyrion = File::Spec->catfile($dir, 'aliases-lms.db');
my $alias_bliss = File::Spec->catfile($dir, 'aliases-bliss.db');
my $alias_lms = DBI->connect("dbi:SQLite:dbname=$alias_lyrion", '', '', {RaiseError => 1});
$alias_lms->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, tracknum INTEGER, remote INTEGER, audio INTEGER)');
$alias_lms->do('CREATE TABLE library_track (library TEXT, track INTEGER)');
$alias_lms->do(q{INSERT INTO tracks VALUES (1, 'nested', 0, 0, 1)});
$alias_lms->do(q{INSERT INTO library_track VALUES ('jazz', 1)});
my $alias_db = DBI->connect("dbi:SQLite:dbname=$alias_bliss", '', '', {RaiseError => 1});
$alias_db->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER)');
$alias_db->do(q{INSERT INTO TracksV2(rowid, File, Ignore) VALUES (1, 'song.flac', 0), (2, 'nested/song.flac', 0)});
$alias_db->disconnect;
my %alias_args = (lyrion_path => $alias_lyrion, bliss_path => $alias_bliss, source => $source,
    scope => $scope, library_exists => sub { 1 }, file_for_track => sub { ['song.flac', 'nested/song.flac'] });
my $alias_result = Plugins::BlissLibrary::Builder::build(%alias_args);
is_deeply($alias_result->{row_ids}, [1, 2], 'one track can match Bliss identities relative to multiple overlapping roots');
$alias_lms->do(q{INSERT INTO tracks VALUES (2, 'another', 0, 0, 1)});
my %unmatched_alias_args = (%alias_args, file_for_track => sub {
    my ($url) = @_;
    return $url eq 'nested' ? ['song.flac', 'unused.flac'] : ['unused.flac'];
});
my $unmatched_result = eval { Plugins::BlissLibrary::Builder::build(%unmatched_alias_args) };
ok($unmatched_result && @{$unmatched_result->{row_ids}} == 1
    && $unmatched_result->{row_ids}[0] == 1,
    'a collision for an identity absent from Bliss does not block an unrelated eligible track');
$alias_db = DBI->connect("dbi:SQLite:dbname=$alias_bliss", '', '', {RaiseError => 1});
$alias_db->do(q{INSERT INTO TracksV2(rowid, File, Ignore) VALUES (3, 'unused.flac', 1)});
$alias_db->disconnect;
my $ignored_collision = eval { Plugins::BlissLibrary::Builder::build(%unmatched_alias_args); 1 };
ok(!$ignored_collision && $@ =~ /ambiguous/i,
    'an ignored Bliss row still makes a colliding source identity unsafe');
my $ambiguous = eval { Plugins::BlissLibrary::Builder::build(%alias_args); 1 };
ok(!$ambiguous && $@ =~ /ambiguous/i, 'distinct local tracks with the same Bliss identity fail closed');
$alias_lms->disconnect;
done_testing();
