use strict;
use warnings;
use Test::More;
use lib 'lib';
use Plugins::BlissLibrary::RefreshQueue;

my ($now, @starts, @errors) = (100);
my $queue = Plugins::BlissLibrary::RefreshQueue->new(
    clock => sub { $now }, debounce => 2,
    start => sub { push @starts, [@_] }, on_error => sub { push @errors, $_[0] },
);
$queue->scan_done; $now += 5; $queue->poll;
is(scalar @starts, 0, 'scan never creates snapshots for unrequested libraries');
$queue->remember({kind => 'library', id => 'jazz'});
$queue->remember({kind => 'library', id => 'rock'});
$queue->scan_done; $queue->scan_done; $queue->poll;
is(scalar @starts, 0, 'repeated scan notifications are debounced');
$now += 2; $queue->poll;
is(scalar @starts, 1, 'at most one requested scope starts at a time');
my $first_scope = $starts[0] && $starts[0]->[0]->{id};
ok(defined($first_scope) && ($first_scope eq 'jazz' || $first_scope eq 'rock'), 'the started scope was previously requested');
$queue->poll;
is(scalar @starts, 1, 'poll does not overlap refresh workers');
if ($starts[0]) { $starts[0]->[1]->(undef) }
$queue->poll;
is(scalar @starts, 2, 'another remembered scope starts after completion');
my $second_scope = $starts[1] && $starts[1]->[0]->{id};
isnt($second_scope, $first_scope, 'each remembered scope refreshes once');
$queue->scan_done;
if ($starts[1]) { $starts[1]->[1]->(undef) }
$now += 2; $queue->poll;
is(scalar @starts, 3, 'a scan during a refresh schedules another pass');
if ($starts[2]) { $starts[2]->[1]->('failed'); }
is(scalar @errors, 1, 'refresh failure is reported');
my $status = $queue->status;
ok($status && $status->{failed}, 'failure remains observable');
my ($retry_time, @attempts) = (0);
my $retry = Plugins::BlissLibrary::RefreshQueue->new(clock => sub { $retry_time }, debounce => 0,
    start => sub { push @attempts, [@_] });
$retry->remember({kind => 'library', id => 'jazz'});
$retry->scan_done; $retry->poll;
$attempts[0]->[1]->('temporary failure');
$attempts[0]->[1]->(undef);
$retry->poll;
is(scalar @attempts, 1, 'failure retry waits and duplicate completion is ignored');
$retry_time += 5; $retry->poll;
is(scalar @attempts, 2, 'failed refresh retries after the first delay');
$attempts[1]->[1]->('temporary failure');
$retry_time += 10; $retry->poll;
is(scalar @attempts, 3, 'failed refresh retries a second time');
$attempts[2]->[1]->('persistent failure');
$retry_time += 100; $retry->poll;
is(scalar @attempts, 3, 'persistent failures stop after bounded attempts');
ok($retry->status->{failed}, 'exhausted failure remains visible');
$retry->scan_done; $retry->poll;
is(scalar @attempts, 4, 'a later scan allows an exhausted scope to retry');
$attempts[3]->[1]->(undef);
is($retry->status->{failed}, 0, 'successful retry clears the failure');
done_testing();
