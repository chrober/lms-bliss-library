use strict;
use warnings;
use Test::More;
use DBI;
use File::Spec;
use File::Temp qw(tempdir);
use JSON::PP;
use Time::HiRes qw(time sleep);
use lib 'lib';
use Plugins::BlissLibrary::Worker;
use Plugins::BlissLibrary::BuildLock;
use Plugins::BlissLibrary::CandidateInventory;
use Plugins::BlissLibrary::Coordinator;
use Plugins::BlissLibrary::SourceIdentity;
use Plugins::BlissLibrary::MixerClient;

my $dir = tempdir(CLEANUP => 1);
my $lyrion = File::Spec->catfile($dir, 'library.db');
my $bliss = File::Spec->catfile($dir, 'bliss.db');
my $lms = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
$lms->do('CREATE TABLE tracks (id INTEGER PRIMARY KEY, url TEXT, tracknum INTEGER, remote INTEGER, audio INTEGER)');
$lms->do('CREATE TABLE library_track (library TEXT, track INTEGER)');
$lms->do(q{INSERT INTO tracks VALUES (1,'file:///music/one.flac',0,0,1), (2,'file:///music/two.flac',0,0,1)});
$lms->do(q{INSERT INTO library_track VALUES ('jazz',1)});
$lms->disconnect;
my $db = DBI->connect("dbi:SQLite:dbname=$bliss", '', '', {RaiseError => 1});
$db->do('CREATE TABLE TracksV2 (File TEXT, Ignore INTEGER)');
$db->do(q{INSERT INTO TracksV2(rowid,File,Ignore) VALUES (11,'one.flac',0), (12,'two.flac',0)});
$db->disconnect;
my $request = File::Spec->catfile($dir, 'request.json');
my $out = File::Spec->catfile($dir, 'result.json');
my $err = File::Spec->catfile($dir, 'stderr.log');
open my $req, '>:raw', $request or die $!;
print {$req} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1',
});
close $req;
my $separator = $^O eq 'MSWin32' ? ';' : ':';
local $ENV{PERL5LIB} = join($separator, ($ENV{BLISS_USE_REAL_LMS} ? () : ('t/stubs')), grep { defined($_) && length($_) } $ENV{PERL5LIB});
local $ENV{BLISS_LYRION_ROOT} = $ENV{BLISS_LYRION_ROOT} || '.';
my $worker = Plugins::BlissLibrary::Worker->start(
    command => [$^X, 'bin/build-inventory.pl', $request], stdout_path => $out, stderr_path => $err,
);
my $deadline = time + 10;
my $status;
while (time < $deadline) {
    $status = $worker->poll;
    last if $status->{state} ne 'running';
    sleep 0.02;
}
is($status->{state}, 'completed', 'separate worker completes a verified build');
open my $result, '<:raw', $out or die $!;
my $inventory = eval { JSON::PP->new->utf8->decode(do { local $/; <$result> }) };
close $result;
is_deeply($inventory->{row_ids}, [11], 'worker builds the selected library inventory');
ok(Plugins::BlissLibrary::CandidateInventory::validate_inventory($inventory, scope => {kind => 'library', id => 'jazz'}, source => $inventory->{source}), 'worker output is a valid inventory');
my $cached_request = File::Spec->catfile($dir, 'cached-request.json');
open my $cached_fh, '>:raw', $cached_request or die $!;
print {$cached_fh} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1',
    cache_dir => $dir, expected_source => $inventory->{source},
});
close $cached_fh;
for my $attempt (1..2) {
    my $cache_out = File::Spec->catfile($dir, "cache-result-$attempt.json");
    my $cache_err = File::Spec->catfile($dir, "cache-stderr-$attempt.log");
    my $cached_worker = Plugins::BlissLibrary::Worker->start(
        command => [$^X, 'bin/build-inventory.pl', $cached_request],
        stdout_path => $cache_out, stderr_path => $cache_err,
    );
    my $until = time + 20;
    my $current;
    while (time < $until) { $current = $cached_worker->poll; last if $current->{state} ne 'running'; sleep 0.02 }
    is($current->{state}, 'completed', "cached worker $attempt completes");
    open my $cache_result, '<:raw', $cache_out or die $!;
    my $value = JSON::PP->new->utf8->decode(do { local $/; <$cache_result> });
    close $cache_result;
    is_deeply($value->{row_ids}, [11], "cached worker $attempt returns the selected tracks");
    open my $log, '<:raw', $cache_err or die $!;
    my $message = do { local $/; <$log> };
    close $log;
    like($message, $attempt == 1 ? qr/cache=built/ : qr/cache=cached/, "cached worker $attempt reports the correct cache outcome");
}
my $held = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $inventory->{scope}, source => $inventory->{source});
my $busy_worker = Plugins::BlissLibrary::Worker->start(
    command => [$^X, 'bin/build-inventory.pl', $cached_request],
    stdout_path => File::Spec->catfile($dir, 'busy-result.json'),
    stderr_path => File::Spec->catfile($dir, 'busy-stderr.log'),
);
my $busy_deadline = time + 20;
my $busy_status;
while (time < $busy_deadline) { $busy_status = $busy_worker->poll; last if $busy_status->{state} ne 'running'; sleep 0.02 }
is($busy_status->{exit_code}, 75, 'worker returns retryable exit status when another process owns its build lock');
$held->release;
my $externally_held = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $inventory->{scope}, source => $inventory->{source});
my ($retry_time, @retry_processes, @retry_outputs, @retry_values, @retry_errors) = (0);
my $retry_coordinator = Plugins::BlissLibrary::Coordinator->new(
    clock => sub { $retry_time }, retry_delay => 2,
    spawn => sub {
        my $n = scalar @retry_processes;
        my $path = File::Spec->catfile($dir, "retry-result-$n.json");
        push @retry_outputs, $path;
        my $child = Plugins::BlissLibrary::Worker->start(
            command => [$^X, 'bin/build-inventory.pl', $cached_request], stdout_path => $path,
            stderr_path => File::Spec->catfile($dir, "retry-stderr-$n.log"),
        );
        push @retry_processes, $child;
        return $child;
    },
    collect => sub {
        open my $f, '<:raw', $retry_outputs[-1] or die $!;
        my $value = JSON::PP->new->utf8->decode(do { local $/; <$f> });
        close $f;
        return $value;
    },
);
$retry_coordinator->request(scope => $inventory->{scope}, source => $inventory->{source},
    on_done => sub { push @retry_values, $_[0] }, on_error => sub { push @retry_errors, $_[0] });
