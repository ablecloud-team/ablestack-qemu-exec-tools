#!/usr/bin/perl
# Copyright 2026 ABLECLOUD. Apache-2.0.
# COM2 only. Restricted QGA operations, no shell, no arbitrary executables.
use strict;
use lib '/opt/ablestack/xinuos';
use JSON::PP ();
use Digest::SHA::PurePerl qw(sha256_hex);
use MIME::Base64 qw(encode_base64 decode_base64);
use POSIX qw(WNOHANG strftime);
use Time::HiRes ();
use Fcntl qw(:DEFAULT F_SETFL);
my $base='/opt/ablestack/xinuos';
my $json=JSON::PP->new->ascii->canonical->max_depth(16);
my ($yes,$no)=(JSON::PP::true,JSON::PP::false);
my ($worker,$ticks,$boot,$family,$digest,$service);
my (%jobs,%files,%results);
my $counter=100;
my @rpc=qw(guest-info guest-ping guest-sync-delimited guest-get-time guest-set-time guest-get-osinfo guest-exec guest-exec-status guest-file-open guest-file-close guest-file-read guest-file-write guest-file-flush guest-file-seek);
sub contents {
    open(my $fh,'<',$_[0]) or die "open";
    local $/;
    return scalar <$fh>;
}
sub uuid {
    open(my $f,'<','/dev/urandom') or die "random";
    read($f,my $buf,16)==16 or die "short";
    my $id=unpack('H*',$buf);
    $id =~ s/^(.{8})(.{4}).(.{3}).(.{3})(.{12})$/$1-$2-4$3-8$4-$5/;
    return $id;
}
sub stamp {return strftime('%Y-%m-%dT%H:%M:%S.000Z',gmtime(time+($_[0]||0)))}
sub alive {
    return 0 unless $worker;
    return 1 if waitpid($worker,WNOHANG)==0;
    undef $worker;
    return 0;
}
sub start {
    die if alive();
    my @pw=getpwnam('nobody');
    die unless @pw && $pw[2]>0;
    my $pid=fork();die unless defined $pid;
    if (!$pid) {
        $)="$pw[3] $pw[3]";
        POSIX::setgid($pw[3])==0 && POSIX::setuid($pw[2])==0 && $>==$pw[2] && $<==$pw[2] or POSIX::_exit(126);
        chdir('/') or POSIX::_exit(125);
        exec('/usr/bin/sleep','86400') or POSIX::_exit(127);
    }
    $worker=$pid;
    $ticks=sprintf('%.0f',Time::HiRes::time()*1000000);
    Time::HiRes::usleep(50000);
    die unless alive();
}
sub stop {
    my ($sig)=@_;
    die unless alive() && $worker>1;
    my $pid=$worker;
    kill($sig,$pid)==1 or die;
    waitpid($pid,0)==$pid or die;
    undef $worker;
    die unless ($? & 127)==$sig;
}
sub snapshot {
    my ($r)=@_;
    my @rows;
    my $trunc=$no;
    my $live=alive();
    my $ps=$family eq 'openserver' ? 'ps -e -o pid,ppid,uid,comm |' : 'ps -e -o pid,ppid,user,comm |';
    open(my $f,$ps) or die;
    while (<$f>) {
        next unless /^\s*(\d+)\s+(\d+)\s+(\S+)\s+(?:\S*\/)?([A-Za-z0-9_.+-]+)/;
        my ($p,$parent,$owner,$name)=(0+$1,0+$2,"$3","$4");
        next if !$p;
        if ($family eq 'openserver') {
            next unless $owner =~ /^\d+$/;
            my $account = getpwuid($owner);
            $owner = defined($account) ? "$account" : "$owner";
        }
        if (@rows>=350) {$trunc=$yes;next}
        my $mine=$live && $worker==$p && $parent==$$ && $name eq 'sleep';
        # COM2 is rate limited. Carry shared identity fields once per response.
        push @rows,[$p,$parent,$owner,$name,($mine?"$ticks":'0'),($mine?[$service]:[])];
    }
    close($f) && @rows or die;
    return {schemaVersion=>'1.0',kind=>'snapshot',requestId=>$r->{requestId},authority=>$r->{authority},
        snapshotId=>uuid(),bootId=>$boot,observedAt=>stamp(),expiresAt=>stamp(10),status=>($trunc?'PARTIAL':'OK'),
        truncated=>$trunc,totalKnown=>($trunc?undef:scalar @rows),xinuosRows=>\@rows};
}
sub action {
    my ($r)=@_;
    my $op=$r->{operationId};
    die unless $op =~ /\A[a-f0-9-]{36}\z/;
    if (exists $results{$op}) {
        my $old=$results{$op};
        die unless $old->{authority}{vmUuid} eq $r->{authority}{vmUuid};
        return $old;
    }
    die if $r->{kind} ne 'actionRequest' || keys(%results)>=256;
    my $i=$r->{identity};
    my $a=$r->{action};
    my $restart=$a eq 'service.restart';
    die unless $restart || $a eq 'process.kill' || $a eq 'process.terminate';
    my $res={map {$_=>$r->{$_}} qw(schemaVersion requestId authority operationId action identity service)};
    @$res{qw(kind state effect submittedAt completedAt guestExecPid guestExitCode postcondition error)}=
      ('actionResult','FAILED','NOT_STARTED',stamp(),stamp(),undef,undef,'NOT_CHECKED',{code=>'STALE_IDENTITY',message=>'Target changed',retryMode=>'NONE'});
    $results{$op}=$res;
    return $res unless alive() && $i->{vmUuid} eq $r->{authority}{vmUuid} && $i->{bootId} eq $boot && $i->{pid}==$worker && $i->{startTicks} eq $ticks;
    return $res if $restart ? $json->encode($r->{service}) ne $json->encode($service) : defined($r->{service});
    @$res{qw(state effect completedAt error)}=('UNKNOWN','MAY_HAVE_RUN',undef,{code=>'RESULT_UNKNOWN',message=>'Inspect worker',retryMode=>'READ_ONLY'});
    stop($a eq 'process.kill'?9:15);
    start() if $restart;
    die if $restart && $worker==$i->{pid};
    @$res{qw(state effect completedAt guestExitCode postcondition error)}=('SUCCEEDED','VERIFIED',stamp(),0,$restart?'SERVICE_RESTART_VERIFIED':'TARGET_EXITED',undef);
    return $res;
}
sub clock {
    my ($ns)=@_;
    die unless $ns =~ /\A[12]\d{18}\z/;
    open(my $f,'ps -e -o comm |') or die;
    while (<$f>) {die if /\b(?:xntpd|ntpd|chronyd|openntpd)\s*$/}
    close($f) or die;
    return system("$base/clock","$ns")==0 ? 0 : 1;
}
sub run {
    my ($p,$args)=@_;
    my ($mode,$data,$allowed)=@$args;
    return (clock($mode),'') if $p eq '/usr/local/libexec/ablestack-clock' && @$args==1;
    die unless $p eq "$base/agent.pl";
    if ($mode eq 'proof') {
        die unless $data =~ /\A[0-9a-f-]{36}\z/;
        return (0,$json->encode({requestId=>$data,sha256=>$digest,worker=>alive()?$yes:$no}));
    }
    die unless @$args==3 && grep {$_ eq $digest} split(/,/,$allowed);
    my $r=$json->decode(decode_base64($data));
    die unless $r->{schemaVersion} eq '1.0';
    return (0,$json->encode(snapshot($r))) if $mode eq 'list' && $r->{operation} eq 'process.list';
    return (0,$json->encode(action($r))) if $mode eq 'action';
    die;
}
sub transfer {
    my ($cmd,$a)=@_;
    if ($cmd eq 'guest-file-open') {
        die if keys(%files)>=12;
        my $path=$a->{path};
        die unless $path =~ m{\A/var/run/ablestack-transfer/([A-Za-z0-9_][A-Za-z0-9_.-]{0,99})\z};
        my $file="transfer/$1";
        die if -l $file;
        my $mode=$a->{mode}||'r'; $mode=~s/b//;
        my %m=('r'=>O_RDONLY,'w'=>O_WRONLY|O_CREAT|O_TRUNC,'a'=>O_WRONLY|O_CREAT|O_APPEND,
            'r+'=>O_RDWR,'w+'=>O_RDWR|O_CREAT|O_TRUNC,'a+'=>O_RDWR|O_CREAT|O_APPEND);
        die unless exists $m{$mode};
        sysopen(my $f,$file,$m{$mode},0600) or die;
        $files{++$counter}=$f;
        return 0+$counter;
    }
    my $f=$files{$a->{handle}} or die;
    if ($cmd eq 'guest-file-close') {close($f);delete $files{$a->{handle}};return {}}
    if ($cmd eq 'guest-file-flush') {return {}}
    if ($cmd eq 'guest-file-read') {
        my $n=$a->{count}||4096;die if $n<1 || $n>32768;
        my $r=sysread($f,my $data,$n);die unless defined $r;
        return {count=>$r,'buf-b64'=>encode_base64($data,''),eof=>($r<$n?$yes:$no)};
    }
    if ($cmd eq 'guest-file-write') {
        my $buf=decode_base64($a->{'buf-b64'});
        my $n=defined $a->{count}?$a->{count}:length($buf);
        die if $n<0 || $n>length($buf) || (-s $f)+$n>4194304;
        my $r=syswrite($f,$buf,$n);die unless defined $r;
        return {count=>$r,eof=>$no};
    }
    if ($cmd eq 'guest-file-seek') {
        my %w=(set=>0,cur=>1,end=>2,0=>0,1=>1,2=>2);
        die unless exists $w{$a->{whence}} && abs($a->{offset})<=4194304;
        my $pos=sysseek($f,$a->{offset},$w{$a->{whence}});die unless defined $pos && $pos<=4194304;
        return {position=>0+$pos};
    }
    die;
}
sub reply {
    my ($cmd,$a)=@_;
    return {} if $cmd eq 'guest-ping';
    return {version=>'0.11.1',supported_commands=>[map {{name=>$_,enabled=>$yes,'success-response'=>$yes}} @rpc]} if $cmd eq 'guest-info';
    return {id=>$family,name=>$family,'version-id'=>($family eq 'unixware'?'7.1.4':'6.0.0'),machine=>'i386','kernel-release'=>'5'} if $cmd eq 'guest-get-osinfo';
    if ($cmd eq 'guest-set-time') {die if clock($a->{time});return {}}
    return transfer($cmd,$a) if $cmd =~ /^guest-file-/;
    if ($cmd eq 'guest-exec') {
        for my $id (keys %jobs) {delete $jobs{$id} if time()-$jobs{$id}[0]>60}
        die if keys(%jobs)>=32;
        my ($rc,$out)=run($a->{path},$a->{arg});
        $jobs{++$counter}=[time(),{exited=>$yes,exitcode=>$rc,'out-data'=>encode_base64($out,'')}];
        return {pid=>0+$counter};
    }
    if ($cmd eq 'guest-exec-status') {my $job=delete $jobs{$a->{pid}} or die;return $job->[1]}
    die;
}
sub frame {
    my ($raw)=@_;
    my $r=$json->decode($raw);
    my $cmd=$r->{execute};
    # Return decimal integers verbatim on 32-bit Perl.
    if ($cmd eq 'guest-sync-delimited') {
        die unless $raw =~ /"id"\s*:\s*([0-9]{1,19})\s*}/;
        return "\xff".'{"return":'.$1.'}';
    }
    if ($cmd eq 'guest-get-time') {
        my ($s,$us)=Time::HiRes::gettimeofday();
        return sprintf('{"return":%d%06d000}',$s,$us);
    }
    if ($cmd eq 'guest-set-time') {
        die unless $raw =~ /"time"\s*:\s*(\d{19})\s*}/;
        $r->{arguments}{time}=$1;
    }
    return $json->encode({return=>reply($cmd,$r->{arguments}||{})});
}
umask 0077;
$ENV{PATH}='/usr/bin:/bin:/usr/sbin:/sbin';
$ENV{LC_ALL}='C';
die unless $>==0;
chdir($base) or die;
$family=contents('FAMILY');chomp $family;
die unless $family eq 'unixware' || $family eq 'openserver';
$digest=sha256_hex(contents('agent.pl'));
$service={manager=>'child',name=>'ablestack-worker',configurationHash=>sha256_hex($digest.':sleep:86400:nobody')};
$boot=$family.':'.uuid();
mkdir('transfer',0700) unless -d 'transfer';
die if -l 'transfer' || !-o 'transfer';
my $dev=$family eq 'unixware'?'/dev/term/01':'/dev/tty2a';
die "missing COM2 $dev\n" unless -c $dev;
sysopen(my $tty,$dev,O_RDWR|O_NONBLOCK) or die "open $dev: $!";
open(STDIN,'<&',fileno($tty)) or die;
system('stty','raw','-echo','clocal','-ixon','-ixoff','115200')==0 or die "stty";
fcntl($tty,F_SETFL,0) or die "blocking mode";
open(STDIN,'<','/dev/null') or die;
$SIG{TERM}=sub {exit 0};
END {stop(15) if $worker && alive()}
start();
print "ready $family\n";
my $buf='';
while (1) {
    my $n=sysread($tty,my $block,4096);
    die "tty disconnected" unless defined($n) && $n;
    for my $byte (split //,$block) {
        if ($byte eq "\xff") {$buf='';next}
        if ($byte ne "\n") {$buf.=$byte if length($buf)<=65536;next}
        my $resp=eval {frame($buf)} || '{"error":{"class":"GenericError","desc":"Request rejected"}}';
        $buf='';
        $resp.="\n";
        while (length($resp)) {
            my $count=syswrite($tty,$resp,length($resp));
            die "write" unless $count;
            substr($resp,0,$count,'');
        }
    }
}
