use strict;
use warnings;
use Test::More;
use JSON::PP ();
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::OptimizerAdapter;

my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [9, 3]);
my %args = (inventory => $inventory, scope => $scope, source => $source,
    metadata => {generated_at => 10, database_cache_identity => 'database-key', lms_scan_time => 5,
        lms_local_track_count => 20, usable_bliss_row_count => 18});
my $payload = eval { Plugins::BlissLibrary::OptimizerAdapter::make_payload(%args) };
is_deeply($payload, {schema_version => 1, schema_identity => 'lms-local-candidate-inventory-v1',
    generated_at => 10, database_cache_identity => 'database-key', lms_scan_time => 5,
    lms_local_track_count => 20, usable_bliss_row_count => 18, allowed_row_ids => [3, 9]},
    'optimizer receives its existing inventory schema and exact eligible rows');
my $encoded = eval { JSON::PP->new->canonical->encode($payload) } || '';
like($encoded, qr/"allowed_row_ids":\[3,9\]/, 'optimizer row IDs are JSON numbers');
for my $bad (
    {%args, scope => {kind => 'library', id => 'rock'}},
    {%args, source => {%$source, membership => 'changed'}},
    {%args, inventory => {%$inventory, row_ids => [3, 10]}},
    {%args, metadata => {%{$args{metadata}}, lms_scan_time => -1}},
    {%args, metadata => {%{$args{metadata}}, database_cache_identity => ''}},
) {
    my $accepted = eval { Plugins::BlissLibrary::OptimizerAdapter::make_payload(%$bad); 1 };
    ok(!$accepted, 'invalid scope, source, content or metadata fails closed');
}
done_testing();