my $contention_deadline = time + 20;
while (time < $contention_deadline && $retry_processes[0]->poll->{state} eq 'running') { sleep 0.02 }
is($retry_processes[0]->poll->{exit_code}, 75, 'coordinated worker sees another process holding the lock');
$retry_coordinator->poll;
is(scalar @retry_errors, 0, 'coordinator retains the subscriber during real lock contention');
$externally_held->release;
$retry_time += 2;
$retry_coordinator->poll;
my $retry_deadline = time + 20;
while (time < $retry_deadline && $retry_coordinator->poll) { sleep 0.02 }
is(scalar @retry_values, 1, 'coordinator eventually delivers a result after the real lock is released');
is_deeply($retry_values[0] && $retry_values[0]->{row_ids}, [11], 'retried worker returns the expected library members');
is(scalar @retry_errors, 0, 'real-process contention and retry complete without error');
my $stale_request = File::Spec->catfile($dir, 'stale-request.json');
open my $stale_fh, '>:raw', $stale_request or die $!;
print {$stale_fh} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $dir,
    expected_source => {%{$inventory->{source}}, bliss_database => 'stale'},
});
close $stale_fh;
my $stale_worker = Plugins::BlissLibrary::Worker->start(
    command => [$^X, 'bin/build-inventory.pl', $stale_request],
    stdout_path => File::Spec->catfile($dir, 'stale-result.json'),
    stderr_path => File::Spec->catfile($dir, 'stale-stderr.log'),
);
my $stale_deadline = time + 20;
my $stale_status;
while (time < $stale_deadline) { $stale_status = $stale_worker->poll; last if $stale_status->{state} ne 'running'; sleep 0.02 }
is($stale_status->{state}, 'failed', 'worker refuses a stale source fingerprint');
my $coordinator_out = File::Spec->catfile($dir, 'coordinator.json');
my $coordinator_err = File::Spec->catfile($dir, 'coordinator.log');
my ($starts, @delivered, @errors) = (0);
my $coordinator = Plugins::BlissLibrary::Coordinator->new(
    spawn => sub {
        $starts++;
        return Plugins::BlissLibrary::Worker->start(command => [$^X, 'bin/build-inventory.pl', $request], stdout_path => $coordinator_out, stderr_path => $coordinator_err);
    },
    collect => sub {
        open my $fh, '<:raw', $coordinator_out or die $!;
        my $value = JSON::PP->new->utf8->decode(do { local $/; <$fh> });
        close $fh;
        return $value;
    },
);
my $first_subscriber = $coordinator->request(scope => $inventory->{scope}, source => $inventory->{source}, on_done => sub { push @delivered, $_[0] }, on_error => sub { push @errors, $_[0] });
$coordinator->request(scope => $inventory->{scope}, source => $inventory->{source}, on_done => sub { push @delivered, $_[0] }, on_error => sub { push @errors, $_[0] });
$coordinator->cancel($first_subscriber);
my $coordinator_deadline = time + 10;
while (time < $coordinator_deadline && $coordinator->poll) { sleep 0.02 }
is($starts, 1, 'two real-process subscribers share one worker');
is(scalar @delivered, 1, 'remaining real-process subscriber receives the result');
is_deeply($delivered[0]->{row_ids}, [11], 'coordinator delivers the validated real-process inventory');
is(scalar @errors, 0, 'real-process coordinated build has no error');
open my $req_again, '>:raw', $request or die $!;
print {$req_again} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => [],
    media_roots => ['/music'], scan_generation => 'scan-1',
});
close $req_again;
my $unverified = Plugins::BlissLibrary::Worker->start(
    command => [$^X, 'bin/build-inventory.pl', $request],
    stdout_path => File::Spec->catfile($dir, 'unverified.json'),
    stderr_path => File::Spec->catfile($dir, 'unverified.log'),
);
$deadline = time + 10;
while (time < $deadline) {
    $status = $unverified->poll;
    last if $status->{state} ne 'running';
    sleep 0.02;
}
is($status->{state}, 'failed', 'worker refuses a library the host has not verified');
my $auto_cache = File::Spec->catdir($dir, 'auto-cache');
mkdir $auto_cache or die $!;
my $auto_request = File::Spec->catfile($dir, 'auto-request.json');
open my $auto_fh, '>:raw', $auto_request or die $!;
print {$auto_fh} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache,
});
close $auto_fh;
for my $attempt (1..3) {
    if ($attempt == 3) {
        my $writer = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
        $writer->do(q{UPDATE library_track SET track=2 WHERE library='jazz' AND track=1});
        $writer->disconnect;
    }
    my $output = File::Spec->catfile($dir, "auto-result-$attempt.json");
    my $logfile = File::Spec->catfile($dir, "auto-stderr-$attempt.log");
    my $child = Plugins::BlissLibrary::Worker->start(command => [$^X, 'bin/build-inventory.pl', $auto_request], stdout_path => $output, stderr_path => $logfile);
    my $until = time + 20;
    my $state;
    while (time < $until) { $state = $child->poll; last if $state->{state} ne 'running'; sleep 0.02 }
    is($state->{state}, 'completed', "worker captures its own source identity for request $attempt");
    if ($state->{state} eq 'completed') {
        open my $result_fh, '<:raw', $output or die $!;
        my $value = JSON::PP->new->utf8->decode(do { local $/; <$result_fh> });
        close $result_fh;
        is_deeply($value->{row_ids}, $attempt == 3 ? [12] : [11], "automatic source request $attempt respects membership");
        open my $log, '<:raw', $logfile or die $!;
        my $message = do { local $/; <$log> };
        close $log;
        like($message, $attempt == 2 ? qr/cache=cached/ : qr/cache=built/, "automatic source request $attempt uses the correct cache generation");
    } else {
        fail("automatic source request $attempt returns membership");
        fail("automatic source request $attempt returns a cache outcome");
    }
}
my $native_request = File::Spec->catfile($dir, 'native-request.json');
open my $native_request_fh, '>:raw', $native_request or die $!;
print {$native_request_fh} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache,
    output_kind => 'mixer-paths-v1',
});
close $native_request_fh;
my $native_out = File::Spec->catfile($dir, 'native-result.json');
my $native_worker = Plugins::BlissLibrary::Worker->start(command => [$^X, 'bin/build-inventory.pl', $native_request],
    stdout_path => $native_out, stderr_path => File::Spec->catfile($dir, 'native-stderr.log'));
