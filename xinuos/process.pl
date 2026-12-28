#!/usr/bin/perl
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Constrained foreground worker session. No shell command or PID is supplied by clients.
use strict;
use POSIX qw(WNOHANG);
$ENV{PATH}='/usr/bin:/bin:/usr/sbin:/sbin';
$ENV{LC_ALL}='C';
$|=1;
my $worker;
sub snapshot {
    my $seen=0;
    my $total=0;
    open(PS, 'ps -e -o pid,comm |') or die "ps unavailable\n";
    while (<PS>) {
        next unless /^\s*(\d+)\s+(?:\S*\/)?([a-zA-Z0-9._+-]+)/;
        my ($pid,$name)=($1,$2);
        $total++;
        if ($worker && $pid == $worker) {
            die "unexpected child name: $name\n" unless $name eq 'sleep';
            $seen=1;
            print "worker pid=$pid name=$name\n";
        } elsif ($total <= 6) {
            print "pid=$pid name=$name\n";
        }
    }
    close(PS) or die "ps failed\n";
    die "unrecognized ps output\n" unless $total;
    print "snapshot count=$total managed=$seen\n";
    return $seen;
}
sub start_worker {
    die "already started\n" if $worker;
    my $pid=fork();
    die "fork failed\n" unless defined $pid;
    if (!$pid) {
        $SIG{HUP}=$SIG{TERM}=$SIG{INT}='DEFAULT';
        exec('/usr/bin/sleep','300') or POSIX::_exit(127);
    }
    $worker=$pid;
    sleep 1;
    die "worker unavailable\n" unless snapshot();
}
sub stop_worker {
    my ($sig)=@_;
    die "no child\n" unless $worker && $worker>1;
    my $pid=$worker;
    if (waitpid($pid,WNOHANG)!=0) { undef $worker;die "child already exited\n"; }
    kill($sig,$pid)==1 or die "signal failed\n";
    waitpid($pid,0)==$pid or die "wait failed\n";
    my $status=$? & 127;
    undef $worker;
    die "unexpected exit\n" unless $sig==$status;
    print "stopped pid=$pid signal=$status\n";
}
END {
    if ($worker && $worker>1 && waitpid($worker,WNOHANG)==0) {
        kill(9,$worker);
        waitpid($worker,0);
    }
}
$SIG{HUP}=$SIG{TERM}=$SIG{INT}=sub {die "session closed\n"};
my $mode=shift || 'list';
if ($mode eq 'list') {snapshot();}
elsif ($mode eq 'test') {
    start_worker();
    my $old=$worker;
    stop_worker(15);
    start_worker();
    die "identity not renewed\n" if $old==$worker;
    print "restart old=$old new=$worker\n";
    stop_worker(9);
    snapshot();
    print "process-test OK\n";
} else {die "use list or test\n";}
