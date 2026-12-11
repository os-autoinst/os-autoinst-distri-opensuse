"""Unit tests for the parsers, with real command output from fixtures.json.

The tests need no root, no crypto tools and no FIPS mode:

    python3 -m pytest parsers_test.py
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import collect  # noqa: E402

with open(os.path.join(HERE, "fixtures.json"), encoding="utf-8") as _f:
    FIXTURES = json.load(_f)


def fixture(key):
    """Return the output of one command as text."""
    return "\n".join(FIXTURES[key]) + "\n"


FIPS_PROVIDERS = {
    "base": {"name": "OpenSSL Base Provider", "status": "active"},
    "default": {"name": "OpenSSL Default Provider", "status": "active"},
    "fips": {"name": "SUSE Linux Enterprise - OpenSSL FIPS Provider", "status": "active"},
}


def test_parse_providers_fips_off():
    assert collect.parse_providers(fixture("openssl list -providers | TW, FIPS off")) == {
        "default": {"name": "OpenSSL Default Provider", "status": "active"}}


def test_parse_providers_fips_kernel():
    assert collect.parse_providers(fixture("openssl list -providers | Leap 16.0, FIPS kernel")) == FIPS_PROVIDERS


def test_parse_providers_verbose():
    # -verbose repeats name, version and status as parameter types, six spaces deep
    assert collect.parse_providers(fixture("openssl list -providers -verbose | TW, FIPS env")) == FIPS_PROVIDERS


def test_parse_providers_edge_cases():
    # Trailing blank, empty value, repeated key, and a line that ends the provider
    text = ("Providers:\n  default \n    name: \n    status: inactive\n    status: active\n"
            "WARNING: unexpected line\n    name: not a property of default\n")
    assert collect.parse_providers(text) == {"default": {"name": "", "status": "inactive"}}
