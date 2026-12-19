#!/usr/bin/env python3
"""Apply FTCTL changes only. Never flush or replay another controller's rules."""
import datetime
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

NAME = "ablestack-vm-ftctl-remote-nbd"
BACKUP = Path(os.getenv("FTCTL_FIREWALLD_BACKUP_DIR", "/var/backups/ablestack/ftctl-firewall"))
SAVERS = ("iptables-save", "ip6tables-save", "ebtables-save", "ipset")


def run(*args, query=False):
    result = subprocess.run(args, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=45)
    if query and result.returncode in (0, 1):
        return result.returncode == 0
    if result.returncode:
        raise RuntimeError(f"{args[0]} {args[1:]}: {result.stderr.strip()}")
    return result.stdout.strip()


def kernel_rules(data):
    """Ignore counters, retain all tables, chain policies and per-chain ordering."""
    chains = {}
    table = ""
    for line in data.splitlines():
        if line.startswith("*"):
            table = line
        elif line.startswith(":"):
            name, policy = line.split()[:2]
            chains[(table, name[1:])] = [policy]
        elif line.startswith("-A "):
            chains.setdefault((table, line.split()[1]), []).append(line)
    return chains


def verify_previous(old, new):
    current = kernel_rules(new)
    for chain, rules in kernel_rules(old).items():
        actual = iter(current.get(chain, []))
        if not all(rule in actual for rule in rules):
            raise RuntimeError(f"existing chain changed: {chain}")


def snapshot(live, directory, chroot):
    # Save kernel state independently of firewalld. --runtime-to-permanent
    # neither sees external security groups nor preserves their lifetime.
    if chroot:
        return
    if shutil.which("iptables") and not shutil.which("iptables-save"):
        raise RuntimeError("iptables-save is required before changing a live firewall")
    for cmd in SAVERS:
        if shutil.which(cmd):
            args = ("save",) if cmd == "ipset" else ()
            (directory / cmd).write_text(run(cmd, *args) + "\n")
    if shutil.which("nft"):
        (directory / "nft.rules").write_text(run("nft", "list", "ruleset") + "\n")
    if not live:
        return
    for opt in ("--list-all-zones", "--list-all-policies", "--get-ipsets"):
        (directory / opt[2:]).write_text(run("firewall-cmd", opt) + "\n")
    for opt in ("--get-all-rules", "--get-all-chains", "--get-all-passthroughs"):
        (directory / opt[2:]).write_text(run("firewall-cmd", "--direct", opt) + "\n")


def backup(live, config, chroot):
    if config.resolve() in (BACKUP.resolve(), *BACKUP.resolve().parents):
        raise RuntimeError("backup directory cannot be inside firewalld configuration")
    BACKUP.mkdir(mode=0o700, parents=True, exist_ok=True)
    prefix = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-")
    dest = Path(tempfile.mkdtemp(prefix=prefix, dir=BACKUP))
    print(f"backup={dest}", flush=True)
    if config.exists():
        shutil.copytree(config, dest / "firewalld", symlinks=True)
    if config == Path("/etc/firewalld"):
        for name in ("iptables", "ip6tables", "ebtables", "firewalld"):
            file = Path("/etc/sysconfig") / name
            if file.is_file():
                shutil.copy2(file, dest / ("sysconfig-" + name))
    snapshot(live, dest, chroot)
    (dest / "complete").touch()
    return dest


def verify_kernel(dest):
    for cmd in SAVERS[:3]:
        saved = dest / cmd
        if saved.exists():
            verify_previous(saved.read_text(), run(cmd))
    if (dest / "ipset").exists():
        # Membership/timeout may change during the transaction; verify set names.
        before = {s.split()[1] for s in (dest / "ipset").read_text().splitlines()
                  if s.startswith("create ")}
        if before and before.difference(run("ipset", "list", "-name").splitlines()):
            raise RuntimeError("an existing ipset disappeared")
    for opt in ("--get-all-rules", "--get-all-chains", "--get-all-passthroughs"):
        saved = dest / opt[2:]
        if saved.exists() and saved.read_text().strip() != run("firewall-cmd", "--direct", opt):
            raise RuntimeError(f"firewalld direct configuration changed: {opt}")


def service_ports(args):
    if len(args) == 1 and args[0] == "firewall-cmd":
        info = run(*args, "--info-service=" + NAME)
        for line in info.splitlines():
            if line.strip().startswith("ports:"):
                return set(line.split(":", 1)[1].split())
        raise RuntimeError("cannot read runtime service ports")
    return set(run(*args, "--service=" + NAME, "--get-ports").split())


def register(permanent, live, path, xml, ports):
    if live and NAME not in run(*permanent, "--get-services").split():
        # Register via D-Bus, so the permanent service is immediately known.
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory) / path.name
            tmp.write_text(xml)
            run(*permanent, "--new-service-from-file=" + str(tmp))
    elif not live:
        path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        if not path.exists() or path.read_text() != xml:
            with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
                tmp.write(xml)
            os.chmod(tmp.name, 0o644)
            os.replace(tmp.name, path)
    if live:
        old = service_ports(permanent)
        for port in sorted(ports - old):
            run(*permanent, "--service=" + NAME, "--add-port=" + port)
        for port in sorted(old - ports):
            run(*permanent, "--service=" + NAME, "--remove-port=" + port)


def binding(args, zone, operation, sources):
    for source in sources or [""]:
        if source:
            option = "rich-rule"
            value = f'rule family="ipv4" source address="{source}" service name="{NAME}" accept'
        else:
            option, value = "service", NAME
        prefix = [*args, "--zone=" + zone]
        test = f"--query-{option}={value}"
        if operation == "remove":
            if run(*prefix, test, query=True):
                run(*prefix, f"--remove-{option}={value}")
        elif operation != "status":
            run(*prefix, f"--add-{option}={value}")
        if run(*prefix, test, query=True) != (operation != "remove"):
            raise RuntimeError(f"{args} {zone}: {option} verification failed")


