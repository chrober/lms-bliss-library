use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use lib 'lib';
BEGIN {
    $INC{'Slim/Utils/Prefs.pm'} = __FILE__;
    $INC{'Slim/Utils/OSDetect.pm'} = __FILE__;
    $INC{'Slim/Utils/Misc.pm'} = __FILE__;
    $INC{'Slim/Utils/Timers.pm'} = __FILE__;
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
    $INC{'Slim/Music/Import.pm'} = __FILE__;
    $INC{'Slim/Music/VirtualLibraries.pm'} = __FILE__;
    $INC{'Slim/Control/Request.pm'} = __FILE__;
    $INC{'Plugins/BlissLibrary/MixerClient.pm'} = __FILE__;
}
{ package Slim::Utils::Prefs; our $cache; sub preferences { bless {}, 'TestPrefs' } sub dir { $cache } }
{ package TestPrefs; sub get { $Slim::Utils::Prefs::cache } }
{ package Slim::Utils::OSDetect; sub dirsFor { $Slim::Utils::Prefs::cache } }
{ package Slim::Utils::Misc; sub getMediaDirs { ['/music'] } }
{ package Slim::Utils::Timers; our @timers; sub setTimer { push @timers, $_[2] } }
{ package Slim::Utils::Log; our (@warnings, @debug, @categories); sub logger { bless {}, 'TestLog' } sub addLogCategory { push @categories, $_[1]; bless {}, 'TestLog' } }
{ package TestLog; sub warn { push @Slim::Utils::Log::warnings, $_[1] } sub is_debug { 1 } sub debug { push @Slim::Utils::Log::debug, $_[1] } }
{ package Slim::Music::Import; sub lastScanTime { 42 } }
{ package Slim::Music::VirtualLibraries; sub getRealId { $_[1] eq 'jazz' ? $_[1] : undef } }
{ package Slim::Control::Request; our $listener; our $subscriptions = 0; our $unsubscriptions = 0; sub subscribe { $listener = $_[0]; $subscriptions++ } sub unsubscribe { $unsubscriptions++ } }
{ package Slim::Schema; our $dbh; sub dbh { $dbh } }
{ package FakeDb; sub selectall_arrayref { [[0, 'main', $_[0]->{path}]] } sub selectrow_array { 1 } }
{ package Plugins::BlissLibrary::MixerClient; our @requests; sub start { my ($class, %args) = @_; push @requests, $args{request}; return bless {is_current => $args{is_current}}, 'FakeWorker' } }
{ package FakeWorker; our ($fail, $running, $cancelled); sub poll { $running ? {state => 'running'} : $fail ? {state => 'failed', error => 'fixture failure'} : $_[0]->{is_current}->() ? {state => 'completed'} : {state => 'failed'} } sub cancel { $cancelled++ } }
use Plugins::BlissLibrary::LyrionRefresh;

my $dir = tempdir(CLEANUP => 1);
$Slim::Utils::Prefs::cache = $dir;
for my $file ('library.db', 'bliss.db') { open my $fh, '>:raw', File::Spec->catfile($dir, $file) or die $!; print {$fh} 'fixture'; close $fh }
$Slim::Schema::dbh = bless {path => File::Spec->catfile($dir, 'library.db')}, 'FakeDb';
my $now = 100;
no warnings 'redefine';
local *Time::HiRes::time = sub { $now };
my $checks = 0;
local *Plugins::BlissLibrary::SourceIdentity::begin_session = sub { bless {}, 'FakeObserver' };
local *Plugins::BlissLibrary::SourceIdentity::_check_session = sub { $checks++; 1 };
my $runtime = eval { Plugins::BlissLibrary::LyrionRefresh::init('.') };
ok($runtime && $Slim::Control::Request::listener, 'one server-wide runtime subscribes to rescan completion');
is($Slim::Utils::Log::categories[0]->{category}, 'plugin.blisslibrary', 'shared inventory debug category is registered');
my $again = eval { Plugins::BlissLibrary::LyrionRefresh::init('.') };
is($Slim::Control::Request::subscriptions, 1, 'both hosts share one server subscription');
ok(eval { Plugins::BlissLibrary::LyrionRefresh::remember({kind => 'library', id => 'jazz'}); 1 }, 'requested library is registered for future refresh');
if ($Slim::Control::Request::listener) { $Slim::Control::Request::listener->() }
is($Slim::Utils::Log::debug[0], 'Shared inventory: scan completed; queued scopes=1', 'scan queues are logged');
$now += 5;
for (1..3) { last unless @Slim::Utils::Timers::timers; my $timer = shift @Slim::Utils::Timers::timers; $timer->() }
is_deeply($Plugins::BlissLibrary::MixerClient::requests[0]->{scope}, {kind => 'library', id => 'jazz'}, 'scan refresh starts a worker for the previously requested scope');
is($Slim::Utils::Log::debug[1], 'Shared inventory: refresh started scope=jazz', 'refresh start is logged');
is($Slim::Utils::Log::debug[2], 'Shared inventory: refresh completed scope=jazz', 'refresh completion is logged');
cmp_ok($checks, '>=', 2, 'background refresh validates both source observers before accepting its result');
is(scalar @Slim::Utils::Timers::timers, 0, 'refresh does not leave a permanent timer after completion');
$FakeWorker::fail = 1;
$Slim::Control::Request::listener->();
$now += 5;
for (1..2) { last unless @Slim::Utils::Timers::timers; my $timer = shift @Slim::Utils::Timers::timers; $timer->() }
like($Slim::Utils::Log::warnings[0] || '', qr/fixture failure/, 'background refresh failures are logged with context');
$FakeWorker::fail = 0;
$FakeWorker::running = 1;
$Slim::Control::Request::listener->();
$now += 5;
for (1..2) { last unless @Slim::Utils::Timers::timers; my $timer = shift @Slim::Utils::Timers::timers; $timer->() }
Plugins::BlissLibrary::LyrionRefresh::init('t');
Plugins::BlissLibrary::LyrionRefresh::release('.');
is($Slim::Control::Request::unsubscriptions, 0, 'stopping one host leaves the other host subscribed');
Plugins::BlissLibrary::LyrionRefresh::release('t');
is($Slim::Control::Request::unsubscriptions, 1, 'stopping the last host removes the server subscription');
is($FakeWorker::cancelled, 1, 'last host shutdown cancels an active refresh worker');
done_testing();
