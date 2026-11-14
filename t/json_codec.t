use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use lib 'lib';
use Plugins::BlissLibrary::JsonCodec;
use Plugins::BlissLibrary::CandidateInventory;

my @fixtures = (
    {scope => {kind => 'library', id => "Música \" / \\ \n \x{1F3B5}"}, track_ids => [1, 17, 999999999999999]},
    {scope => {kind => 'all'}, track_ids => []},
);
for my $fixture (@fixtures) {
    my $expected = JSON::PP->new->canonical->utf8->encode($fixture);
    my $codec = Plugins::BlissLibrary::JsonCodec::canonical();
    my $encoded = eval { $codec->encode($fixture) };
    is($encoded, $expected, 'codec preserves canonical UTF-8 artifact bytes');
    my $decoded = eval { $codec->decode($expected) };
    is_deeply($decoded, $fixture, 'codec decodes existing canonical artifacts');
}
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [1, 3]);
my $codec = Plugins::BlissLibrary::JsonCodec::canonical();
my $before = $codec->encode($inventory);
ok(Plugins::BlissLibrary::CandidateInventory::validate_inventory($inventory, scope => $scope, source => $source), 'valid inventory stays valid when using native JSON');
is($codec->encode($inventory), $before, 'validation does not change numeric row IDs into strings');
done_testing();
