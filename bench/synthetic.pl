use strict;
use warnings;
use DBI;
use File::Spec;
use File::Temp qw(tempdir);
use Time::HiRes qw(time);
use lib 'lib';
use Plugins::BlissLibrary::Builder;
use Plugins::BlissLibrary::Cache;
use Plugins::BlissLibrary::CachedBuild;
use Plugins::BlissLibrary::MixerAdapter;
use Plugins::BlissLibrary::SourceIdentity;

my $count = shift @ARGV;
die "Usage: perl bench/synthetic.pl TRACK_COUNT\n" unless defined($count) && $count =~ /\A[1-9][0-9]*\z/ && $count <= 250_000 && !@ARGV;
my $dir = tempdir('bliss-inventory-bench-XXXXXXXX', TMPDIR => 1, CLEANUP => 1);
my $lyrion = File::Spec->catfile($dir, 'library.db');
my $bliss = File::Spec->catfile($dir, 'bliss.db');
my $lms = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1, AutoCommit => 1});
my $db = DBI->connect("dbi:SQLite:dbname=$bliss", '', '', {RaiseError => 1, AutoCommit => 1});
$lms->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, tracknum INTEGER, remote INTEGER, audio INTEGER)');
$lms->do('CREATE TABLE library_track (library TEXT, track INTEGER)');
$db->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER)');
$lms->begin_work; $db->begin_work;
my $track = $lms->prepare('INSERT INTO tracks VALUES (?, ?, 0, 0, 1)');
my $member = $lms->prepare('INSERT INTO library_track VALUES (?, ?)');
my $row = $db->prepare('INSERT INTO TracksV2 (rowid, File, Ignore) VALUES (?, ?, 0)');
for my $id (1..$count) {
    $track->execute($id, "file:///music/$id.flac");
    $member->execute('sample', $id) if $id % 2 == 0;
    $row->execute($id, "$id.flac");
}
$lms->commit; $db->commit; $lms->disconnect; $db->disconnect;
my $scope = {kind => 'library', id => 'sample'};
my %args = (lyrion_path => $lyrion, bliss_path => $bliss, scope => $scope,
    source => {scan_generation => 'synthetic-scan', media_roots => 'synthetic-roots'},
    library_exists => sub { $_[0] eq 'sample' },
    file_for_track => sub { my ($url) = @_; return $url =~ m{\Afile:///music/(.*)\z} ? $1 : undef });
my $start = time;
my $source = Plugins::BlissLibrary::Builder::capture_source_verified(%args);
printf "identity_seconds=%.3f\n", time - $start;
$start = time;
my $inventory = Plugins::BlissLibrary::Builder::build_verified(%args);
printf "cold_build_seconds=%.3f\n", time - $start;
die "Unexpected candidate count\n" unless @{$inventory->{row_ids}} == int($count / 2);
Plugins::BlissLibrary::Cache::put($dir, $inventory);
$start = time;
my $cached = Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $source);
die "Cache lookup failed\n" unless $cached;
printf "cache_lookup_seconds=%.3f\n", time - $start;
$start = time;
Plugins::BlissLibrary::SourceIdentity::database_fingerprint($lyrion);
Plugins::BlissLibrary::SourceIdentity::database_fingerprint($bliss);
printf "database_fingerprints_seconds=%.3f\n", time - $start;
$start = time;
my $fresh_source = Plugins::BlissLibrary::Builder::capture_source_verified(%args);
my $result = Plugins::BlissLibrary::CachedBuild::run(dir => $dir, scope => $scope, source => $fresh_source,
    fresh => sub {
        return $fresh_source->{lyrion_database} eq Plugins::BlissLibrary::SourceIdentity::database_fingerprint($lyrion)
            && $fresh_source->{bliss_database} eq Plugins::BlissLibrary::SourceIdentity::database_fingerprint($bliss);
    }, build => sub { die 'Unexpected rebuild' });
die "Cache was not reused\n" unless $result->{state} eq 'cached';
printf "warm_cache_seconds=%.3f\ntracks=%d\nselected=%d\n", time - $start, $count, scalar @{$result->{inventory}->{row_ids}};
$start = time;
my $files = Plugins::BlissLibrary::MixerAdapter::files(inventory => $result->{inventory}, scope => $scope,
    source => $fresh_source, bliss_path => $bliss);
die "Unexpected mixer file count\n" unless @$files == int($count / 2);
printf "mixer_conversion_seconds=%.3f\n", time - $start;
$start = time;
my $built_paths = Plugins::BlissLibrary::MixerAdapter::cached_files(dir => $dir, inventory => $result->{inventory}, scope => $scope,
    source => $fresh_source, bliss_path => $bliss);
die "Mixer conversion was not cached\n" unless $built_paths->{state} eq 'built';
printf "mixer_cache_cold_seconds=%.3f\n", time - $start;
$start = time;
my $cached_paths = Plugins::BlissLibrary::MixerAdapter::cached_files(dir => $dir, inventory => $result->{inventory}, scope => $scope,
    source => $fresh_source, bliss_path => $bliss);
die "Mixer conversion was not reused\n" unless $cached_paths->{state} eq 'cached' && @{$cached_paths->{files}} == int($count / 2);
printf "mixer_cache_warm_seconds=%.3f\n", time - $start;