def temporary_rules(zone, action, sources, ports):
    # A newly registered service may exist only in the permanent D-Bus scope.
    # Track only the transient rules that this invocation actually added.
    root = Path(os.getenv("FTCTL_FIREWALLD_RUN_DIR", "/run/ablestack-ftctl-firewall"))
    state = root / (zone + ".json")
    owned = set(json.loads(state.read_text())) if state.exists() else set()
    cmd = ["firewall-cmd", "--zone=" + zone]

    def save():
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = state.with_suffix(".tmp")
        tmp.write_text(json.dumps(sorted(owned)))
        os.replace(tmp, state)

    if action == "remove":
        for rule in sorted(owned):
            if run(*cmd, "--query-rich-rule=" + rule, query=True):
                run(*cmd, "--remove-rich-rule=" + rule)
            owned.remove(rule)
            save()
        return
    for source in sources or [""]:
        for port in sorted(ports):
            rule = f'rule family="ipv4" source address="{source}" ' if source else "rule "
            rule += f'port port="{port[:-4]}" protocol="tcp" accept'
            if action != "status" and not run(*cmd, "--query-rich-rule=" + rule, query=True):
                run(*cmd, "--add-rich-rule=" + rule)
                owned.add(rule)
                save()
            run(*cmd, "--query-rich-rule=" + rule)
    print("runtime=temporary port rules until firewalld reads the new service")


def daemon_running():
    if shutil.which("systemctl") and subprocess.run(
            ["systemctl", "is-active", "--quiet", "firewalld"], timeout=10).returncode == 0:
        return True
    # A private or non-systemd daemon must not have its files edited offline.
    return bool(shutil.which("firewall-cmd") and subprocess.run(
        ["firewall-cmd", "--state"], stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, timeout=10).returncode == 0)


def tcp_numbers(items):
    for value in items:
        port, protocol = value.split("/")
        if protocol != "tcp":
            raise ValueError("unexpected non-TCP FTCTL port")
        ends = port.split("-")
        yield from range(int(ends[0]), int(ends[-1]) + 1)


def execute(action, path, xml, ports):
    chroot = bool(shutil.which("systemd-detect-virt") and subprocess.run(
        ["systemd-detect-virt", "--chroot"], timeout=10).returncode == 0)
    live = not chroot and daemon_running()
    permanent = ["firewall-cmd", "--permanent"] if live else ["firewall-offline-cmd"]
    runtime = ["firewall-cmd"]
    if live and run(*runtime, "--state") != "running":
        raise RuntimeError("firewalld is not ready")
    zone = os.getenv("FTCTL_FIREWALLD_ZONE") or run(permanent[0], "--get-default-zone")
    if not re.fullmatch(r"[\w-]+", zone):
        raise RuntimeError("cannot determine target zone")
    sources = os.getenv("FTCTL_FIREWALLD_SOURCES", "").split()
    if sources:
        sources = [str(ipaddress.IPv4Network(s)) for s in sources]
        if action != "remove":
            for args in ([permanent, runtime] if live else [permanent]):
                if (NAME in run(*args, "--get-services").split() and
                        run(*args, "--zone=" + zone, "--query-service=" + NAME, query=True)):
                    raise RuntimeError("unrestricted service already present; review scope")
    if action != "status":
        run(permanent[0], "--check-config")
        dest = backup(live, path.parent.parent, chroot)
    known = live and NAME in run(*runtime, "--get-services").split()
    current_ports = service_ports(runtime) if known else set()
    if action in ("apply", "reload"):
        # Scoped refresh must not silently leave an obsolete live range open.
        if set(tcp_numbers(current_ports)) - set(tcp_numbers(ports)):
            raise RuntimeError("live range reduction requires an explicit maintenance change")
        register(permanent, live, path, xml, ports)
    if action != "remove" and service_ports(permanent) != ports:
        raise RuntimeError("permanent service definition differs from FTCTL settings")
    binding(permanent, zone, action, sources)
    if live:
        if action == "remove":
            if known:
                binding(runtime, zone, action, sources)
            temporary_rules(zone, action, sources, ports)
        elif known and current_ports == ports:
            binding(runtime, zone, action, sources)
        else:
            temporary_rules(zone, action, sources, ports)
    if action in ("apply", "reload"):
        run(permanent[0], "--check-config")
        verify_kernel(dest)
    print(f"service_file={path}")
    print(f"firewalld={'active' if live else 'inactive'}")
    if action != "remove":
        print(f"permanent_zone_{zone}=enabled")
        if live:
            print(f"runtime_zone_{zone}=enabled")
    print(f"service={NAME} zone={zone} mode={'live' if live else 'offline'} action={action} verified")


def main():
    os.environ['LC_ALL'] = 'C'
    os.umask(0o077)
    action, file_name = sys.argv[1:]
    if action not in ("apply", "reload", "remove", "status"):
        raise ValueError("expected apply, reload, remove or status")
    xml = sys.stdin.read()
    ports = set()
    for entry in ET.fromstring(xml).findall("port"):
        value = entry.attrib["port"]
        if not re.fullmatch(r"[0-9]+(-[0-9]+)?", value):
            raise ValueError(value)
        ends = list(map(int, value.split("-")))
        if not 0 < ends[0] <= ends[-1] <= 65535:
            raise ValueError(value)
        ports.add(value + "/tcp")
    BACKUP.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (BACKUP / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        execute(action, Path(file_name), xml, ports)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(f"FTCTL firewall: {exc}")
