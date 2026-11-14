use strict;
use warnings;
use Test::More;
use lib 'lib';
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::Coordinator;

{ package LocalWorker;
  sub new { bless {state => 'running', cancels => 0}, shift }
  sub poll { return {state => $_[0]->{state}, exit_code => defined($_[0]->{code}) ? $_[0]->{code} : $_[0]->{state} eq 'failed' ? 7 : 0, exit_signal => 0} }
  sub cancel { $_[0]->{cancels}++; $_[0]->{state} = 'cancelling'; 1 }
}
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $inventory = Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $scope, source => $source, row_ids => [1, 2]);
my (@workers, @completed, @errors);
my $coordinator = Plugins::BlissLibrary::Coordinator->new(
    spawn => sub { my $worker = LocalWorker->new; push @workers, $worker; return $worker },
    collect => sub { return $inventory },
    max_workers => 2,
);
sub callbacks { return (on_done => sub { push @completed, $_[0] }, on_error => sub { push @errors, $_[0] }) }
my $first = $coordinator->request(scope => $scope, source => $source, callbacks());
my $second = $coordinator->request(scope => $scope, source => $source, callbacks());
is(scalar @workers, 1, 'same generation shares one worker');
ok($coordinator->cancel($first), 'first subscriber can cancel');
is($workers[0]->{cancels}, 0, 'worker is not cancelled while another subscriber remains');
$workers[0]->{state} = 'completed';
$coordinator->poll;
is(scalar @completed, 1, 'remaining subscriber receives completion');
is_deeply($completed[0], $inventory, 'subscriber receives validated inventory');
is(scalar @errors, 0, 'successful build emits no error');
ok(!$coordinator->cancel($second), 'completed subscription cannot be cancelled again');

my $different = { %$source, membership => 'different' };
my $one = $coordinator->request(scope => $scope, source => $source, callbacks());
my $two = $coordinator->request(scope => $scope, source => $different, callbacks());
is(scalar @workers, 3, 'different generations have separate workers');
ok($coordinator->cancel($one), 'last subscriber can cancel');
is($workers[1]->{cancels}, 1, 'last subscriber cancels its worker');
my $joining = eval { $coordinator->request(scope => $scope, source => $source, callbacks()); 1 };
ok(!$joining, 'cannot attach to a worker being cancelled');
$workers[1]->{state} = 'cancelled';
$workers[2]->{state} = 'failed';
$coordinator->poll;
is(scalar @errors, 1, 'worker failure reaches its remaining subscriber');
is(scalar @completed, 1, 'cancelled subscriber does not receive a result');

