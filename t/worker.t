use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use Time::HiRes qw(time sleep);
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
my $failed = Plugins::BlissLibrary::Worker->start(
    command => [$^X, '-e', 'exit 7'],
    stdout_path => File::Spec->catfile($dir, 'failure.out'), stderr_path => File::Spec->catfile($dir, 'failure.err'),
);
my $failure = run_until_done($failed);
is($failure->{state}, 'failed', 'nonzero child exit fails');
is($failure->{exit_code}, 7, 'failure retains exit code');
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
done_testing();
