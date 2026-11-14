use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use POSIX ();
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::Cache;

my $dir = tempdir(CLEANUP => 1);
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [1, 3]);
ok(!defined Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $source), 'cache initially misses');
my $path = Plugins::BlissLibrary::Cache::put($dir, $inventory);
ok(-f $path, 'cache publishes an artifact');
is_deeply(Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $source), $inventory, 'same scope and generation yields a hit');
ok(!defined Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => {%$source, membership => 'different'}), 'different membership yields a miss');
ok(!defined Plugins::BlissLibrary::Cache::get($dir, scope => {kind => 'all'}, source => $source), 'unrestricted scope cannot reuse named scope');
my $other_scope = {kind => 'library', id => 'other'};
my $key = Plugins::BlissLibrary::CandidateInventory::cache_key(scope => $other_scope, source => $source);
my $bad_index = File::Spec->catfile($dir, "index-$key.txt");
open my $bad_fh, '>:raw', $bad_index or die $!;
print {$bad_fh} "../outside.json\n";
close $bad_fh;
ok(!defined Plugins::BlissLibrary::Cache::get($dir, scope => $other_scope, source => $source), 'malformed index cannot escape the cache directory');
is(Plugins::BlissLibrary::Cache::put($dir, $inventory), $path, 'identical publication is idempotent');
my $conflict = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [1, 4]);
my $conflict_ok = eval { Plugins::BlissLibrary::Cache::put($dir, $conflict); 1 };
ok(!$conflict_ok, 'conflicting results for the same source generation are rejected');
is_deeply(Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $source), $inventory, 'conflict does not replace the original index');
SKIP: {
    skip 'fork is not portable on this platform', 2 if $^O eq 'MSWin32';
    my $other_source = {%$source, membership => 'concurrent'};
    my $other = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $other_source, row_ids => [21, 22]);
    pipe(my $read, my $write) or die $!;
    my @children;
    for (1..3) {
        my $pid = fork();
        die 'fork failed' unless defined $pid;
        if (!$pid) {
            close $write;
            sysread($read, my $token, 1);
            my $ok = eval { Plugins::BlissLibrary::Cache::put($dir, $other); 1 };
            POSIX::_exit($ok ? 0 : 1);
        }
        push @children, $pid;
    }
    close $read;
    syswrite($write, 'xxx');
    close $write;
    my @statuses;
    for my $pid (@children) { waitpid($pid, 0); push @statuses, $? }
    is_deeply(\@statuses, [0, 0, 0], 'concurrent identical publishers succeed');
    is_deeply(Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $other_source), $other, 'concurrent cache publication yields a complete entry');
}
open my $fh, '>:raw', $path or die $!;
print {$fh} 'broken';
close $fh;
ok(!defined Plugins::BlissLibrary::Cache::get($dir, scope => $scope, source => $source), 'corrupt indexed artifact is a miss');
done_testing();
