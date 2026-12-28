use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use Time::HiRes qw(time sleep);
use Fcntl qw(:flock);
use lib 'lib';
use Plugins::BlissLibrary::Worker;

my $dir = tempdir(CLEANUP => 1);
sub run_until_done {
    my ($worker) = @_;
    my $deadline = time + 5;
    while (time < $deadline) {
        my $status = $worker->poll;
        return $status if $status->{state} ne 'running' && $status->{state} ne 'cancelling';
        sleep 0.02;
    }
    die 'worker did not finish';
}
my $out = File::Spec->catfile($dir, 'success.out');
my $err = File::Spec->catfile($dir, 'success.err');
my $worker = Plugins::BlissLibrary::Worker->start(
    command => [$^X, '-e', 'select undef,undef,undef,0.2; print qq(complete)'],
    stdout_path => $out, stderr_path => $err,
);
is($worker->poll->{state}, 'running', 'start returns while the child is still running');
my $done = run_until_done($worker);
is($done->{state}, 'completed', 'successful child completes');
is($done->{exit_code}, 0, 'success retains exit code');
open my $read, '<', $out or die $!;
is(do { local $/; <$read> }, 'complete', 'child output is captured outside the event loop');
close $read;
is($worker->poll->{state}, 'completed', 'terminal state remains stable');
$worker->cancel;
is($worker->poll->{state}, 'completed', 'cancelling an already completed worker does not change its outcome');
SKIP: {
    skip 'inherited flock requires Unix', 3 if $^O eq 'MSWin32';
    my $locked_out = File::Spec->catfile($dir, 'locked.out');
    my $locked_worker = Plugins::BlissLibrary::Worker->start(
        command=>[$^X, '-e', 'sleep 2'], stdout_path=>$locked_out,
        stderr_path=>File::Spec->catfile($dir,'locked.err'), lock_stdout=>1,
    );
    open my $reader, '+<', $locked_out or die $!;
    ok(!flock($reader, LOCK_EX|LOCK_NB), 'child inherits the exclusive output lock');
    is(run_until_done($locked_worker)->{state}, 'completed', 'locked child completes');
    ok(flock($reader, LOCK_EX|LOCK_NB), 'output lock is available after child exit');
    close $reader;
}
my $failed = Plugins::BlissLibrary::Worker->start(
    command => [$^X, '-e', 'exit 7'],
    stdout_path => File::Spec->catfile($dir, 'failure.out'), stderr_path => File::Spec->catfile($dir, 'failure.err'),
);
my $failure = run_until_done($failed);
is($failure->{state}, 'failed', 'nonzero child exit fails');
is($failure->{exit_code}, 7, 'failure retains exit code');
SKIP: {
    skip 'Unix child reaping semantics required', 2 if $^O eq 'MSWin32';
    my $reaped = Plugins::BlissLibrary::Worker->start(
        command => [$^X, '-e', 'exit 7'],
        stdout_path => File::Spec->catfile($dir, 'reaped.out'), stderr_path => File::Spec->catfile($dir, 'reaped.err'),
    );
    my $pid = $reaped->{proc}->pid;
    is(waitpid($pid, 0), $pid, 'simulated external child reaper collected the worker');
    is($reaped->poll->{state}, 'failed', 'lost exit status cannot be mistaken for successful completion');
}
my $slow = Plugins::BlissLibrary::Worker->start(
    command => [$^X, '-e', 'sleep 10'],
    stdout_path => File::Spec->catfile($dir, 'cancel.out'), stderr_path => File::Spec->catfile($dir, 'cancel.err'),
);
my $cancel_start = time;
$slow->cancel;
cmp_ok(time - $cancel_start, '<', 1, 'cancellation does not wait for the child');
is(run_until_done($slow)->{state}, 'cancelled', 'cancelled child reaches cancelled state');
my $invalid = eval { Plugins::BlissLibrary::Worker->start(command => [], stdout_path => $out, stderr_path => $err); 1 };
ok(!$invalid, 'empty command is rejected');
my $existing_output = eval { Plugins::BlissLibrary::Worker->start(
    command => [$^X, '-e', 'exit 0'], stdout_path => $out,
    stderr_path => File::Spec->catfile($dir, 'no-overwrite.err'),
); 1 };
ok(!$existing_output, 'existing output is never overwritten');
{
    package Local::TiedLogHandle;
    sub TIEHANDLE { bless {}, shift }
    sub PRINT { 1 }
    sub FILENO { return 2 }
}
my ($tied_worker, $tied_error);
{
    local *STDERR;
    tie *STDERR, 'Local::TiedLogHandle';
    $tied_worker = eval { Plugins::BlissLibrary::Worker->start(
        command => [$^X, '-e', 'print qq(tied-log-ok); print STDERR qq(tied-error-ok)'],
        stdout_path => File::Spec->catfile($dir, 'tied.out'),
        stderr_path => File::Spec->catfile($dir, 'tied.err'),
    ) };
    $tied_error = $@;
    $tied_error ||= 'server log handle was not preserved' unless tied *STDERR;
}
ok($tied_worker, 'worker starts when the server has a tied STDERR without an OPEN method') or diag $tied_error;
if ($tied_worker) {
    is(run_until_done($tied_worker)->{state}, 'completed', 'worker completes with a tied server log handle');
    open my $out_fh, '<', File::Spec->catfile($dir, 'tied.out') or die $!;
    is(do { local $/; <$out_fh> }, 'tied-log-ok', 'worker captures stdout when server STDERR is tied');
    close $out_fh;
    open my $err_fh, '<', File::Spec->catfile($dir, 'tied.err') or die $!;
    is(do { local $/; <$err_fh> }, 'tied-error-ok', 'worker captures stderr when server STDERR is tied');
    close $err_fh;
}
is($tied_error, '', 'server log handle remains tied');
done_testing();
