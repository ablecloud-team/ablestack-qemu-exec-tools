# SPDX-License-Identifier: Apache-2.0
"""Manage only the runtime firewalld exceptions owned by X-COLO listeners."""

import fcntl
import ipaddress
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys

ROOT = Path("/run/ablestack-vm-ftctl-firewall")
SERVICE = "ablestack-vm-ftctl-remote-nbd"


def run(*args, allowed=(0,)):
    result = subprocess.run(args, capture_output=True, text=True, timeout=6,
                            env=dict(os.environ, LC_ALL="C"))
    if result.returncode not in allowed:
        raise RuntimeError(f"{args[0]} {args[1]} failed ({result.returncode})")
    return result.stdout.strip()


def address(host):
    ip = ipaddress.IPv4Address(socket.gethostbyname(host))
    if ip.is_unspecified or ip.is_multicast or ip.is_loopback or ip.is_reserved:
        raise ValueError("invalid FT address")
    return str(ip)


def route(ip):
    return json.loads(run("ip", "-j", "-4", "route", "get", ip))[0]


def source(host):
    return address(route(address(host))["prefsrc"])


def zone_for(peer):
    # firewalld matches source bindings before interface bindings.
    device = route(peer)["dev"]
    zone = interface_zone = ""
    for line in run("firewall-cmd", "--get-active-zones").splitlines():
        if not line.startswith(" "):
            zone = line.split()[0]
        elif line.strip().startswith("interfaces:") and device in line.split()[1:]:
            interface_zone = zone
        elif line.strip().startswith("sources:"):
            for binding in line.split()[1:]:
                try:
                    if ipaddress.ip_address(peer) in ipaddress.ip_network(binding, strict=False):
                        return zone
                except ValueError:
                    continue
    return interface_zone or run("firewall-cmd", "--get-default-zone")


def covers(ports, number):
    for item in ports.split():
        span, _, proto = item.partition("/")
        if proto == "tcp":
            low, _, high = span.partition("-")
            if int(low) <= number <= int(high or low):
                return True
    return False


def runtime_ports(zone):
    ports = run("firewall-cmd", "--zone=" + zone, "--list-ports")
    services = run("firewall-cmd", "--zone=" + zone, "--list-services").split()
    if SERVICE in services:
        # The daemon can still have the previous RPM's service definition.
        info = run("firewall-cmd", "--info-service=" + SERVICE)
        for line in info.splitlines():
            if line.strip().startswith("ports:"):
                ports += " " + line.split(":", 1)[1]
    return ports


def listener(peer, dest, text):
    peer, dest = address(peer), address(dest)
    port = int(text)
    if not 1024 <= port <= 65535 or route(dest).get("type") != "local":
        raise ValueError("invalid FT listener")
    rule = (f'rule family="ipv4" source address="{peer}/32" destination address="{dest}/32" '
            f'port port="{port}" protocol="tcp" accept')
    return zone_for(peer), rule, port


def present(zone, rule):
    status = run("firewall-cmd", "--zone=" + zone, "--query-rich-rule=" + rule, allowed=(0, 1))
    if status not in ("yes", "no"):
        raise RuntimeError("unexpected firewalld query result")
    return status == "yes"


def reconcile(owner, listeners):
    """Serialize check/add and remove only exact rules recorded by FTCTL."""
    ROOT.mkdir(mode=0o700, exist_ok=True)
    with (ROOT / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = ROOT / "rules.json"
        records = json.loads(path.read_text()) if path.exists() else []

        def save():
            temp = path.with_suffix(".tmp")
            temp.write_text(json.dumps(records))
            temp.replace(path)

        ports = {}
        wanted = []
        for zone, rule, number in listeners:
            if zone not in ports:
                ports[zone] = runtime_ports(zone)
            if covers(ports[zone], number):
                continue
            record = [zone, rule, owner]
            if any(row[:2] == record[:2] and row != record for row in records):
                raise RuntimeError(f"FT listener already reserved: {zone}/{number}")
            if not present(zone, rule):
                # Journal before mutation so a killed worker can be cleaned up.
                if record not in records:
                    records.append(record)
                    save()
                run("firewall-cmd", "--zone=" + zone, "--add-rich-rule=" + rule)
                if not present(zone, rule):
                    raise RuntimeError(f"FT rule verification failed: {zone}/{number}")
            if record in records:
                wanted.append(record)
        for record in records.copy():
            zone, rule, key = record
            if key == owner and record not in wanted:
                if present(zone, rule):
                    run("firewall-cmd", "--zone=" + zone, "--remove-rich-rule=" + rule)
                    if present(zone, rule):
                        raise RuntimeError(f"FT rule removal failed: {zone}")
                records.remove(record)
                save()
        return len(wanted)


def main(action, vm, role, *args):
    if action == "sources":
        print(" ".join(source(host) for host in args))
        return
    if action not in ("ensure", "release") or role not in ("primary", "secondary", "seed") or not vm:
        raise ValueError("invalid operation")
    if not shutil.which("firewall-cmd"):
        if shutil.which("systemctl") and run("systemctl", "is-active", "firewalld", allowed=(0, 3, 4)) == "active":
            raise RuntimeError("active firewalld has no firewall-cmd")
        print("unmanaged")
        return
    state = run("systemctl", "is-active", "firewalld", allowed=(0, 3))
    if state in ("inactive", "failed"):
        print("inactive")
        return
    if state != "active":
        raise RuntimeError("firewalld state unavailable")
    if action == "ensure" and len(args) != (3 if role == "seed" else 6):
        raise ValueError("missing FT listener")
    listeners = [listener(*args[i:i + 3]) for i in range(0, len(args), 3)]
    count = reconcile([vm, role], listeners)
    print(f"active:{count}")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (OSError, ValueError, KeyError, IndexError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"FT firewall: {error}", file=sys.stderr)
        sys.exit(1)
