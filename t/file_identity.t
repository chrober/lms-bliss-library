use strict;
use warnings;
use utf8;
use Test::More;
use lib 'lib';
BEGIN {
    $INC{'Slim/Utils/Misc.pm'} = __FILE__;
    $INC{'Slim/Utils/Unicode.pm'} = __FILE__;
}
{ package Slim::Utils::Misc;
  sub fileURLFromPath {
      my ($path) = @_;
      $path =~ s{\\}{/}g;
      $path =~ s{ }{%20}g;
      return 'file://' . $path;
  }
  sub pathFromFileURL {
      my ($url) = @_;
      $url =~ s{\Afile://}{}i;
      $url =~ s/#.*//;
      $url =~ s/%20/ /g;
      return $url;
  }
}
{ package Slim::Utils::Unicode; sub utf8decode_locale { $_[0] } }
use Plugins::BlissLibrary::FileIdentity;

my $roots = ['/music', '/music/jazz'];
my $mapper = Plugins::BlissLibrary::FileIdentity::make_mapper($roots);
my $aliases = eval { Plugins::BlissLibrary::FileIdentity::make_alias_mapper($roots) };
is_deeply($aliases && $aliases->('file:///music/jazz/first.flac', 0), ['first.flac', 'jazz/first.flac'],
    'overlapping roots preserve both valid Bliss database identities');
{
    no warnings 'redefine';
    local *Slim::Utils::Misc::pathFromFileURL = sub { die 'unexpected fallback conversion' };
    my $mapped = eval { $aliases->('file:///music/jazz/first.flac', 0) };
    is_deeply($mapped, ['first.flac', 'jazz/first.flac'], 'matching URL roots do not require expensive path fallback');
}
is($mapper->('file:///music/jazz/first.flac', 0), 'first.flac', 'reusable mapper resolves the first track');
is($mapper->('file:///music/second.flac', 0), 'second.flac', 'reusable mapper resolves subsequent tracks');
is(Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///music/jazz/Blue%20Note.flac', 0, $roots), 'Blue Note.flac', 'longest matching root and escaped space');
is(Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///music/album.cue#track3', 3, $roots), 'album.cue.CUE_TRACK.3', 'CUE fragment uses the Bliss suffix');
is(Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///music/Caf%C3%A9.flac', 0, $roots), "Caf\x{e9}.flac", 'UTF-8 URL bytes are decoded');
is(Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///music/a%23b.flac', 0, $roots), 'a#b.flac', 'escaped hash is part of a filename, not a CUE fragment');
is(Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///music/song.flac', 0, ['/']), 'music/song.flac', 'filesystem root yields a relative identity without leading slashes');
ok(!defined Plugins::BlissLibrary::FileIdentity::database_file_for_url('https://example.invalid/a', 0, $roots), 'remote URL is excluded');
ok(!defined Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///musical/not-in-root.flac', 0, $roots), 'root boundary must match exactly');
ok(!defined Plugins::BlissLibrary::FileIdentity::database_file_for_url('file:///MUSIC/wrong-case.flac', 0, $roots), 'case differs and is not silently normalized');
done_testing();
