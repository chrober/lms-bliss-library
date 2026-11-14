use strict;
use warnings;
use Test::More;
use Digest::SHA qw(sha256_hex);
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;

ok(Plugins::BlissLibrary::CandidateInventory::require_contract_version('0.1.0'), 'a matching bundled version is accepted');
my $wrong_version = eval { Plugins::BlissLibrary::CandidateInventory::require_contract_version('0.2.0'); 1 };
ok(!$wrong_version, 'an incompatible bundled version fails closed');
my $missing_version = eval { Plugins::BlissLibrary::CandidateInventory::require_contract_version(); 1 };
ok(!$missing_version, 'a host must explicitly state its expected bundled version');

my $source = {
    lyrion_database => 'lyrion-generation-1',
    bliss_database => 'bliss-generation-1',
    scan_generation => 'scan-1',
    media_roots => 'roots-1',
    membership => 'membership-a',
};
my $scope = { kind => 'library', id => 'christmas' };
my $legacy_key = sha256_hex(Plugins::BlissLibrary::JsonCodec::canonical()->encode({
    schema => 'bliss-candidate-inventory-v1', scope => $scope, source => $source,
}));
isnt(Plugins::BlissLibrary::CandidateInventory::cache_key(scope => $scope, source => $source), $legacy_key,
    'cache keys invalidate snapshots built before overlapping-root alias support');
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(
    scope => $scope, source => $source, row_ids => [8, 2, 5],
);
is_deeply($inventory->{row_ids}, [2, 5, 8], 'row IDs are canonical and sorted');
ok(Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $inventory, scope => $scope, source => $source,
), 'matching scope, generation and content validate');

my $different_membership = { %$source, membership => 'membership-b' };
ok(!Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $inventory, scope => $scope, source => $different_membership,
), 'changed membership invalidates even if track count is unchanged');
ok(!Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $inventory, scope => $scope, source => { %$source, bliss_database => 'replaced' },
), 'replaced Bliss database invalidates row IDs');
ok(!Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $inventory, scope => { kind => 'all' }, source => $source,
), 'a named library cannot validate as unrestricted');
my $corrupt = { %$inventory, row_ids => [2, 5, 9] };
ok(!Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $corrupt, scope => $scope, source => $source,
), 'modified content fails integrity validation');
my $unknown_version = { %$inventory, schema => 'bliss-candidate-inventory-v2' };
ok(!Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $unknown_version, scope => $scope, source => $source,
), 'unknown contract versions fail closed');
for my $bad ([2, 2], [0], [-1], ['abc']) {
    my $ok = eval { Plugins::BlissLibrary::CandidateInventory::make_inventory(
        scope => $scope, source => $source, row_ids => $bad,
    ); 1 };
    ok(!$ok, 'invalid or duplicate row ID is rejected');
}
my $missing_id = eval { Plugins::BlissLibrary::CandidateInventory::make_inventory(
    scope => { kind => 'library' }, source => $source, row_ids => [],
); 1 };
ok(!$missing_id, 'a missing named-library ID never means all tracks');
my $missing_fingerprint = eval { Plugins::BlissLibrary::CandidateInventory::make_inventory(
    scope => $scope, source => { %$source, membership => '' }, row_ids => [],
); 1 };
ok(!$missing_fingerprint, 'missing source identity is rejected');
my $all = Plugins::BlissLibrary::CandidateInventory::make_inventory(
    scope => { kind => 'all' }, source => $source, row_ids => [],
);
ok(Plugins::BlissLibrary::CandidateInventory::validate_inventory(
    $all, scope => { kind => 'all' }, source => $source,
), 'explicit unrestricted scope and empty candidate set validate');
my $membership_a = Plugins::BlissLibrary::CandidateInventory::membership_digest(
    $scope, [2, 5, 8],
);
is($membership_a, Plugins::BlissLibrary::CandidateInventory::membership_digest(
    $scope, [8, 2, 5],
), 'membership digest is independent of row order');
isnt($membership_a, Plugins::BlissLibrary::CandidateInventory::membership_digest(
    $scope, [2, 5, 9],
), 'membership digest detects same-size changes');
isnt($membership_a, Plugins::BlissLibrary::CandidateInventory::membership_digest(
    {kind => 'library', id => 'other'}, [2, 5, 8],
), 'membership digest includes library identity');
my $bad_membership = eval { Plugins::BlissLibrary::CandidateInventory::membership_digest(
    $scope, [2, 2],
); 1 };
ok(!$bad_membership, 'duplicate Lyrion membership IDs are rejected');
my @stream_ids = (2, 5, 8);
my $streamed = eval { Plugins::BlissLibrary::CandidateInventory::membership_digest_ordered($scope, sub { @stream_ids ? [shift @stream_ids] : undef }) };
is($streamed, '4aef4636021e9aea83ae011000dfd3860a0ad2beaaae6b4c49757a8109a55557', 'ordered stream matches the established canonical membership digest');
my $empty_stream = eval { Plugins::BlissLibrary::CandidateInventory::membership_digest_ordered({kind => 'all'}, sub { undef }) };
is($empty_stream, sha256_hex('{"scope":{"kind":"all"},"track_ids":[]}'), 'empty ordered stream has the canonical digest');
for my $bad ([2, 2], [5, 2], [0], ['invalid'], [undef]) {
    my @input = @$bad;
    my $error = eval { Plugins::BlissLibrary::CandidateInventory::membership_digest_ordered($scope, sub { @input ? [shift @input] : undef }); 1 };
    ok(!$error, 'invalid, duplicate or unordered stream fails closed');
}
done_testing();
