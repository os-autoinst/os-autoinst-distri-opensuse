# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""Fixture that sets up a TLS enabled vsftpd and removes it again.

The runner treats a pytest <error> as passed, so the fixture never raises:
it records the first problem in Server.error and every test calls
Server.require(), which turns the problem into a real test failure.
"""

import os
import pwd
import shutil
import tempfile

import pytest

import vsftpd_common as vc

SOURCE_CONF = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                           "vsftpd.conf")
ENV_NO_SSL_REUSE = "VSFTPD_REQUIRE_SSL_REUSE_NO"


class Server(object):
    def __init__(self):
        self.error = None
        self.workdir = None

    def require(self):
        if self.error:
            pytest.fail("vsftpd setup failed: %s" % self.error, pytrace=False)


def _check_preconditions():
    missing = [c for c in vc.REQUIRED_COMMANDS if shutil.which(c) is None]
    if missing:
        raise RuntimeError("missing commands: %s" % " ".join(missing))
    if os.path.exists(vc.HOME):
        raise RuntimeError("%s exists, refusing to touch it" % vc.HOME)
    if vc.run(["id", vc.USER], timeout=10).returncode == 0:
        raise RuntimeError("user %s exists, refusing to touch it" % vc.USER)
    active = vc.run(["systemctl", "is-active", "vsftpd"], timeout=10)
    if active.stdout.strip() == "active":
        raise RuntimeError("vsftpd is already running, refusing to alter it")


def _make_certificate(undo):
    created = not os.path.isdir(vc.CERT_DIR)
    os.makedirs(vc.CERT_DIR, exist_ok=True)

    def remove():
        for path in (vc.KEY_FILE, vc.CERT_FILE, vc.PEM_FILE):
            if os.path.exists(path):
                os.remove(path)
        if created:
            os.rmdir(vc.CERT_DIR)
    undo.append(remove)

    result = vc.run(["openssl", "req", "-x509", "-nodes", "-days", "365",
                     "-newkey", "rsa:2048", "-keyout", vc.KEY_FILE,
                     "-out", vc.CERT_FILE, "-subj", vc.CERT_SUBJECT],
                    timeout=120)
    if result.returncode != 0:
        raise RuntimeError("openssl req failed:\n%s" % result.stdout)
    with open(vc.KEY_FILE, "rb") as key, open(vc.CERT_FILE, "rb") as cert:
        pem = key.read() + cert.read()
    with open(vc.PEM_FILE, "wb") as handle:
        handle.write(pem)
    os.chmod(vc.KEY_FILE, 0o600)
    os.chmod(vc.PEM_FILE, 0o600)


def _install_config(workdir, undo):
    backup = os.path.join(workdir, "vsftpd.conf.orig")
    had_config = os.path.exists(vc.VSFTPD_CONF)
    if had_config:
        shutil.copy2(vc.VSFTPD_CONF, backup)

    def restore():
        if had_config:
            shutil.copy2(backup, vc.VSFTPD_CONF)
        elif os.path.exists(vc.VSFTPD_CONF):
            os.remove(vc.VSFTPD_CONF)
    undo.append(restore)

    shutil.copy(SOURCE_CONF, vc.VSFTPD_CONF)
    if os.environ.get(ENV_NO_SSL_REUSE) == "1":
        vc.set_option(vc.VSFTPD_CONF, "require_ssl_reuse", "NO")


def _allow_ftpd_selinux(undo):
    if not vc.selinux_enabled():
        return
    if vc.run(["getsebool", "ftpd_full_access"], timeout=10).returncode != 0:
        return
    original = vc.selinux_bool("ftpd_full_access")
    result = vc.run(["setsebool", "ftpd_full_access", "on"], timeout=60)
    if result.returncode != 0:
        raise RuntimeError("setsebool failed:\n%s" % result.stdout)
    undo.append(lambda: vc.run(["setsebool", "ftpd_full_access", original],
                               timeout=60))


def _create_user(undo):
    users_dir_created = not os.path.isdir(vc.FTP_USERS)
    os.makedirs(vc.FTP_USERS, exist_ok=True)

    def remove_user():
        vc.run(["userdel", vc.USER], timeout=30)
        shutil.rmtree(vc.HOME, ignore_errors=True)
        if users_dir_created:
            try:
                os.rmdir(vc.FTP_USERS)
            except OSError:
                pass
    undo.append(remove_user)

    result = vc.run(["useradd", "-d", vc.HOME, "-s", "/bin/bash", vc.USER],
                    timeout=30)
    if result.returncode != 0:
        raise RuntimeError("useradd failed:\n%s" % result.stdout)
    result = vc.run(["chpasswd"], timeout=30,
                    input_text="%s:%s\n" % (vc.USER, vc.PASSWORD))
    if result.returncode != 0:
        raise RuntimeError("chpasswd failed:\n%s" % result.stdout)

    info = pwd.getpwnam(vc.USER)
    for path in (vc.HOME, vc.SERVED, vc.RECEIVED):
        os.makedirs(path, exist_ok=True)
        os.chown(path, info.pw_uid, info.pw_gid)
    served_file = os.path.join(vc.SERVED, "f1.txt")
    with open(served_file, "w") as handle:
        handle.write("SUSE Testing\n")
    os.chown(served_file, info.pw_uid, info.pw_gid)

    if vc.selinux_enabled():
        result = vc.run(["restorecon", "-R", vc.FTP_USERS], timeout=60)
        if result.returncode != 0:
            raise RuntimeError("restorecon failed:\n%s" % result.stdout)


def _start_service(undo):
    undo.append(lambda: vc.run(["systemctl", "stop", "vsftpd"], timeout=60))
    result = vc.run(["systemctl", "start", "vsftpd"], timeout=60)
    if result.returncode != 0:
        raise RuntimeError("systemctl start vsftpd failed:\n%s" % result.stdout)
    active = vc.run(["systemctl", "is-active", "vsftpd"], timeout=10)
    if active.stdout.strip() != "active":
        raise RuntimeError("vsftpd is not active: %s" % active.stdout.strip())
    if not vc.wait_listening():
        raise RuntimeError("vsftpd does not listen on port 21")


@pytest.fixture(scope="session")
def server():
    srv = Server()
    undo = []
    try:
        _check_preconditions()
        srv.workdir = tempfile.mkdtemp(prefix="testVsftpdTLS-")
        undo.append(lambda: shutil.rmtree(srv.workdir, ignore_errors=True))
        _make_certificate(undo)
        _install_config(srv.workdir, undo)
        _allow_ftpd_selinux(undo)
        _create_user(undo)
        _start_service(undo)
    except Exception as exc:  # reported by the tests, see the module docstring
        srv.error = "%s: %s" % (type(exc).__name__, exc)
    yield srv
    for step in reversed(undo):
        try:
            step()
        except Exception:
            pass