my $native_deadline = time + 20;
my $native_status;
while (time < $native_deadline) { $native_status = $native_worker->poll; last if $native_status->{state} ne 'running'; sleep 0.02 }
is($native_status->{state}, 'completed', 'worker can publish native mixer input off the event loop');
my $native_result = eval {
    open my $f, '<:raw', $native_out or die $!;
    my $value = JSON::PP->new->utf8->decode(do { local $/; <$f> });
    close $f;
    $value;
};
is($native_result && $native_result->{schema}, 'bliss-library-mixer-result-v1', 'worker identifies the mixer result envelope');
my $path = $native_result && $native_result->{mixer_artifact} && $native_result->{mixer_artifact}->{path};
my $paths = eval {
    die 'No native artifact returned' unless defined $path;
    open my $f, '<:raw', $path or die $!;
    my $value = JSON::PP->new->utf8->decode(do { local $/; <$f> });
    close $f;
    $value;
};
is_deeply($paths, ['two.flac'], 'worker emits the current library as the native mixer path array');
my $descriptor_request = File::Spec->catfile($dir, 'descriptor-request.json');
open my $descriptor_request_fh, '>:raw', $descriptor_request or die $!;
print {$descriptor_request_fh} JSON::PP->new->utf8->encode({
    schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
    scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
    media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache,
    output_kind => 'mixer-descriptor-v1',
});
close $descriptor_request_fh;
my $descriptor_out = File::Spec->catfile($dir, 'descriptor-result.json');
my $descriptor_worker = Plugins::BlissLibrary::Worker->start(command => [$^X, 'bin/build-inventory.pl', $descriptor_request],
    stdout_path => $descriptor_out, stderr_path => File::Spec->catfile($dir, 'descriptor-stderr.log'));
