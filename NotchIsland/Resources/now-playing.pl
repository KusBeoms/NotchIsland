#!/usr/bin/perl
# Loads the now-playing helper (NowPlayingHelper.m) into this Apple-signed process and runs it. The app gives the library's path.
use strict;
use warnings;
use DynaLoader;

my $path = $ARGV[0] or die "usage: now-playing.pl <library>\n";
my $library = DynaLoader::dl_load_file($path, 0) or die DynaLoader::dl_error(), "\n";
my $symbol = DynaLoader::dl_find_symbol($library, "now_playing_run") or die "no entry point\n";
DynaLoader::dl_install_xsub("main::now_playing_run", $symbol);
&main::now_playing_run();
