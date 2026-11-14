use strict;
use warnings;
use Test::More;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use lib 'lib';
use Plugins::BlissLibrary::BundleGuard;
use Plugins::BlissLibrary::CandidateInventory;

ok(Plugins::BlissLibrary::BundleGuard::register('.'), 'first complete bundle is accepted');
{
    local $INC{'Plugins/BlissLibrary/LyrionRefresh.pm'} = undef;
    my $loaded = eval { Plugins::BlissLibrary::BundleGuard::register('.'); 1 };
    like($@, qr/Loaded shared inventory module cannot be verified/, 'a partially failed module load fails cleanly');
    ok(!$loaded, 'a partially failed module is never accepted');
}
my $other = tempdir(CLEANUP => 1);
my $target = File::Spec->catdir($other, 'lib', 'Plugins', 'BlissLibrary');
make_path($target, File::Spec->catdir($other, 'bin'));
for my $source (glob File::Spec->catfile('lib', 'Plugins', 'BlissLibrary', '*.pm')) {
    my (undef, undef, $name) = File::Spec->splitpath($source);
    copy($source, File::Spec->catfile($target, $name)) or die $!;
}
copy(File::Spec->catfile('bin', 'build-inventory.pl'), File::Spec->catfile($other, 'bin', 'build-inventory.pl')) or die $!;
ok(Plugins::BlissLibrary::BundleGuard::register($other), 'another host can bundle identical shared files');
open my $fh, '>>:raw', File::Spec->catfile($target, 'MixerAdapter.pm') or die $!;
print {$fh} "\n# altered copy\n";
close $fh;
my $different = eval { Plugins::BlissLibrary::BundleGuard::register($other); 1 };
ok(!$different, 'a different bundled implementation is rejected rather than silently mixed');
my $missing = eval { Plugins::BlissLibrary::BundleGuard::register(File::Spec->catdir($other, 'missing')); 1 };
ok(!$missing, 'missing bundle fails closed');
done_testing();