my $invalid = $coordinator->request(scope => $scope, source => $different, callbacks());
$workers[3]->{state} = 'completed';
$coordinator->poll;
is(scalar @errors, 2, 'result for a different generation fails validation');
is(scalar @completed, 1, 'invalid result is not published');
my (@bounded_workers, @bounded_done);
my $bounded = Plugins::BlissLibrary::Coordinator->new(
    spawn => sub { my $worker = LocalWorker->new; push @bounded_workers, $worker; return $worker },
    collect => sub { return Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $_[1], source => $_[2], row_ids => [1]) },
);
my $bounded_one = $bounded->request(scope => $scope, source => $source, on_done => sub { push @bounded_done, $_[0] }, on_error => sub { die $_[0] });
my $bounded_two = $bounded->request(scope => $scope, source => $different, on_done => sub { push @bounded_done, $_[0] }, on_error => sub { die $_[0] });
is(scalar @bounded_workers, 1, 'default worker limit queues a different generation');
$bounded_workers[0]->{state} = 'completed';
$bounded->poll;
is(scalar @bounded_workers, 2, 'queued generation starts when capacity becomes available');
$bounded_workers[1]->{state} = 'completed';
$bounded->poll;
is(scalar @bounded_done, 2, 'both bounded jobs eventually complete');
my (@order, @fair_workers);
my $fair = Plugins::BlissLibrary::Coordinator->new(
    spawn => sub { push @order, $_[1]->{membership}; my $w = LocalWorker->new; push @fair_workers, $w; return $w },
    collect => sub { return Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $_[1], source => $_[2], row_ids => [1]) },
);
my $cbs = sub { return (on_done => sub {}, on_error => sub {}) };
my $a = $fair->request(scope => $scope, source => {%$source, membership => 'a'}, $cbs->());
my $b = $fair->request(scope => $scope, source => {%$source, membership => 'b'}, $cbs->());
my $c = $fair->request(scope => $scope, source => {%$source, membership => 'c'}, $cbs->());
$fair->cancel($b);
$fair->request(scope => $scope, source => {%$source, membership => 'b'}, $cbs->());
$fair_workers[0]->{state} = 'completed';
$fair->poll;
is_deeply(\@order, ['a', 'c'], 'cancelling and re-adding a queued job preserves FIFO order');
my (@callback_errors, @survivors, @callback_workers);
my $isolation = Plugins::BlissLibrary::Coordinator->new(
    spawn => sub { my $w = LocalWorker->new; push @callback_workers, $w; return $w },
    collect => sub { return $inventory },
    on_callback_error => sub { push @callback_errors, $_[0] },
);
$isolation->request(scope => $scope, source => $source, on_done => sub { die 'callback broke' }, on_error => sub {});
$isolation->request(scope => $scope, source => $source, on_done => sub { push @survivors, 1 }, on_error => sub {});
$callback_workers[0]->{state} = 'completed';
$isolation->poll;
is(scalar @survivors, 1, 'one failing callback does not prevent another subscriber from completing');
like($callback_errors[0] || '', qr/callback broke/, 'callback exception reaches the diagnostic handler');
my ($now, @retry_workers, @retry_results, @retry_errors) = (100);
my $retry = Plugins::BlissLibrary::Coordinator->new(
    clock => sub { $now }, retry_delay => 2, max_busy_retries => 2,
    spawn => sub { my $w = LocalWorker->new; push @retry_workers, $w; return $w },
    collect => sub { return Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $_[1], source => $_[2], row_ids => [3]) },
);
my $retry_token = $retry->request(scope => $scope, source => $source, on_done => sub { push @retry_results, $_[0] }, on_error => sub { push @retry_errors, $_[0] });
$retry_workers[0]->{state} = 'failed';
$retry_workers[0]->{code} = 75;
$retry->poll;
is(scalar @retry_errors, 0, 'lock contention does not fail the subscriber');
is(scalar @retry_workers, 1, 'contended build waits before retrying');
$retry->poll;
is(scalar @retry_workers, 1, 'repeated polls do not start busy workers immediately');
$now += 2;
$retry->poll;
is(scalar @retry_workers, 2, 'contended build retries after its delay');
$retry_workers[1]->{state} = 'completed';
$retry->poll;
is_deeply($retry_results[0]->{row_ids}, [3], 'subscriber receives a later successful result');
my $cancelled = $retry->request(scope => $scope, source => $source, on_done => sub { die 'cancelled callback' }, on_error => sub { die 'cancelled callback' });
$retry_workers[2]->{state} = 'failed'; $retry_workers[2]->{code} = 75;
$retry->poll;
ok($retry->cancel($cancelled), 'waiting subscriber can cancel');
$now += 10; $retry->poll;
is(scalar @retry_workers, 3, 'cancelled waiting job does not restart');
my @limit_errors;
$retry->request(scope => $scope, source => $source, on_done => sub { die 'unexpected success' }, on_error => sub { push @limit_errors, $_[0] });
for my $index (3..5) {
    $retry_workers[$index]->{state} = 'failed'; $retry_workers[$index]->{code} = 75;
    $retry->poll;
    $now += 100; $retry->poll if $index < 5;
}
is(scalar @limit_errors, 1, 'contention eventually reports an error after bounded retries');
like($limit_errors[0] || '', qr/lock|contention/i, 'contention error describes the cause');
my (@fair_retry_workers, @fair_retry_done);
my $fair_retry = Plugins::BlissLibrary::Coordinator->new(
    clock => sub { $now }, retry_delay => 2,
    spawn => sub { my $w = LocalWorker->new; push @fair_retry_workers, $w; return $w },
    collect => sub { return Plugins::BlissLibrary::CandidateInventory::make_inventory(scope => $_[1], source => $_[2], row_ids => [1]) },
);
my $waiting_token = $fair_retry->request(scope => $scope, source => $source, on_done => sub { push @fair_retry_done, 'waiting' }, on_error => sub { die $_[0] });
$fair_retry->request(scope => $scope, source => $different, on_done => sub { push @fair_retry_done, 'other' }, on_error => sub { die $_[0] });
$fair_retry_workers[0]->{state} = 'failed'; $fair_retry_workers[0]->{code} = 75;
$fair_retry->poll;
is(scalar @fair_retry_workers, 2, 'waiting for an external build frees the local worker slot');
$fair_retry_workers[1]->{state} = 'completed'; $fair_retry->poll;
is_deeply(\@fair_retry_done, ['other'], 'another generation completes while the first waits');
$fair_retry->cancel($waiting_token);
done_testing();
