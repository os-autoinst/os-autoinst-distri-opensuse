#!/bin/bash
XFSTESTS_DIR='/opt/xfstests'
PROG="$XFSTESTS_DIR/check"
SCRIPT_DIR=$(realpath $(dirname "$0"))
OPTIONS=$2
FSTYPE=''

# empty OPTIONS if it's not nfs or overlay, and store info to FSTYPE
case "$OPTIONS" in
    "-nfs")
        FSTYPE="nfs"
        ;;
    "-overlay")
        FSTYPE="overlay"
        ;;
    *)
        FSTYPE=$OPTIONS
        OPTIONS=""
        ;;
esac

INJECT_LINE=$3
INJECT_CODE=$4

function usage()
{
    echo "Usage: $0 TEST [OPTIONS for ./check] [INJECT_LINE(for debug)] [INJECT_CODE(for debug)]"
}

function unset_vars()
{
    unset TEST_DEV
    unset TEST_DIR
    unset SCRATCH_MNT
    unset SCRATCH_DEV_POOL
    unset SCRATCH_DEV
}

# Parse the output of "check"
# 1 - Test item
# 2 - Output to be parsed
function parse_result()
{
    # Is it skipped?
    echo "$2" | grep -i "Not run: $1" &> /dev/null
    if [[ $? -eq 0 ]]; then
        return 22
    fi
    # Is it failed?
    echo "$2" | grep -i "Failures: $1" &> /dev/null
    if [[ $? -eq 0 ]]; then
        return 1
    fi
    # Is it passed?
    echo "$2" | grep -i "Passed all 1 tests" &> /dev/null
    if [[ $? -eq 0 ]]; then
        return 0
    fi
    # Internal error
    return 11
}

# Inject code or set xtrace into subtests, could use in debugging
# 1 - Subtests to inject
# 2 - Line to inject
# 3 - Inject code, or else set as 'xtrace' to inject 'set -x' after
# inject line, and redirect debug info to /opt/log/xxx_xtrace.log
function inject_code()
{
    if [ "$3" != "xtrace" ]; then
        echo "DEBUG Mode: inject code ($3) into $1 line $2. Beware the output may not match after inject."
        sed -i "$2i$3" $XFSTESTS_DIR/tests/$1
    else
        echo "DEBUG Mode: inject 'set -x' into $1 after line $2. debug info will redirect to "$1_xtrace.log"."
        sed -i "$2iexec 42>/opt/log/$1_xtrace.log\nexport BASH_XTRACEFD=42\nset -x" $XFSTESTS_DIR/tests/$1
    fi
}

# Cleanup for dirty log
function smart_clean() {
    local test_name=$1
    echo "[Wrapper] Starting cleanup for $test_name..."
    sync
    [ -b "$TEST_DEV" ] && blockdev --flushbufs "$TEST_DEV" 2>/dev/null
    if [[ "$FSTYPE" != "nfs" && "$FSTYPE" != "overlay" ]]; then
        [ -b "$SCRATCH_DEV" ] && umount -l "$SCRATCH_DEV" 2>/dev/null
    fi
}

# Check for cmdline arguments
if [ "$#" -lt 1 ]; then
    usage
    exit 255
fi
# Exit if xfstests not installed
if [[ ! -x "$PROG" ]]; then
    echo "[FAIL] xfstests not installed to /opt"
    exit 255
fi

# Fix hostname problem
grep -P "127\.0\.0\.1.*?$(hostname)" /etc/hosts &> /dev/null
if [[ $? -ne 0 ]]; then
    sed -i -e "s/127\\.0\\.0\\.1.*/& $(hostname)/g" /etc/hosts
fi
grep -P "::1.*?$(hostname)" /etc/hosts &> /dev/null
if [[ $? -ne 0 ]]; then
    sed -i -e "s/::1.*/& $(hostname)/g" /etc/hosts
fi

# Load xfstests settings from local.config
if [[ -f "$XFSTESTS_DIR/local.config" ]]; then
    unset_vars
    source "$XFSTESTS_DIR/local.config"
fi

smart_clean "$1"

pushd "$XFSTESTS_DIR" &> /dev/null

if [ -n "$INJECT_CODE" ]; then
    inject_code "$1" $INJECT_LINE "$INJECT_CODE"
fi

# Run test
log_file="/tmp/xfstests-$(echo "$1" | tr '/' '_').tmp"
./$(basename "$PROG") -d "$OPTIONS" "$1" | tee "$log_file"
output=$(cat "$log_file")
rm -f $log_file

parse_result "$1" "$output"
ret=$?

popd &> /dev/null
exit $ret
