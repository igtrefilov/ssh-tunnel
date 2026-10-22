#!/usr/bin/env python3
"""Exercise the LAN adapter without root, external servers, or firewall edits."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import os
from pathlib import Path
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest import mock


ROOT = Path(__file__).parents[2]


def load_source(name):
    path = ROOT / 'clients/linux/bin' / name
    loader = importlib.machinery.SourceFileLoader(name.replace('-', '_'), str(path))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


BRIDGE = load_source('ssh-tunnel-lan-bridge')
CONTROL = load_source('ssh-tunnel-lan')
read_exact = BRIDGE.HTTP.receive_exact


class Server(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


class Echo(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        while data := self.request.recv(65536):
            self.request.sendall(data)


class DNS(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        size = struct.unpack('!H', read_exact(self.request, 2))[0]
        packet = read_exact(self.request, size)
        transaction = b'XX' if packet[:2] == b'BA' else packet[:2]
        answer = (transaction + b'\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00'
                  + packet[12:] + b'\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc6\x33\x64\x0a')
        self.request.sendall(struct.pack('!H', len(answer)) + answer)


class SOCKS(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        if read_exact(self.request, 3) != b'\x05\x01\x00':
            return
        self.request.sendall(b'\x05\x00')
        version, command, reserved, kind = read_exact(self.request, 4)
        if (version, command, reserved) != (5, 1, 0):
            return
        if kind == 1:
            host = socket.inet_ntoa(read_exact(self.request, 4))
        elif kind == 3:
            host = read_exact(self.request, read_exact(self.request, 1)[0]).decode()
        else:
            return
        port = struct.unpack('!H', read_exact(self.request, 2))[0]
        self.server.requests.append((host, port))
        target = self.server.targets[(host, port)]
        with socket.create_connection(target, timeout=3) as upstream:
            self.request.sendall(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00')
            BRIDGE.HTTP.relay(self.request, upstream)


class LANAdapterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.echo = Server(('127.0.0.1', 0), Echo)
        cls.dns = Server(('127.0.0.1', 0), DNS)
        cls.socks = Server(('127.0.0.1', 0), SOCKS)
        cls.socks.requests = []
        cls.socks.targets = {('198.51.100.9', 443): cls.echo.server_address,
                             ('1.1.1.1', 53): cls.dns.server_address}
        cls.adapters = BRIDGE.make_servers('127.0.0.1', '127.0.0.1',
                                           cls.socks.server_address, '1.1.1.1', 0, 0)
        cls.servers = [cls.echo, cls.dns, cls.socks, *cls.adapters]
        for server in cls.servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        for server in reversed(cls.servers):
            server.shutdown()
            server.server_close()

    def test_transparent_stream_uses_existing_socks_connect(self):
        server = self.adapters[0]
        previous = server.config.destination
        server.config.destination = lambda _: ('198.51.100.9', 443)
        try:
            with socket.create_connection(server.server_address, timeout=3) as client:
                payload = bytes(range(256)) * 512
                client.sendall(payload)
                self.assertEqual(read_exact(client, len(payload)), payload)
                client.shutdown(socket.SHUT_WR)
                self.assertEqual(client.recv(1), b'')
            self.assertIn(('198.51.100.9', 443), self.socks.requests)
        finally:
            server.config.destination = previous

    def test_unredirected_connection_does_not_loop(self):
        before = len(self.socks.requests)
        with socket.create_connection(self.adapters[0].server_address, timeout=3) as client:
            self.assertEqual(client.recv(1), b'')
        self.assertEqual(len(self.socks.requests), before)

    def test_udp_dns_is_translated_to_tcp_through_socks(self):
        packet = CONTROL.dns_query()
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(3)
            client.sendto(packet, self.adapters[2].server_address)
            answer = client.recv(4096)
        self.assertEqual(answer[:2], packet[:2])
        self.assertEqual(answer[3] & 15, 0)
        self.assertEqual(answer[-4:], b'\xc6\x33\x64\x0a')
        self.assertIn(('1.1.1.1', 53), self.socks.requests)

    def test_tcp_dns_supports_repeated_queries(self):
        with socket.create_connection(self.adapters[1].server_address, timeout=3) as client:
            for transaction in (b'\x00\x01', b'\x00\x02'):
                packet = transaction + CONTROL.dns_query()[2:]
                client.sendall(struct.pack('!H', len(packet)) + packet)
                answer = read_exact(client, struct.unpack('!H', read_exact(client, 2))[0])
                self.assertEqual(answer[:2], transaction)
                self.assertEqual(answer[3] & 15, 0)

    def test_mismatched_dns_reply_becomes_servfail(self):
        packet = b'BA' + CONTROL.dns_query()[2:]
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(3)
            client.sendto(packet, self.adapters[2].server_address)
            answer = client.recv(4096)
        self.assertEqual(answer[:2], b'BA')
        self.assertEqual(answer[3] & 15, 2)

    def test_other_lan_source_cannot_use_dns_adapter(self):
        before = len(self.socks.requests)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.bind(('127.0.0.2', 0))
            client.settimeout(0.3)
            client.sendto(CONTROL.dns_query(), self.adapters[2].server_address)
            with self.assertRaises(socket.timeout):
                client.recv(4096)
        self.assertEqual(len(self.socks.requests), before)

    def test_short_or_response_dns_datagrams_are_ignored(self):
        before = len(self.socks.requests)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
            client.settimeout(0.3)
            client.sendto(b'bad', self.adapters[2].server_address)
            packet = bytearray(CONTROL.dns_query())
            packet[2] |= 0x80
            client.sendto(packet, self.adapters[2].server_address)
            with self.assertRaises(socket.timeout):
                client.recv(4096)
        self.assertEqual(len(self.socks.requests), before)

    def test_original_destination_decodes_linux_sockaddr(self):
        connection = mock.Mock()
        connection.getsockopt.return_value = struct.pack('H', socket.AF_INET) + struct.pack('!H', 443) + socket.inet_aton('198.51.100.9') + b'\0' * 8
        connection.getsockname.return_value = ('192.168.0.104', 12345)
        self.assertEqual(BRIDGE.original_destination(connection), ('198.51.100.9', 443))


@unittest.skipUnless(os.geteuid() == 0 and os.environ.get('SSH_TUNNEL_TEST_NETNS') == '1',
                     'optional kernel test: run as root with unshare --net')
class KernelRedirectTests(unittest.TestCase):
    """Exercise actual Linux REDIRECT/original-destination handling in isolation."""

    @classmethod
    def setUpClass(cls):
        if os.readlink('/proc/self/ns/net') == os.readlink('/proc/1/ns/net'):
            raise RuntimeError('kernel test requires a separate network namespace')
        subprocess.run(['ip', 'link', 'set', 'lo', 'up'], check=True)
        for address in ('198.51.100.9/32', '1.1.1.1/32'):
            subprocess.run(['ip', 'address', 'add', address, 'dev', 'lo'], check=True)
        LANAdapterTests.setUpClass.__func__(cls)
        cls.redirects = [
            ('198.51.100.9', 'tcp', 443, cls.adapters[0].server_address[1]),
            ('1.1.1.1', 'tcp', 53, cls.adapters[1].server_address[1]),
            ('1.1.1.1', 'udp', 53, cls.adapters[2].server_address[1]),
        ]
        for host, protocol, port, destination in cls.redirects:
            subprocess.run(['iptables', '-t', 'nat', '-A', 'OUTPUT', '-d', host,
                            '-p', protocol, '--dport', str(port), '-j', 'REDIRECT',
                            '--to-ports', str(destination)], check=True)

    @classmethod
    def tearDownClass(cls):
        LANAdapterTests.tearDownClass.__func__(cls)

    def test_real_tcp_and_dns_redirects(self):
        with socket.create_connection(('198.51.100.9', 443), timeout=3,
                                      source_address=('127.0.0.1', 0)) as client:
            payload = bytes(range(256)) * 512
            client.sendall(payload)
            self.assertEqual(read_exact(client, len(payload)), payload)
        packet = CONTROL.dns_query()
        for kind in (socket.SOCK_DGRAM, socket.SOCK_STREAM):
            with socket.socket(socket.AF_INET, kind) as client:
                client.bind(('127.0.0.1', 0))
                client.settimeout(3)
                client.connect(('1.1.1.1', 53))
                if kind == socket.SOCK_STREAM:
                    client.sendall(struct.pack('!H', len(packet)) + packet)
                    answer = read_exact(client, struct.unpack('!H', read_exact(client, 2))[0])
                else:
                    client.sendall(packet)
                    answer = client.recv(4096)
                self.assertEqual(answer[:2], packet[:2])
                self.assertEqual(answer[-4:], b'\xc6\x33\x64\x0a')


class LANControllerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        runtime = Path(self.temporary.name)
        for name, value in (('RUNTIME', runtime), ('STATE', runtime / 'state.json')):
            patch = mock.patch.object(CONTROL, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.state = dict(client='192.168.0.172', interface='wlp4s0', sysctls={
            'net.ipv4.conf.wlp4s0.forwarding': '0',
            'net.ipv4.conf.all.send_redirects': '1',
            'net.ipv4.conf.wlp4s0.send_redirects': '1',
        })

    @staticmethod
    def result(code=0, stdout='', stderr=''):
        return subprocess.CompletedProcess([], code, stdout, stderr)

    def test_firewall_only_redirects_selected_source_and_rejects_quic_first(self):
        rules, hooks = CONTROL.firewall_rules('192.168.0.172', 'wlp4s0')
        prerouting = next(hook for table, parent, hook in hooks if parent == 'PREROUTING')
        self.assertEqual(prerouting, ['-i', 'wlp4s0', '-s', '192.168.0.172', '-j', 'STLAN_NAT'])
        forwarding = [rule for table, rule in rules if rule[1] == 'STLAN_FWD']
        self.assertIn('--dport', forwarding[0])
        self.assertIn('443', forwarding[0])
        self.assertIn('REJECT', forwarding[0])
        self.assertIn('ACCEPT', forwarding[1])
        for rule in forwarding:
            self.assertIn('192.168.0.172', rule)

    def test_client_requiring_another_router_is_rejected(self):
        with mock.patch.object(CONTROL, 'run', return_value=self.result(stdout='[{"dev":"wlp4s0","gateway":"192.168.0.1"}]')):
            with self.assertRaisesRegex(ValueError, 'directly connected'):
                CONTROL.network_details('10.2.3.4', None)

    def test_profile_must_own_socks_listener(self):
        owner = SimpleNamespace(pw_name='desktop', pw_uid=1000)
        with mock.patch.object(CONTROL, 'run', side_effect=[self.result(stdout='123\n'), self.result(stdout='users:(("ssh",pid=456,fd=5))')]):
            with self.assertRaisesRegex(RuntimeError, 'not owned'):
                CONTROL.check_service(owner, 'test', 10808)

    def test_startup_failure_removes_own_rules_and_restores_settings(self):
        calls = []
        chains = set()

        def ipt(table, operation, *args, **kwargs):
            calls.append((table, operation, args))
            if operation == '-S':
                return self.result(0 if (table, args[0]) in chains else 1)
            if operation == '-N':
                chains.add((table, args[0]))
            if operation == '-X':
                chains.remove((table, args[0]))
            return self.result()

        def run(*command, **kwargs):
            if command[0] == 'systemd-run':
                raise RuntimeError('simulated service startup failure')
            if command[:2] == ('sysctl', '-n'):
                return self.result(stdout=self.state['sysctls'][command[-1]])
            if command[0:2] == ('systemctl', 'show'):
                return self.result(stdout='not-found')
            return self.result()

        args = SimpleNamespace(client='192.168.0.172', interface=None, profile='test', resolver='1.1.1.1')
        owner = SimpleNamespace(pw_name='desktop')
        with mock.patch.object(CONTROL, 'network_details', return_value=('wlp4s0', '192.168.0.104', 24)), \
             mock.patch.object(CONTROL, 'check_service'), mock.patch.object(CONTROL, 'check_proxy'), \
             mock.patch.object(CONTROL, 'ipt', side_effect=ipt), \
             mock.patch.object(CONTROL, 'run', side_effect=run) as runner:
            with self.assertRaisesRegex(RuntimeError, 'simulated service'):
                CONTROL.start(args, owner, '127.0.0.1', 10808)
        self.assertFalse(CONTROL.STATE.exists())
        self.assertFalse(chains)
        for table, operation, arguments in calls:
            if operation in ('-F', '-X'):
                self.assertTrue(arguments[0].startswith('STLAN_'))
        for key, value in self.state['sysctls'].items():
            self.assertIn(mock.call('sysctl', '-q', '-w', f'{key}={value}', check=False), runner.call_args_list)
        self.assertNotIn('net.ipv4.ip_forward', str(runner.call_args_list))

    def test_cleanup_failure_retains_state_for_retry(self):
        CONTROL.save_state(self.state)
        def ipt(table, operation, *args, **kwargs):
            return self.result(1, stderr='busy') if operation == '-D' else self.result()
        with mock.patch.object(CONTROL, 'ipt', side_effect=ipt), \
             mock.patch.object(CONTROL, 'run', return_value=self.result(stdout='not-found')):
            with self.assertRaisesRegex(RuntimeError, 'state retained'):
                CONTROL.cleanup(self.state)
        self.assertTrue(CONTROL.STATE.exists())

    def test_existing_chain_is_not_overwritten(self):
        args = SimpleNamespace(client='192.168.0.172', interface=None)
        with mock.patch.object(CONTROL, 'network_details', return_value=('wlp4s0', '192.168.0.104', 24)), \
             mock.patch.object(CONTROL, 'ipt', return_value=self.result()) as ipt:
            with self.assertRaisesRegex(RuntimeError, 'refusing to overwrite'):
                CONTROL.start(args, SimpleNamespace(), '127.0.0.1', 10808)
        self.assertEqual(ipt.call_count, 1)
        self.assertEqual(ipt.call_args.args[1], '-S')
        self.assertFalse(CONTROL.STATE.exists())


if __name__ == '__main__':
    unittest.main()
