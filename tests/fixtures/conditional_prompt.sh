#!/bin/sh
# Match the handoff fixture's raw PTY. Record consumption separately from echo.
set -eu
stty raw -echo
exec perl -e '
  use strict;
  use warnings;
  use IO::Handle;
  alarm 60;
  my ($mode, $path) = @ARGV;
  open my $log, ">", $path or die $!;
  $log->autoflush(1);
  my ($body, $attempt) = ("", 0);
  print $log "ready\n";
  while (sysread(STDIN, my $byte, 1)) {
    if ($byte ne "\r") {
      $body .= $byte;
      syswrite(STDOUT, $byte);
      next;
    }
    die "unexpected input" unless $body eq "probe42" && ++$attempt <= 2;
    my $state = "accepted";
    $state = "composer" if $mode eq "ignored" || ($mode eq "missed" && $attempt == 1);
    $state = "approval" if $mode eq "approval";
    print $log "$state\n";
    $body = "" unless $state eq "composer";
  }
' "$@"
