use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use lib 'lib';
use Plugins::BlissLibrary::ScopeRegistry;
use Plugins::BlissLibrary::RefreshRuntime;

my $dir = tempdir(CLEANUP => 1);
Plugins::BlissLibrary::ScopeRegistry::remember($dir, {kind => 'library', id => 'jazz'});
my ($now, @timers, @started, $event) = (100);
my $runtime = eval { Plugins::BlissLibrary::RefreshRuntime->new(dir => $dir, clock => sub { $now },
    subscribe => sub { $event = $_[0] }, schedule => sub { push @timers, $_[1] },
    launch => sub { push @started, [@_] }) };
ok($runtime && $event, 'runtime subscribes to library updates');
is(scalar @timers, 0, 'no recurring timer runs while idle');
if ($event) { $event->(); $event->() }
is(scalar @timers, 1, 'repeated scan events schedule only one timer');
$now += 5;
if (@timers) { my $timer = shift @timers; $timer->() }
is(scalar @started, 1, 'a previously remembered scope is refreshed after restart');
is_deeply($started[0] && $started[0]->[0], {kind => 'library', id => 'jazz'}, 'refresh uses the remembered scope');
if ($started[0]) { $started[0]->[1]->(undef) }
while (@timers) { my $timer = shift @timers; $timer->() }
is(scalar @timers, 0, 'refresh timer stops after all work is complete');
my $remembered = $runtime && eval { $runtime->remember({kind => 'library', id => 'rock'}) };
ok($remembered, 'a newly requested scope is persisted');
my $loaded = Plugins::BlissLibrary::ScopeRegistry::load($dir);
is_deeply($loaded->{scopes}, [{kind => 'library', id => 'jazz'}, {kind => 'library', id => 'rock'}], 'new requested scope survives a registry reload');
my $shared_subscriptions = 0;
my %shared_args = (dir => $dir, clock => sub { $now },
    subscribe => sub { $shared_subscriptions++ }, schedule => sub {}, launch => sub {});
my $shared_one = eval { Plugins::BlissLibrary::RefreshRuntime->shared(%shared_args) };
my $shared_two = eval { Plugins::BlissLibrary::RefreshRuntime->shared(%shared_args) };
ok($shared_one && $shared_one == $shared_two, 'both hosts use one refresh runtime in the Lyrion process');
is($shared_subscriptions, 1, 'the scan event is subscribed only once for both hosts');
my $other = tempdir(CLEANUP => 1);
my $conflicting = eval { Plugins::BlissLibrary::RefreshRuntime->shared(%shared_args, dir => $other); 1 };
ok(!$conflicting, 'hosts cannot silently use different shared cache directories');
my $stopped = eval { $shared_one->stop; 1 };
ok($stopped, 'shared runtime can be stopped when its hosts shut down');
my $replacement = eval { Plugins::BlissLibrary::RefreshRuntime->shared(%shared_args) };
ok($replacement && $replacement != $shared_one, 'a later plugin initialization creates a fresh runtime');
done_testing();