my $descriptor_deadline = time + 20;
my $descriptor_status;
while (time < $descriptor_deadline) { $descriptor_status = $descriptor_worker->poll; last if $descriptor_status->{state} ne 'running'; sleep 0.02 }
is($descriptor_status->{state}, 'completed', 'worker can return a bounded mixer artifact descriptor');
my $descriptor = eval {
    open my $f, '<:raw', $descriptor_out or die $!;
    my $value = JSON::PP->new->utf8->decode(do { local $/; <$f> });
    close $f;
    $value;
};
is($descriptor && $descriptor->{schema}, 'bliss-library-mixer-descriptor-v1', 'descriptor has an explicit schema');
is_deeply($descriptor && $descriptor->{scope}, {kind => 'library', id => 'jazz'}, 'descriptor binds the selected scope');
ok($descriptor && !exists($descriptor->{inventory}) && $descriptor->{mixer_artifact}->{path}, 'descriptor avoids returning the large inventory to the event loop');
my $client = eval { Plugins::BlissLibrary::MixerClient->start(
    work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'],
    request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
        scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
        media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache},
    is_current => sub { return 1 },
) };
ok($client, 'client starts a real background worker');
my $client_status;
if ($client) {
    my $until = time + 20;
    while (time < $until) { $client_status = $client->poll; last if $client_status->{state} ne 'running'; sleep 0.02 }
}
is($client_status && $client_status->{state}, 'completed', 'client completes without blocking on the worker');
is($client_status && $client_status->{cache_state}, 'cached', 'client reports the shared inventory cache outcome');
is($client_status && $client_status->{cache_key}, Plugins::BlissLibrary::CandidateInventory::cache_key(
    scope => $descriptor->{scope}, source => $descriptor->{source}),
    'client reports the same shared cache key as the inventory contract');
