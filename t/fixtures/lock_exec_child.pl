use strict;
use warnings;

my ($ready) = @ARGV;
open my $fh, '>', $ready or die "Cannot signal readiness: $!";
close $fh or die "Cannot close readiness file: $!";
sleep 2;
