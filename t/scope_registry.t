use strict;
use warnings;
use Test::More;
use File::Spec;
use File::Temp qw(tempdir);
use lib 'lib';
use Plugins::BlissLibrary::ScopeRegistry;

my $dir = tempdir(CLEANUP => 1);
my $first = eval { Plugins::BlissLibrary::ScopeRegistry::remember($dir, {kind => 'library', id => 'jazz'}) };
ok($first, 'a requested virtual-library scope can be remembered');
my $repeat = eval { Plugins::BlissLibrary::ScopeRegistry::remember($dir, {kind => 'library', id => 'jazz'}) };
is($repeat, $first, 'remembering the same scope is idempotent');
my $all = eval { Plugins::BlissLibrary::ScopeRegistry::remember($dir, {kind => 'all'}) };
ok($all, 'the all-tracks scope must be explicitly remembered');
my $loaded = eval { Plugins::BlissLibrary::ScopeRegistry::load($dir) };
is_deeply($loaded && $loaded->{scopes}, [{kind => 'all'}, {kind => 'library', id => 'jazz'}], 'requested scopes survive a fresh registry load');
is($loaded && $loaded->{invalid}, 0, 'valid registry has no invalid records');
if ($first) {
    open my $fh, '>:raw', $first or die $!;
    print {$fh} '{"kind":"all"}';
    close $fh;
}
my $damaged = eval { Plugins::BlissLibrary::ScopeRegistry::load($dir) };
is_deeply($damaged && $damaged->{scopes}, [{kind => 'all'}], 'a modified scope cannot cause the wrong library to be refreshed');
is($damaged && $damaged->{invalid}, 1, 'corrupt scope records are observable');
my $invalid = eval { Plugins::BlissLibrary::ScopeRegistry::remember($dir, {kind => 'library'}); 1 };
ok(!$invalid, 'unknown library is never silently remembered as unrestricted');
done_testing();
