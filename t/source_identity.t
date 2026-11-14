use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use DBI;
use lib 'lib';
use Plugins::BlissLibrary::SourceIdentity;

my $roots = Plugins::BlissLibrary::SourceIdentity::media_roots_fingerprint(['/music', '/music/jazz']);
is(Plugins::BlissLibrary::SourceIdentity::media_roots_fingerprint(['/music', '/music/jazz']), $roots, 'unchanged roots have stable identity');
isnt(Plugins::BlissLibrary::SourceIdentity::media_roots_fingerprint(['/music', '/music/rock']), $roots, 'changed roots have different identity');
my $bad_roots = eval { Plugins::BlissLibrary::SourceIdentity::media_roots_fingerprint(['/music', undef]); 1 };
ok(!$bad_roots, 'missing root is rejected');

my $dir = tempdir(CLEANUP => 1);
my $db = File::Spec->catfile($dir, 'database.sqlite');
sub write_bytes {
    my ($path, $bytes) = @_;
    open my $fh, '>:raw', $path or die $!;
    print {$fh} $bytes or die $!;
    close $fh or die $!;
}
write_bytes($db, 'database-contents');
my $initial = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($db);
like($initial, qr/\A[0-9a-f]{64}\z/, 'returns a SHA-256 fingerprint');
is(Plugins::BlissLibrary::SourceIdentity::database_fingerprint($db), $initial, 'unchanged database has stable fingerprint');
write_bytes($db . '-wal', 'first-wal-record');
my $with_wal = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($db);
isnt($with_wal, $initial, 'WAL appearance changes fingerprint');
write_bytes($db . '-wal', 'other-wal-record');
my $changed_wal = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($db);
isnt($changed_wal, $with_wal, 'same-sized WAL content change changes fingerprint');
write_bytes($db, 'database-modified');
my $changed_db = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($db);
isnt($changed_db, $changed_wal, 'same-sized main database change changes fingerprint');
my $missing = eval { Plugins::BlissLibrary::SourceIdentity::database_fingerprint(File::Spec->catfile($dir, 'missing')); 1 };
ok(!$missing, 'missing database fails closed');
my $sqlite = File::Spec->catfile($dir, 'live.sqlite');
my $connection = DBI->connect("dbi:SQLite:dbname=$sqlite", '', '', {RaiseError => 1});
my ($journal) = $connection->selectrow_array('PRAGMA journal_mode=WAL');
SKIP: {
    skip 'SQLite WAL is unavailable', 2 unless lc($journal || '') eq 'wal';
    $connection->do('CREATE TABLE example (v TEXT)');
    $connection->do(q{INSERT INTO example VALUES ('first')});
    ok(-f "$sqlite-wal", 'SQLite has a live WAL');
    my $before = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($sqlite);
    $connection->do(q{INSERT INTO example VALUES ('second')});
    isnt(Plugins::BlissLibrary::SourceIdentity::database_fingerprint($sqlite), $before, 'committed SQLite WAL transaction changes the fingerprint');
}
$connection->disconnect;
my $watched = File::Spec->catfile($dir, 'watched.sqlite');
my $writer = DBI->connect("dbi:SQLite:dbname=$watched", '', '', {RaiseError => 1});
$writer->do('CREATE TABLE example (value TEXT)');
my $session = eval { Plugins::BlissLibrary::SourceIdentity::begin_session([$watched]) };
ok($session, 'a validation session can watch a real SQLite database');
if ($session) {
    no warnings 'once';
    local $Plugins::BlissLibrary::SourceIdentity::session = $session;
    my $passes = 0;
    my $original = \&Plugins::BlissLibrary::SourceIdentity::_pass;
    no warnings 'redefine';
    local *Plugins::BlissLibrary::SourceIdentity::_pass = sub { $passes++; return $original->(@_) };
    my $first = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($watched);
    my $second = Plugins::BlissLibrary::SourceIdentity::database_fingerprint($watched);
    is($first, $second, 'a stable database retains its verified fingerprint during one worker');
    is($passes, 2, 'a validation session avoids rehashing an unchanged database');
    $writer->do(q{INSERT INTO example VALUES ('changed')});
    my $accepted = eval { Plugins::BlissLibrary::SourceIdentity::database_fingerprint($watched); 1 };
    ok(!$accepted, 'a committed database change invalidates the running session');
}
$writer->disconnect;
my $wal_path = File::Spec->catfile($dir, 'watched-wal.sqlite');
my $wal_writer = DBI->connect("dbi:SQLite:dbname=$wal_path", '', '', {RaiseError => 1});
my ($wal_mode) = $wal_writer->selectrow_array('PRAGMA journal_mode=WAL');
SKIP: {
    skip 'SQLite WAL is unavailable', 1 unless lc($wal_mode || '') eq 'wal';
    $wal_writer->do('CREATE TABLE example (value TEXT)');
    my $wal_session = Plugins::BlissLibrary::SourceIdentity::begin_session([$wal_path]);
    local $Plugins::BlissLibrary::SourceIdentity::session = $wal_session;
    Plugins::BlissLibrary::SourceIdentity::database_fingerprint($wal_path);
    $wal_writer->do(q{INSERT INTO example VALUES ('new WAL entry')});
    my $accepted = eval { Plugins::BlissLibrary::SourceIdentity::database_fingerprint($wal_path); 1 };
    ok(!$accepted, 'a committed WAL change invalidates the running validation session');
}
$wal_writer->disconnect;
done_testing();
