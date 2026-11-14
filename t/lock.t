use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use Time::HiRes qw(sleep time);
use lib 'lib';
use Plugins::BlissLibrary::BuildLock;

my $dir = tempdir(CLEANUP => 1);
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $lock = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source);
ok($lock, 'first builder acquires lock');
ok(!defined Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source), 'second builder cannot acquire same lock');
my $other = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => {%$source, membership => 'other'});
ok($other, 'different generation has an independent lock');
SKIP: {
    skip 'child process locking not verified on Windows', 2 if $^O eq 'MSWin32';
    my $status = system($^X, '-Ilib', 't/fixtures/lock_child.pl', $dir);
    is($status >> 8, 7, 'a separate process observes the held lock');
    $lock->release;
    $status = system($^X, '-Ilib', 't/fixtures/lock_child.pl', $dir);
    is($status >> 8, 0, 'another process can acquire after release');
}
$lock->release;
my $again = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source);
ok($again, 'lock is available after an owning process exits');
SKIP: {
    skip 'exec descriptor behavior not verified on Windows', 3 if $^O eq 'MSWin32';
    my $ready = File::Spec->catfile($dir, 'exec-ready');
    my $pid = fork();
    die "Cannot fork test child: $!" unless defined $pid;
    if (!$pid) {
        exec $^X, 't/fixtures/lock_exec_child.pl', $ready;
        die "Cannot exec test child: $!";
    }
    my $deadline = time() + 10;
    sleep 0.02 until -e $ready || time() >= $deadline;
    ok(-e $ready, 'child executed while parent held the lock');
    $again->release;
    my $after_exec = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source);
    ok($after_exec, 'exec child does not inherit the lock');
    $after_exec->release if $after_exec;
    waitpid($pid, 0);
    is($? >> 8, 0, 'exec child exited successfully');
}
$again->release;
$other->release;
my @lock_files = glob File::Spec->catfile($dir, 'build-*.lock');
is(scalar @lock_files, 2, 'lock files remain after release to prevent inode races');
done_testing();
