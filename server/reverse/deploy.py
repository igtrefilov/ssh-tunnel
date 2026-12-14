#!/usr/bin/env python3
"""Install one side of the optional gateway-to-jump SSH link on Ubuntu."""
import argparse
import ipaddress
import os
from pathlib import Path
import pwd
import re
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent
UNITS = Path("/etc/systemd/system")


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, **kwargs)


def output(*args):
    return run(*args, stdout=subprocess.PIPE).stdout.strip()


def render(name, args):
    def replace(match):
        return str(getattr(args, match[1].lower()))
    return re.sub(r"@([A-Z_]+)@", replace, (HERE / name).read_text())


def put(path, text, mode=0o644, gid=0):
    """Atomically install a root-owned file, leaving identical files alone."""
    if path.is_symlink():
        raise ValueError(f"refusing symlink {path}")
    if path.exists() and path.read_text() == text:
        os.chown(path, 0, gid)
        path.chmod(mode)
        return False
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        tmp.write(text)
    try:
        os.chown(tmp.name, 0, gid)
        os.chmod(tmp.name, mode)
        os.replace(tmp.name, path)
    finally:
        Path(tmp.name).unlink(missing_ok=True)
    return True


def enable(name, content, changed=False):
    path = UNITS / f"{name}.service"
    updated = put(path, content)
    run("systemd-analyze", "verify", path)
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", name)
    run("systemctl", "restart" if changed or updated else "start", name)


def gateway(args, key):
    name = f"ssh-return-{args.jump_id}"
    root = Path("/etc") / name
    identity = root / "identity"
    if root.is_symlink() or identity.is_symlink():
        raise ValueError(f"refusing symlink under {root}")
    if args.role == "prepare":
        if args.dry_run:
            print(f"Generate or reuse {identity} on the gateway")
            return
        root.mkdir(mode=0o700, exist_ok=True)
        if not identity.exists():
            run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", name, "-f", identity)
        print(output("ssh-keygen", "-y", "-P", "", "-f", identity))
        return

    host = str(args.jump_host)
    if args.jump_port != 22:
        host = f"[{host}]:{args.jump_port}"
    pin = f"{host} {key}\n"
    unit = render("gateway.service.in", args)
    if args.jump_port == 22:
        unit = unit.replace(" -p 22 ", " ")  # Preserve the existing default-port unit.
    if args.dry_run:
        print(pin, unit, sep="")
        return
    if not identity.is_file():
        raise ValueError("run prepare on the gateway first")
    known = root / "known_hosts"
    if known.is_symlink() or (known.exists() and known.read_text().split() != pin.split()):
        raise ValueError(f"host key or address changed, check {known} manually")
    if not known.exists():
        put(known, pin, 0o600)
    enable(name, unit)


def ssh_settings(user, addr):
    return output("sshd", "-T", "-C", f"user={user},addr={addr},host={addr}")


def install_policy(args, account, policy):
    path = Path(f"/etc/ssh/sshd_config.d/85-{account}.conf")
    if path.is_symlink():
        raise ValueError(f"refusing symlink {path}")
    old = path.read_text() if path.exists() else None
    baseline = {u: ssh_settings(u, args.gateway_host) for u in ("root", args.ssh_user)}
    changed = put(path, policy)
    try:
        run("sshd", "-t")
        for u, before in baseline.items():
            if ssh_settings(u, args.gateway_host) != before:
                raise ValueError(f"unexpected change to SSH settings for {u}")
        effective = ssh_settings(account, args.gateway_host).splitlines()
        for line in policy.splitlines():
            if line.startswith("    ") and line.strip().lower() not in effective:
                raise ValueError(f"sshd did not apply {line.strip()}")
        if changed:
            run("systemctl", "reload", "ssh")
    except Exception:
        if old is None:
            path.unlink()
        else:
            put(path, old)
        raise


