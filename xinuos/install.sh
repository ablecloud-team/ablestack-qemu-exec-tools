#!/bin/sh
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -eu
PATH=/sbin:/usr/sbin:/bin:/usr/bin:/etc
export PATH
umask 077
cd "`dirname "$0"`"
case "`uname -s`:`uname -r`:`uname -v`:`uname -m`" in
  UnixWare:5:7.1.4:i386) os=unixware ;;
  SCO_SV:5:6.0.0:i386) os=openserver ;;
  *) echo "Unsupported system" >&2; exit 1 ;;
esac
test "`cat FAMILY`" = "$os" || { echo "Wrong Tools media" >&2; exit 1; }
case "${1:---check}" in
  --check) exec sh ./inspect.sh ;;
  --install)
    test "`id -u`" = 0 || exit 1
    # OpenServer does not always provision a non-login nobody account.
    if id nobody >/dev/null 2>&1; then
        :
    elif test "$os" = openserver; then
        test -x /bin/false
        useradd -d /nonexistent -s /bin/false nobody
        passwd -l nobody
    fi
    /usr/bin/perl -e 'my @u=getpwnam("nobody"); exit((@u && $u[2]>0) ? 0 : 1)'
    dest=/opt/ablestack/xinuos
    mkdir -p "$dest"
    mkdir -p "$dest/JSON/PP" "$dest/Digest/SHA"
    for name in inspect.sh FAMILY process.pl seed.pl configure JSON/PP.pm JSON/PP/Boolean.pm Digest/SHA/PurePerl.pm agent.pl clock start-agent; do
        cp "$name" "$dest/$name.new"
        chmod 500 "$dest/$name.new"
        mv -f "$dest/$name.new" "$dest/$name"
    done
    /usr/bin/perl -c "$dest/seed.pl"
    /usr/bin/perl -c "$dest/process.pl"
    /usr/bin/perl -c "$dest/agent.pl"
    if test -f /etc/rc2.d/S99ablega; then
        grep '^# ABLESTACK Xinuos agent$' /etc/rc2.d/S99ablega >/dev/null || exit 1
    fi
    cp "$dest/start-agent" /etc/rc2.d/S99ablega
    chmod 500 /etc/rc2.d/S99ablega
    legacy=/etc/rc2.d/S98ablegrow
    if test -f "$legacy" && grep '^# ABLESTACK Xinuos root growth$' "$legacy" >/dev/null; then
        rm -f "$legacy"
    fi
    if test -n "${2:-}"; then
        case "$2" in *[!a-z0-9]*|root) exit 2 ;; esac
        test -x /usr/bin/perl || exit 1
        hook=/etc/rc2.d/S98ablecfg
        if test -f "$hook"; then
            grep '^# ABLESTACK Xinuos config$' "$hook" >/dev/null || exit 1
        fi
        echo "$2" > "$dest/account"
        echo '#!/bin/sh' > "$hook.new"
        echo '# ABLESTACK Xinuos config' >> "$hook.new"
        echo 'exec /opt/ablestack/xinuos/configure "$@"' >> "$hook.new"
        chmod 500 "$hook.new"
        mv -f "$hook.new" "$hook"
    fi
    exec "$dest/inspect.sh" ;;
  *) echo 'Use --check or --install' >&2; exit 2 ;;
esac
