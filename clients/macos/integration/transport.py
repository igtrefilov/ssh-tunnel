#!/usr/bin/env python3
"""Exercise the actual macOS transport against temporary SSH and SOCKS endpoints."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import pwd
import shutil
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid


def exact(sock, length):
    data = b""
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        if not chunk:
            raise EOFError("peer closed")
        data += chunk
    return data


def address(sock, atyp):
    if atyp == 1:
        host = socket.inet_ntoa(exact(sock, 4))
    elif atyp == 3:
        host = exact(sock, exact(sock, 1)[0]).decode("ascii")
    elif atyp == 4:
        host = socket.inet_ntop(socket.AF_INET6, exact(sock, 16))
    else:
        raise ValueError(f"Unknown address type {atyp}")
    return host, struct.unpack("!H", exact(sock, 2))[0]


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Socks(socketserver.BaseRequestHandler):
    def handle(self):
        sock = self.request
        sock.settimeout(8)
        reply = bytes.fromhex("05 00 00 01 00 00 00 00 00 00")
        try:
            assert exact(sock, 3) == b"\x05\x01\x00"
            sock.sendall(b"\x05\x00")
            ver, command, reserved, atyp = exact(sock, 4)
            assert ver == 5 and reserved == 0
            destination = address(sock, atyp)
            if command == 1:
                assert destination == ("127.0.0.1", self.server.allowed_tcp)
                with socket.create_connection(destination, timeout=5) as remote:
                    sock.sendall(reply)
                    while (chunk := sock.recv(32768)):
                        remote.sendall(chunk)
                        sock.sendall(exact(remote, len(chunk)))
            elif command == 5:
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as remote:
                    remote.settimeout(5)
                    sock.sendall(reply)
                    while True:
                        count, size, atyp = struct.unpack("!HBB", exact(sock, 4))
                        assert size == 10 and atyp == 1
                        udp_dest = address(sock, atyp)
                        assert udp_dest == ("127.0.0.1", self.server.allowed_udp)
                        remote.sendto(exact(sock, count), udp_dest)
                        data, (host, udp_port) = remote.recvfrom(65507)
                        response = struct.pack("!HBB", len(data), 10, 1) + socket.inet_aton(host)
                        response += struct.pack("!H", udp_port) + data
                        # Deliberately split the response prefix to exercise stream reads.
                        sock.sendall(response[:1])
                        sock.sendall(response[1:])
            else:
                raise ValueError(f"Unknown SOCKS command {command}")
        except EOFError:
            pass  # The controller's liveness probe only does method negotiation.


class TCP(socketserver.BaseRequestHandler):
    def handle(self):
        while (payload := self.request.recv(32768)):
            self.request.sendall(payload)


class UDP(socketserver.BaseRequestHandler):
    def handle(self):
        payload, sock = self.request
        sock.sendto(payload, self.client_address)


class TCPServer(socketserver.ThreadingTCPServer):
    daemon_threads = True


class UnixServer(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True


@contextlib.contextmanager
def serve(server):
    with server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            server.shutdown()
            thread.join(3)


@contextlib.contextmanager
def backend(binary, directory, socks_port, tcp_port, udp_port):
    if binary:
        config = directory / "socks.yml"
        config.write_text(f"main:\n  workers: 1\n  port: {socks_port}\n  listen-address: '127.0.0.1'\n"
                          "misc:\n  log-level: warn\n  limit-nofile: 4096\n")
        process = subprocess.Popen([str(binary.resolve()), str(config)])
        try:
            wait(process, socks_port)
            yield
        finally:
            terminate(process)
    else:
        proxy = TCPServer(("127.0.0.1", socks_port), Socks)
        proxy.allowed_tcp, proxy.allowed_udp = tcp_port, udp_port
        with serve(proxy):
            yield


def wait(process, service_port):
    for _ in range(80):
        if process.poll() is not None:
            raise RuntimeError(f"server exited ({process.returncode})")
        try:
            with socket.create_connection(("127.0.0.1", service_port), 0.1):
                return
        except ConnectionRefusedError:
            time.sleep(0.1)
    raise RuntimeError("loopback server not listening")


def terminate(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM) if process.pid == os.getpgid(process.pid) else process.terminate()
        try:
            process.wait(4)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(4)


def genkey(path):
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(path)], check=True)
    return " ".join(path.with_suffix(".pub").read_text().split()[:2])


@contextlib.contextmanager
def sshd(directory, name, ssh_port, destination, identity, public_key, user):
    host_key = directory / (name + "-key")
    key = genkey(host_key)
    authorized = directory / (name + "-authorized")
    authorized.write_text(public_key + "\n")
    authorized.chmod(0o600)
    config = directory / (name + ".conf")
    config.write_text(f"""Port {ssh_port}