def jump(args, key):
    account = f"revtun{args.gateway_id}"
    home = Path("/var/lib") / account
    name = f"ssh-return-{args.gateway_id}-route"
    script = Path("/usr/local/sbin") / name
    authorized = home / ".ssh/authorized_keys"
    entry = (f'from="{args.gateway_host}",restrict,port-forwarding,'
             f'permitlisten="127.0.0.1:{args.return_port}",command="/bin/false" {key}\n')
    policy = render("sshd.conf.in", args)
    watcher = render("route.sh", args)
    unit = render("route.service.in", args)
    if args.dry_run:
        print(entry, policy, watcher, unit, sep="")
        return

    uid = pwd.getpwnam(args.ssh_user).pw_uid
    if not uid or args.ssh_user == account:
        raise ValueError("specify an existing non-root jump user")
    table = f"ssh_return_{args.gateway_id}"
    if not script.exists() and f"table ip {table}" in output("nft", "list", "tables").splitlines():
        raise ValueError(f"table {table} is already in use")
    try:
        user = pwd.getpwnam(account)
    except KeyError:
        if home.exists():
            raise ValueError(f"unexpected existing directory {home}")
        run("useradd", "--system", "--user-group", "--home-dir", home,
            "--no-create-home", "--shell", "/usr/sbin/nologin", account)
        user = pwd.getpwnam(account)
    if user.pw_dir != str(home) or user.pw_shell != "/usr/sbin/nologin" or not user.pw_uid:
        raise ValueError(f"unexpected account {account}")
    for directory in (home, authorized.parent):
        if directory.is_symlink():
            raise ValueError(f"refusing symlink {directory}")
        run("install", "-d", "-m", "0750", "-o", "root", "-g", str(user.pw_gid), directory)
    if authorized.is_symlink():
        raise ValueError(f"refusing symlink {authorized}")
    if authorized.exists():
        existing = authorized.read_text()
        if len(existing.splitlines()) != 1 or existing.split()[:3] != entry.split():
            raise ValueError(f"existing key or restrictions differ, check {authorized}")
        entry = existing  # Keep the existing key comment.
    run("bash", "-s", "--", "--check", input=watcher)
    install_policy(args, account, policy)
    put(authorized, entry, 0o640, user.pw_gid)
    enable(name, unit, put(script, watcher, 0o755))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=["prepare", "gateway", "jump"])
    parser.add_argument("--public-key-file", type=Path, help="opposite side's trusted Ed25519 public key")
    parser.add_argument("--gateway-host", type=ipaddress.IPv4Address)
    parser.add_argument("--jump-host", type=ipaddress.IPv4Address)
    parser.add_argument("--ssh-user", help="existing jump account used by clients")
    parser.add_argument("--gateway-id", default="151", help="numeric label for the jump-side installation")
    parser.add_argument("--jump-id", default="193", help="numeric label for the gateway-side installation")
    parser.add_argument("--gateway-port", type=int, default=2222)
    parser.add_argument("--jump-port", type=int, default=22)
    parser.add_argument("--return-port", type=int, default=12223)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not args.dry_run and os.geteuid():
        parser.error("run as root or use --dry-run")
    for label in (args.gateway_id, args.jump_id):
        if not re.fullmatch(r"[0-9]{1,6}", label):
            parser.error("IDs must contain 1 to 6 digits")
    if not all(1 <= port <= 65535 for port in (args.gateway_port, args.jump_port, args.return_port)):
        parser.error("port outside 1..65535")
    if args.return_port < 1024 or args.return_port == args.jump_port:
        parser.error("use an unprivileged return port distinct from the jump SSH port")
    if args.role == "jump" and (not args.gateway_host or not re.fullmatch(
            r"[a-z_][a-z0-9_-]{0,31}", args.ssh_user or "")):
        parser.error("jump requires --gateway-host and --ssh-user")
    if args.role == "gateway" and not args.jump_host:
        parser.error("gateway requires --jump-host")
    key = None
    if args.role != "prepare":
        if not args.public_key_file:
            parser.error("--public-key-file is required")
        raw = args.public_key_file.read_text().strip()
        if len(raw.splitlines()) != 1:
            parser.error("supply exactly one public key")
        fields = raw.split()
        if len(fields) < 2 or fields[0] != "ssh-ed25519":
            parser.error("expected a plain Ed25519 public key")
        key = " ".join(fields[:2])
        run("ssh-keygen", "-lf", "-", input=key + "\n", stdout=subprocess.DEVNULL)
    if args.role == "jump":
        jump(args, key)
    else:
        gateway(args, key)


if __name__ == "__main__":
    os.environ["PATH"] = "/usr/sbin:/usr/bin"
    try:
        main()
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
