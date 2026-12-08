# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""Functional tests for the libnbd Python bindings (python3-libnbd).

The tests use a local qemu-nbd server on a UNIX socket and a sparse qcow2
image. They need only the Python standard library, qemu-img (qemu-img and
qemu-nbd commands) and the libnbd binding of the interpreter, so they run
on any Python 3.6+ without a test framework:

    python3 test_python_libnbd.py

The results are printed as TAP lines without numbers, runtest numbers them.
With --tap the exit code is 0 when the tests ran, so failures are reported
only in the TAP output; without it the exit code is 1 on any failure.
"""

import errno
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

import nbd

SIZE = 64 * 1024 * 1024
BLOCK = 64 * 1024
DATA = b'\xaa' * BLOCK


class Server(object):
    """Persistent qemu-nbd server that exports image on a UNIX socket."""

    def __init__(self, image, sock, read_only=False):
        self.sock = sock
        if os.path.exists(sock):
            os.unlink(sock)
        cmd = ['qemu-nbd', '--persistent', '--discard=unmap', '-f', 'qcow2', '-k', sock]
        if read_only:
            cmd.append('--read-only')
        self.proc = subprocess.Popen(cmd + [image])
        for _ in range(100):
            if os.path.exists(sock):
                return
            if self.proc.poll() is not None:
                break
            time.sleep(0.1)
        self.stop()
        raise RuntimeError('qemu-nbd did not create ' + sock)

    def connect(self, meta=False):
        h = nbd.NBD()
        if meta:
            h.add_meta_context('base:allocation')
        h.connect_unix(self.sock)
        return h

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            self.proc.wait()


def allocation(h, offset):
    """Return the base:allocation flags of the extent at offset."""
    flags = []

    def extent(metacontext, off, entries, err):
        if metacontext == 'base:allocation' and not flags:
            flags.append(entries[1])
        return 0

    h.block_status(BLOCK, offset, extent)
    return flags[0]


class TestLibnbd(unittest.TestCase):

    def setUp(self):
        self.workdir = tempfile.mkdtemp(prefix='libnbd-')
        self.image = os.path.join(self.workdir, 'disk.qcow2')
        self.sock = os.path.join(self.workdir, 'nbd.sock')
        subprocess.check_call(['qemu-img', 'create', '-q', '-f', 'qcow2', self.image, str(SIZE)])
        self.servers = []

    def tearDown(self):
        for srv in self.servers:
            srv.stop()
        shutil.rmtree(self.workdir, ignore_errors=True)

    def start_server(self, read_only=False):
        srv = Server(self.image, self.sock, read_only)
        self.servers.append(srv)
        return srv

    def assertNbdError(self, errnum, func, *args):
        with self.assertRaises(nbd.Error) as ctx:
            func(*args)
        if errnum is not None:
            self.assertEqual(ctx.exception.errnum, errnum, str(ctx.exception))

    def test_01_import_nbd(self):
        version = nbd.NBD().get_version()
        diag('libnbd %s, module %s' % (version, nbd.__file__))
        self.assertTrue(version)

    def test_02_connect_and_get_size(self):
        h = self.start_server().connect()
        self.assertEqual(h.get_size(), SIZE)
        self.assertFalse(h.is_read_only())
        h.shutdown()

    def test_03_pwrite_pread_flush(self):
        h = self.start_server().connect()
        h.pwrite(DATA, 0)
        self.assertEqual(h.pread(BLOCK, 0), DATA)
        self.assertTrue(h.can_flush())
        h.flush()
        h.shutdown()

    def test_04_data_persists_after_reconnect(self):
        srv = self.start_server()
        h = srv.connect()
        h.pwrite(DATA, 0)
        h.flush()
        h.shutdown()
        srv.stop()

        h = self.start_server().connect()
        self.assertEqual(h.pread(BLOCK, 0), DATA)
        h.shutdown()

    def test_05_read_only_export_rejects_writes(self):
        srv = self.start_server()
        h = srv.connect()
        h.pwrite(DATA, 0)
        h.shutdown()
        srv.stop()

        h = self.start_server(read_only=True).connect()
        self.assertTrue(h.is_read_only())
        self.assertNbdError(errno.EPERM, h.pwrite, DATA, 0)
        self.assertEqual(h.pread(BLOCK, 0), DATA)
        h.shutdown()

    def test_06_block_status_on_sparse_image(self):
        h = self.start_server().connect(meta=True)
        self.assertTrue(h.can_meta_context('base:allocation'))
        h.pwrite(DATA, 0)
        self.assertTrue(allocation(h, SIZE // 2) & nbd.STATE_HOLE, 'unwritten area is not a hole')
        self.assertTrue(allocation(h, SIZE // 2) & nbd.STATE_ZERO, 'unwritten area does not read as zero')
        self.assertFalse(allocation(h, 0) & nbd.STATE_HOLE, 'written area is a hole')
        h.shutdown()

    def test_07_zero_and_trim(self):
        h = self.start_server().connect(meta=True)
        self.assertTrue(h.can_zero())
        self.assertTrue(h.can_trim())
        h.pwrite(DATA * 2, 0)

        h.zero(BLOCK, 0)
        self.assertEqual(h.pread(BLOCK, 0), b'\0' * BLOCK)
        self.assertTrue(allocation(h, 0) & nbd.STATE_ZERO, 'zeroed area does not read as zero')

        h.trim(BLOCK, BLOCK)
        h.flush()
        self.assertTrue(allocation(h, BLOCK) & nbd.STATE_HOLE, 'trimmed area is not a hole')
        h.shutdown()

    def test_08_errors_raise_nbd_error(self):
        h = self.start_server().connect()
        self.assertNbdError(errno.EINVAL, h.pread, BLOCK, SIZE)
        h.shutdown()

        missing = os.path.join(self.workdir, 'missing.sock')
        self.assertNbdError(errno.ENOENT, nbd.NBD().connect_unix, missing)

    def test_09_shutdown_cleans_up(self):
        srv = self.start_server()
        h = srv.connect()
        h.shutdown()
        self.assertTrue(h.aio_is_closed())
        self.assertNbdError(None, h.pread, BLOCK, 0)
        srv.stop()
        self.assertFalse(os.path.exists(srv.sock), 'qemu-nbd did not remove the socket')


def diag(text):
    for line in str(text).splitlines():
        sys.stdout.write('# %s\n' % line)
    sys.stdout.flush()


class TapResult(unittest.TestResult):
    """Print one TAP line per test, prefixed with the interpreter name."""

    def __init__(self, label):
        super(TapResult, self).__init__()
        self.label = label

    def tap(self, ok, test, directive=''):
        sys.stdout.write('%s - %s: %s%s\n' % ('ok' if ok else 'not ok', self.label, test._testMethodName, directive))
        sys.stdout.flush()

    def addSuccess(self, test):
        super(TapResult, self).addSuccess(test)
        self.tap(True, test)

    def addFailure(self, test, err):
        super(TapResult, self).addFailure(test, err)
        self.tap(False, test)
        diag(self.failures[-1][1])

    def addError(self, test, err):
        super(TapResult, self).addError(test, err)
        self.tap(False, test)
        diag(self.errors[-1][1])

    def addSkip(self, test, reason):
        super(TapResult, self).addSkip(test, reason)
        self.tap(True, test, ' # SKIP %s' % reason)


def main():
    label = 'python%d.%d' % sys.version_info[:2]
    result = TapResult(label)
    unittest.defaultTestLoader.loadTestsFromTestCase(TestLibnbd).run(result)
    if '--tap' in sys.argv[1:]:
        return 0
    return 0 if result.wasSuccessful() else 1


if __name__ == '__main__':
    sys.exit(main())
