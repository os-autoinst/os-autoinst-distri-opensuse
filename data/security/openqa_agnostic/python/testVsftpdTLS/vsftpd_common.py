# SUSE's openQA tests
#
# Copyright SUSE LLC
# SPDX-License-Identifier: FSFAP
"""Constants and helpers shared by the vsftpd TLS agnostic tests.

Python 3.6 compatible: SLE 15 ships it as python3.
"""

import hashlib
import os
import re
import shutil
import subprocess
import time

USER = "ftpuser"
PASSWORD = "susetesting"
FTP_USERS = "/srv/ftp/users"
HOME = os.path.join(FTP_USERS, USER)
SERVED = os.path.join(HOME, "served")
RECEIVED = os.path.join(HOME, "received")
CERT_DIR = "/etc/vsftpd"
KEY_FILE = os.path.join(CERT_DIR, "vsftpd.key")
CERT_FILE = os.path.join(CERT_DIR, "vsftpd.cert")
PEM_FILE = os.path.join(CERT_DIR, "vsftpd.pem")
VSFTPD_CONF = "/etc/vsftpd.conf"
CERT_SUBJECT = ("/C=DE/ST=Nuremberg/L=Nuremberg/O=SUSE/OU=QA/CN=QE Security"
                "/emailAddress=empty@suse.com")

# Commands the artifact calls; the openQA wrapper installs their packages.
REQUIRED_COMMANDS = ("vsftpd", "lftp", "curl", "openssl", "ss", "runuser",
                     "useradd", "userdel", "chpasswd", "systemctl")


def run(cmd, timeout=90, user=None, input_text=None):
    """Run a command, return CompletedProcess with stderr merged into stdout.

    stdin is closed unless input_text is given, so an interactive client
    such as lftp reads EOF instead of waiting for commands.
    """
    if user:
        cmd = ["runuser", "-u", user, "--"] + list(cmd)
    kwargs = {}
    if input_text is None:
        kwargs["stdin"] = subprocess.DEVNULL
    else:
        kwargs["input"] = input_text
    return subprocess.run(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        universal_newlines=True, timeout=timeout, **kwargs)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        digest.update(handle.read())
    return digest.hexdigest()


def wait_listening(port=21, tries=30, delay=1):
    """Wait until something listens on the TCP port."""
    for _ in range(tries):
        result = run(["ss", "-Hltn", "sport = :%d" % port], timeout=10)
        if result.returncode == 0 and "LISTEN" in result.stdout:
            return True
        time.sleep(delay)
    return False


def set_option(path, key, value):
    """Set key=value in a vsftpd style config file, appending if missing."""
    with open(path) as handle:
        text = handle.read()
    line = "%s=%s" % (key, value)
    pattern = re.compile(r"^%s=.*$" % re.escape(key), re.MULTILINE)
    if pattern.search(text):
        text = pattern.sub(line, text)
    else:
        text = text.rstrip("\n") + "\n" + line + "\n"
    with open(path, "w") as handle:
        handle.write(text)


def restart_vsftpd():
    """Restart vsftpd and wait for the control port."""
    result = run(["systemctl", "restart", "vsftpd"], timeout=60)
    assert result.returncode == 0, result.stdout
    assert wait_listening(), "vsftpd does not listen on port 21"


def selinux_enabled():
    if shutil.which("getenforce") is None:
        return False
    result = run(["getenforce"], timeout=10)
    return result.returncode == 0 and result.stdout.strip() in (
        "Enforcing", "Permissive")


def selinux_bool(name):
    """Return the current value of an SELinux boolean as 'on' or 'off'."""
    result = run(["getsebool", name], timeout=10)
    assert result.returncode == 0, result.stdout
    return result.stdout.split()[-1]
