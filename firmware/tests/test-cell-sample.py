"""Synthetic rtnetlink dumps, local CLI responses and sysfs data only."""
from pathlib import Path
import runpy
import socket
import struct
import subprocess
import unittest
from unittest.mock import patch, MagicMock

SCRIPT = Path(__file__).resolve().parents[1] / 'etc/f50pro-local/files/opt/mu300/bin/f50pro-cell-sample'
sample = runpy.run_path(str(SCRIPT))['sample']
CELL = b'223.5.5.5 dev sipa_eth0 src 192.0.2.1\n    cache\n'
RELAY = b'223.5.5.5 via 192.0.2.2 dev phy0-sta0\n'
FAILED = {'ok': False}


def align(data):
    return data + bytes(-len(data) % 4)


def attr(kind, data):
    return align(struct.pack('=HH', len(data) + 4, kind) + data)


def message(body=b'', kind=36, seq=1, flags=2):
    return align(struct.pack('=IHHII', 16 + len(body), kind, flags, seq, 99) + body)


QUEUE = attr(7 | 0x8000, attr(3, struct.pack('=5I', 21, 9999, 0xf0000001, 17, 19)))
LEGACY = attr(3, struct.pack('=Q7I', 888, 90, 45, 4, 6, 7, 23, 810))
DONE = message(bytes(4), kind=3)


def qdisc(index=7, parent=0xffffffff, kind=b'pfifo_fast', stats=QUEUE):
    data = struct.pack('=BBHiIII', 0, 0, 0, index, 0, parent, 0)
    return message(data + attr(1, kind + b'\0') + stats)


class SampleTests(unittest.TestCase):
    def setup_mock(self, *args, **kwargs):
        mock = patch(*args, **kwargs)
        self.addCleanup(mock.stop)
        return mock.start()

    def setUp(self):
        self.setup_mock('socket.AF_NETLINK', 16, create=True)
        self.index = self.setup_mock('socket.if_nametoindex', return_value=7)
        self.new_socket = self.setup_mock('socket.socket')
        self.sock = self.new_socket.return_value.__enter__.return_value
        self.run = self.setup_mock('subprocess.run', return_value=MagicMock(stdout=CELL))
        self.files = {
            '/sys/class/net/sipa_eth0/statistics/tx_packets': '4294967300\n',
            '/sys/class/net/sipa_eth0/statistics/rx_packets': '55\n',
            '/sys/kernel/debug/sipa_eth/sipa_eth0/stats': 'rx_errors=0\nflowctl=true\n',
        }
        self.setup_mock('pathlib.Path.read_text', autospec=True,
                        side_effect=lambda p: self.files[str(p)])
        self.dump(qdisc(), DONE)

    def dump(self, *rows):
        self.sock.recvfrom.side_effect = [(row, (0, 0)) for row in rows] + [socket.timeout()]

    def test_filtered_dump_and_output(self):
        self.dump(qdisc(index=4) + qdisc(parent=1), qdisc(stats=LEGACY + QUEUE),
                  qdisc(index=2, kind=b'mq') + DONE)
        self.assertEqual(sample(['sipa_eth0']), dict(ok=True, dev='sipa_eth0', ifindex=7,
                         primary=True, tx=4294967300, rx=55, drops=0xf0000001, qlen=21, flow=True))
        self.new_socket.assert_called_once_with(16, socket.SOCK_RAW, 0)
        raw, = self.sock.send.call_args.args
        self.assertEqual(struct.unpack('=IHHIIBBHiIII', raw),
                         (36, 38, 0x301, 1, 0, 0, 0, 0, 7, 0, 0, 0))
        self.assertEqual(self.run.call_count, 2)
        for call in self.run.call_args_list:
            self.assertEqual(call.args, (['ip', '-4', 'route', 'get', '223.5.5.5'],))
            self.assertLess(call.kwargs['timeout'], 1)

    def test_legacy_and_standby(self):
        self.run.return_value.stdout = RELAY
        self.files['/sys/kernel/debug/sipa_eth/sipa_eth0/stats'] = 'flowctl=false'
        self.dump(qdisc(stats=LEGACY), DONE)
        data = sample(['sipa_eth0'])
        self.assertEqual((data['drops'], data['qlen']), (45, 23))
        self.assertIs(data['flow'], False)
        self.assertIs(data['primary'], False)

    def test_unknown_queue_never_looks_empty(self):
        for parts in [(DONE,), (qdisc(index=4), DONE), (qdisc(kind=b'mq'), DONE),
                      (qdisc(parent=123), DONE), (qdisc(), qdisc(), DONE),
                      (qdisc(stats=b''), DONE), (qdisc(),), (qdisc(), message(kind=2)),
                      (qdisc(), message(kind=3, flags=18)), (qdisc(), message(kind=3, seq=2)),
                      (qdisc(), message(struct.pack('=i', -1), kind=3)),
                      (qdisc(stats=attr(7, attr(3, bytes(8)))), DONE),
                      (qdisc(stats=attr(3, bytes(8))), DONE),
                      (qdisc(stats=bytes(4)), DONE), (qdisc()[:28], DONE)]:
            self.dump(*parts)
            data = sample(['sipa_eth0'])
            self.assertIsNone(data['drops'])
            self.assertIsNone(data['qlen'])

    def test_missing_diagnostics(self):
        self.new_socket.side_effect = PermissionError()
        self.files['/sys/kernel/debug/sipa_eth/sipa_eth0/stats'] = 'flowctl=unknown'
        data = sample(['sipa_eth0'])
        self.assertIsNone(data['drops'])
        self.assertIsNone(data['flow'])
        self.assertEqual(data['tx'], 4294967300)

    def test_identity_changes(self):
        self.index.side_effect = [7, 8]
        self.assertEqual(sample(['sipa_eth0']), FAILED)
        self.index.side_effect = None
        self.run.side_effect = [MagicMock(stdout=CELL), MagicMock(stdout=RELAY)]
        self.dump(qdisc(), DONE)
        self.assertEqual(sample(['sipa_eth0']), FAILED)

    def test_invalid_route(self):
        for item in [MagicMock(stdout=b''), MagicMock(stdout=b'error'),
                     MagicMock(stdout=b'unreachable 223.5.5.5 dev sipa_eth0'),
                     MagicMock(stdout=b'223.5.5.5 dev'), subprocess.TimeoutExpired('ip', 1),
                     subprocess.CalledProcessError(1, 'ip')]:
            self.run.side_effect = [item]
            self.assertEqual(sample(['sipa_eth0']), FAILED)
        self.new_socket.assert_not_called()

    def test_invalid_device_and_counters(self):
        for args in [[], ['sipa_eth0', 'x'], ['sipa_eth'], ['sipa_eth0/../x'], ['wwan']]:
            self.assertEqual(sample(args), FAILED)
        self.index.assert_not_called()
        self.files['/sys/class/net/sipa_eth0/statistics/tx_packets'] = 'n/a'
        self.assertEqual(sample(['sipa_eth0']), FAILED)


if __name__ == '__main__':
    unittest.main()
