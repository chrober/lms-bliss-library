use strict;
use warnings;
use Test::More;

my $path = '.github/workflows/ci.yml';
ok(-r $path, 'the shared component has a CI workflow');
if (-r $path) {
    open my $fh, '<', $path or die $!;
    my $workflow = do { local $/; <$fh> };
    close $fh;
    like($workflow, qr/prove\s+-l\s+t/, 'CI runs the shared component tests');
    like($workflow, qr/libproc-background-perl/, 'CI installs the worker dependency');
} else {
    fail('CI runs the shared component tests');
    fail('CI installs the worker dependency');
}
done_testing();
