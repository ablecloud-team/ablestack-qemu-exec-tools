#!/usr/bin/perl
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Consume only CloudStack metadata from an operator-selected read-only CD.
# Never execute user data or trust a guest account name from metadata.
use strict;
use POSIX ();
use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
$ENV{PATH}='/usr/bin:/bin:/usr/sbin:/sbin:/etc';
$ENV{LC_ALL}='C';
umask 0077;
my $base='/opt/ablestack/xinuos';
die "root required\n" if $> != 0;
chdir($base) or die "missing installation\n";
sub read_value {
    my ($path,$limit)=@_;
    die "not a regular file: $path\n" unless -f $path && !-l $path;
    open(INPUT,'<',$path) or die "cannot read $path\n";
    my $buf='';
    while (1) {
        my $n=read(INPUT,my $part,8192);
        die "read failure\n" unless defined $n;
        last if !$n;
        $buf.=$part;
        die "too large\n" if length($buf)>$limit;
    }
    close(INPUT);
    return $buf;
}
sub store {
    my ($path,$data)=@_;
    my $tmp="$path.new.$$";
    sysopen(OUT,$tmp,O_CREAT|O_EXCL|O_WRONLY,0600) or die "create $tmp: $!\n";
    print OUT $data or die "write failure\n";
    close(OUT) or die "close failure\n";
    rename($tmp,$path) or die "rename failure\n";
}
my $root='media/cloudstack';
my $m="$root/metadata";
my $id=read_value("$m/instance-id.txt",100);
my $name=read_value("$m/local-hostname.txt",255);
for ($id,$name) {s/\r?\n\z//;}
die "invalid instance\n" unless $id =~ /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,79}\z/;
die "invalid hostname\n" unless $name =~ /\A[A-Za-z][A-Za-z0-9-]{0,62}\z/;
# SCO_SV uname rejects nodenames longer than eight bytes. Use a stable
# alias per instance rather than silently leaving the build VM name.
if (length($name)>8 && read_value('FAMILY',32) =~ /^openserver/) {
    require lib;
    lib->import($base);
    require Digest::SHA::PurePerl;
    $name=substr($name,0,2).substr(Digest::SHA::PurePerl::sha256_hex("$id:$name"),0,6);
    print "OpenServer short name=$name\n";
}
my $old=-f 'instance' ? read_value('instance',100) : '';
die "different instance, provisioning disabled\n" if $old && $old ne $id;
if (!$old) {
    my $user=read_value('account',32);
    chomp($user);
    die "invalid account\n" unless $user =~ /\A[a-z][a-z0-9]{0,7}\z/;
    my @pw=getpwnam($user);
    die "no dedicated non-root account\n" unless @pw && $pw[2]>0 && $pw[7]=~m{\A/(?:home|u)/[a-z0-9]+\z};
    my $key=read_value("$m/public-keys.txt",8192);
    $key =~ s/\r?\n\z//;
    die "invalid public key\n" unless $key =~ /\A(ssh-ed25519|ssh-rsa) ([A-Za-z0-9+\/=]{40,4096})(?: [^\r\n]*)?\z/;
    $key="$1 $2\n";
    my $ud= -e "$root/userdata/user_data.txt" ? read_value("$root/userdata/user_data.txt",1048576) : '';
    my $pid=fork(); die "fork\n" unless defined $pid;
    if (!$pid) {
        $) = "$pw[3] $pw[3]";
        POSIX::setgid($pw[3]) == 0 or die "gid\n";
        POSIX::setuid($pw[2]) == 0 or die "uid\n";
        die "uid\n" if $< != $pw[2] || $> != $pw[2];
        chdir($pw[7]) or die "home\n";
        mkdir('.ssh',0700) unless -e '.ssh';
        die "unsafe .ssh\n" unless -d '.ssh' && !-l '.ssh' && -o '.ssh';
        chdir('.ssh') or die "ssh directory\n";
        if (-e 'authorized_keys') {
            die "existing keys preserved\n" unless read_value('authorized_keys',8192) eq $key;
        } else {store('authorized_keys',$key);}
        exit 0;
    }
    waitpid($pid,0)==$pid && $?==0 or die "key install failed\n";
    store('user-data',$ud);
    store('hostname',$name);
    store('instance',$id);
    print "seeded $id user-data-bytes=",length($ud),"\n";
} else {
    $name=read_value('hostname',63);
    print "already seeded $id\n";
}
system('hostname',$name)==0 or die "hostname failed\n";
print "hostname=$name\n";
