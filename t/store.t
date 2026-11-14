use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use POSIX ();
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::Store;

my $dir = tempdir(CLEANUP => 1);
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [3, 1]);
my $path = Plugins::BlissLibrary::Store::publish($dir, $inventory);
ok(-f $path, 'published artifact exists');
my $loaded = Plugins::BlissLibrary::Store::load($path, scope => $scope, source => $source);
is_deeply($loaded, $inventory, 'published artifact round-trips');
is(Plugins::BlissLibrary::Store::publish($dir, $inventory), $path, 'repeated publication reuses content-addressed file');
SKIP: {
    skip 'fork is not portable on this platform', 2 if $^O eq 'MSWin32';
    pipe(my $read, my $write) or die $!;
    my $concurrent = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [8, 9]);
    my @children;
    for (1..3) {
        my $pid = fork();
        die 'fork failed' unless defined $pid;
        if (!$pid) {
            close $write;
            sysread($read, my $token, 1);
            my $ok = eval { Plugins::BlissLibrary::Store::publish($dir, $concurrent); 1 };
            POSIX::_exit($ok ? 0 : 1);
        }
        push @children, $pid;
    }
    close $read;
    syswrite($write, 'xxx');
    close $write;
    my @statuses;
    for my $pid (@children) { waitpid($pid, 0); push @statuses, $? }
    is_deeply(\@statuses, [0, 0, 0], 'concurrent publishers succeed');
    my $shared = Plugins::BlissLibrary::Store::publish($dir, $concurrent);
    is_deeply(Plugins::BlissLibrary::Store::load($shared, scope => $scope, source => $source), $concurrent, 'concurrent publication exposes a complete artifact');
}
ok(!defined Plugins::BlissLibrary::Store::load($path, scope => $scope, source => {%$source, membership => 'changed'}), 'stale source cannot be loaded');
my $invalid = {%$inventory, sha256 => 'wrong'};
my $invalid_publish = eval { Plugins::BlissLibrary::Store::publish($dir, $invalid); 1 };
ok(!$invalid_publish, 'invalid inventory cannot be published');
open my $fh, '>:raw', $path or die $!;
print {$fh} 'corrupt';
close $fh;
ok(!defined Plugins::BlissLibrary::Store::load($path, scope => $scope, source => $source), 'corrupt artifact cannot be loaded');
my $corrupt_publish = eval { Plugins::BlissLibrary::Store::publish($dir, $inventory); 1 };
ok(!$corrupt_publish, 'corrupted content-addressed file is not silently reused');
done_testing();
