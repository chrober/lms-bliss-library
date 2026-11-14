use strict;
use warnings;
use Plugins::BlissLibrary::BuildLock;
my ($dir) = @ARGV;
my $scope = {kind => 'library', id => 'jazz'};
my $source = {lyrion_database => 'lms', bliss_database => 'bliss', scan_generation => 'scan', media_roots => 'roots', membership => 'members'};
my $lock = Plugins::BlissLibrary::BuildLock::try_acquire($dir, scope => $scope, source => $source);
exit($lock ? 0 : 7);