my $client_artifact = $client_status && $client_status->{artifact};
ok($client_artifact && -r $client_artifact->{path}, 'client returns a readable mixer artifact');
SKIP: {
    skip 'Unix child reaping semantics required', 2 if $^O eq 'MSWin32';
    my $reaped_client = Plugins::BlissLibrary::MixerClient->start(
        work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'],
        request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
            scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
            media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache},
        is_current => sub { 1 },
    );
    my $pid = $reaped_client->{worker}->{proc}->pid;
    is(waitpid($pid, 0), $pid, 'external handler reaps completed inventory worker');
    is($reaped_client->poll->{state}, 'completed', 'valid completed descriptor survives lost child exit status');
}
{
    no warnings qw(redefine once);
    local *File::Temp::newdir = sub { die "newdir is unavailable in Lyrion's File::Temp\n" };
    my $legacy_client = eval { Plugins::BlissLibrary::MixerClient->start(
        work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'],
        request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
            scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
            media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache},
        is_current => sub { 1 },
    ) };
    ok($legacy_client, 'client starts with the File::Temp API shipped by Lyrion') or diag $@;
    if ($legacy_client) {
        my $work_path = "$legacy_client->{directory}";
        my $status;
        my $until = time + 20;
        while (time < $until) { $status = $legacy_client->poll; last if $status->{state} ne 'running'; sleep 0.02 }
        is($status && $status->{state}, 'completed', 'client completes with the legacy File::Temp API');
        undef $legacy_client;
        ok(!-e $work_path, 'worker temporary directory is removed when the client is released');
    }
}
my $stale_client = Plugins::BlissLibrary::MixerClient->start(
    work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'],
    request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
        scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
        media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache},
    is_current => sub { return 0 },
);
my $stale_client_status;
my $stale_client_until = time + 20;
while (time < $stale_client_until) { $stale_client_status = $stale_client->poll; last if $stale_client_status->{state} ne 'running'; sleep 0.02 }
is($stale_client_status->{state}, 'failed', 'client refuses an artifact when host freshness validation fails');
my $client_lock = Plugins::BlissLibrary::BuildLock::try_acquire($auto_cache, scope => $descriptor->{scope}, source => $descriptor->{source});
my $client_clock = 0;
my $retry_client = Plugins::BlissLibrary::MixerClient->start(
    work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'], clock => sub { $client_clock },
    request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion, bliss_path => $bliss,
        scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
        media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache},
    is_current => sub { return 1 },
);
my $retry_until = time + 20;
my $retry_status;
while (time < $retry_until) { $retry_status = $retry_client->poll; last if $retry_status->{state} ne 'running' || $retry_status->{waiting}; sleep 0.02 }
ok($retry_status && $retry_status->{state} eq 'running' && $retry_status->{waiting}, 'client waits non-blockingly for a held build lock');
$client_lock->release;
$client_clock += 2;
$retry_until = time + 20;
while (time < $retry_until) { $retry_status = $retry_client->poll; last if $retry_status->{state} ne 'running'; sleep 0.02 }
is($retry_status && $retry_status->{state}, 'completed', 'client retries successfully after contention clears');
my $refuse = eval { Plugins::BlissLibrary::MixerClient->start(
    work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'], request => {},
) ; 1 };
ok(!$refuse, 'client requires a host freshness check');
my $failed_client = Plugins::BlissLibrary::MixerClient->start(
    work_dir => $dir, command => [$^X, '-e', 'die q(inventory fixture failure)'],
    request => {scope => {kind => 'library', id => 'jazz'}, media_roots => ['/music'],
        scan_generation => 'scan-1', cache_dir => $auto_cache}, is_current => sub { 1 },
);
my $failed_status;
my $failed_until = time + 20;
while (time < $failed_until) { $failed_status = $failed_client->poll; last if $failed_status->{state} ne 'running'; sleep 0.02 }
like($failed_status->{error} || '', qr/inventory fixture failure/, 'worker failure reports bounded stderr context');
my $module_dir = File::Spec->catdir($dir, 'parent-include');
mkdir $module_dir or die $!;
open my $module, '>', File::Spec->catfile($module_dir, 'HostOnlyFixture.pm') or die $!;
print {$module} "package HostOnlyFixture; 1;\n";
close $module;
{
    local @INC = ($module_dir, @INC);
    my $included = Plugins::BlissLibrary::MixerClient->start(
        work_dir => $dir, command => [$^X, '-e', 'require HostOnlyFixture; die q(include propagated)'],
        request => {scope => {kind => 'library', id => 'jazz'}, media_roots => ['/music'],
            scan_generation => 'scan-1', cache_dir => $auto_cache}, is_current => sub { 1 },
    );
    my $included_status;
    my $included_until = time + 20;
    while (time < $included_until) { $included_status = $included->poll; last if $included_status->{state} ne 'running'; sleep 0.02 }
    like($included_status->{error} || '', qr/include propagated/, 'worker inherits host Perl include paths');
}
{
    my $scan_fixture = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
    $scan_fixture->do(q{DELETE FROM library_track WHERE library = 'jazz'});
    $scan_fixture->do(q{INSERT INTO library_track VALUES ('jazz',1)});
    $scan_fixture->disconnect;
    my $scan_client = Plugins::BlissLibrary::MixerClient->start(
        work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'],
        request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion,
            bliss_path => File::Spec->catfile($dir, 'unavailable-bliss.db'),
            scope => {kind => 'library', id => 'jazz'}, verified_library_ids => ['jazz'],
            media_roots => ['/music'], scan_generation => 'scan-1', cache_dir => $auto_cache,
            scan_snapshot => 1},
        is_current => sub { 1 },
    );
    my $scan_status;
    my $until = time + 20;
    while (time < $until) { $scan_status = $scan_client->poll; last if $scan_status->{state} ne 'running'; sleep 0.02 }
    is($scan_status->{state}, 'completed', 'scan snapshot succeeds without fingerprinting a changing Bliss database')
        or diag($scan_status->{error} || 'no worker error');
    if ($scan_status->{state} eq 'completed') {
        open my $fh, '<:raw', $scan_status->{artifact}->{path} or die $!;
        my $paths = JSON::PP->new->utf8->decode(do { local $/; <$fh> });
        close $fh;
        is_deeply($paths, ['one.flac'], 'scan snapshot contains only local tracks in the selected library');
    } else { fail('scan snapshot contains only local tracks in the selected library') }
    my $lock_db = DBI->connect("dbi:SQLite:dbname=$lyrion", '', '', {RaiseError => 1});
    $lock_db->do('BEGIN EXCLUSIVE');
    my $clock = 0;
    my $locked = Plugins::BlissLibrary::MixerClient->start(
        work_dir => $dir, command => [$^X, 'bin/build-inventory.pl'], clock => sub { $clock },
        request => {schema => 'bliss-library-worker-request-v1', lyrion_path => $lyrion,
            bliss_path => $bliss, scope => {kind => 'library', id => 'jazz'},
            verified_library_ids => ['jazz'], media_roots => ['/music'], scan_generation => 'scan-1',
            cache_dir => $auto_cache, scan_snapshot => 1}, is_current => sub { 1 },
    );
    my $locked_status;
    $until = time + 15;
    while (time < $until) { $locked_status = $locked->poll; last if $locked_status->{state} ne 'running' || $locked_status->{waiting}; sleep 0.02 }
    ok($locked_status && $locked_status->{waiting}, 'scan snapshot retries a temporary SQLite lock without blocking the caller');
    $lock_db->do('ROLLBACK');
    $lock_db->disconnect;
    $clock += 2;
    $until = time + 20;
    while (time < $until) { $locked_status = $locked->poll; last if $locked_status->{state} ne 'running'; sleep 0.02 }
    is($locked_status->{state}, 'completed', 'scan snapshot succeeds after the database lock is released');
}
done_testing();