ListenAddress 127.0.0.1
PidFile "{directory / (name + ".pid")}"
HostKey "{host_key}"
AuthorizedKeysFile "{authorized}"
StrictModes no
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
PermitRootLogin prohibit-password
AllowUsers {user}
AllowTcpForwarding local
PermitOpen 127.0.0.1:{destination}
AllowStreamLocalForwarding no
PermitTTY no
LogLevel VERBOSE
""")
    executable = shutil.which("sshd") or "/usr/sbin/sshd"
    host = {"id": str(uuid.uuid4()), "host": "127.0.0.1", "port": str(ssh_port),
            "user": user, "identity": str(identity), "hostKey": key}
    with (directory / (name + ".log")).open("w+") as log:
        process = subprocess.Popen([executable, "-D", "-e", "-f", str(config)],
                                   stdout=log, stderr=log, start_new_session=True)
        try:
            wait(process, ssh_port)
            yield host
        except BaseException:
            log.seek(0)
            sys.stderr.write(log.read())
            raise
        finally:
            terminate(process)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("probe", type=Path)
    parser.add_argument("--backend", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="sst-test-") as scratch, contextlib.ExitStack() as stack:
        directory = Path(scratch)
        probe = str(args.probe.resolve())
        tcp = stack.enter_context(serve(TCPServer(("127.0.0.1", 0), TCP))).server_address[1]
        udp = stack.enter_context(serve(socketserver.ThreadingUDPServer(("127.0.0.1", 0), UDP))).server_address[1]
        addresses = ["127.0.0.1", str(tcp), str(udp)]
        # First isolate the macOS Network.framework UNIX connection and the codec.
        sock_path = str(directory / "s")
        # TMPDIR on macOS can be long. Resolve to a short temporary directory if needed.
        if len(os.fsencode(sock_path)) >= 100:
            directory = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="sst-test-", dir="/tmp")))
            sock_path = str(directory / "s")
        sock_proxy = UnixServer(sock_path, Socks)
        sock_proxy.allowed_tcp, sock_proxy.allowed_udp = tcp, udp
        with serve(sock_proxy):
            subprocess.run([probe, "socket", sock_path, *addresses], check=True, timeout=25)

        socks_port, gateway_port, jump_port = port(), port(), port()
        stack.enter_context(backend(args.backend, directory, socks_port, tcp, udp))
        identity, jump_identity = directory / "client key", directory / "jump key"
        user = pwd.getpwuid(os.getuid()).pw_name
        gateway = stack.enter_context(sshd(directory, "gateway", gateway_port, socks_port,
                                          identity, genkey(identity), user))
        jump = stack.enter_context(sshd(directory, "jump", jump_port, gateway_port, jump_identity,
                                       genkey(jump_identity), user))
        profile_file = directory / "profile.json"
        profile = {"id": str(uuid.uuid4()), "name": "integration", "gateways": [gateway],
                   "activeGateway": gateway["id"], "useJump": False, "jump": jump,
                   "socksPort": str(socks_port), "applications": ["net.example.test"]}

        def scenario(mode):
            profile_file.write_text(json.dumps(profile))
            subprocess.run([probe, mode, str(profile_file), *addresses], check=True, timeout=55)

        scenario("route")
        profile["useJump"] = True
        scenario("route")
        gateway["hostKey"], jump["hostKey"] = jump["hostKey"], gateway["hostKey"]
        scenario("reject")
        profile["useJump"] = False
        scenario("reject")


if __name__ == "__main__":
    main()
