# Shared helpers for openQA-agnostic tests.
#
# Each package keeps one thin artifact and one thin module:
#   data/<domain>/openqa_agnostic/<lang>/<Name>/runtest
#   tests/<domain>/oqa_agnostic/<Name>.pm
# The per-package files only install the package and call these helpers, so a
# change to the contract is made here once instead of in every package. To run
# one test standalone from a git checkout, copy this file and pass2tap.awk to
# ../lib/ relative to the test directory (openQA downloads both there).
# Helper function to handle common command-line arguments for test scripts.
#
# Arguments:
#   $1: The name of the script itself (usually "$0")
#   $@: The arguments passed to the script
#
# Usage:
#   source ../lib/helper.sh
#   TEST_FILES=(file1.py file2.conf)   # may be empty
#   handle_args "$0" "$@"

handle_args() {
    local script_path="$1"
    shift
    local script_name=$(basename "$script_path")

    # TEST_FILES must be declared, but an empty array is allowed for tests
    # that ship only the runner. declare -p works for an empty array, where
    # the ${VAR+x} expansion does not.
    if ! declare -p TEST_FILES > /dev/null 2>&1; then
        echo "Error: TEST_FILES array must be defined in $script_name" >&2
        exit 1
    fi

    # Iterate over all arguments
    for arg in "$@"; do
        # Check for a help flag (-h or --help)
        if [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
            echo "Usage: $script_name [OPTION]"
            echo "Run the tests associated with this script."
            echo ""
            echo "Options:"
            echo "  -h, --help      Show this help message and exit"
            echo "  -m, --metadata  Output test metadata (YAML) and exit"
            echo "  -f, --files     List dependent files to download and exit"
            echo ""
            echo "If no option is provided, the tests are executed."
            exit 0
        fi

        # Check for a metadata flag (-m or --metadata)
        if [[ "$arg" == "-m" || "$arg" == "--metadata" ]]; then
            # Use awk to parse the calling script file.
            awk '/# METADATA_END/{exit} f{print substr($0,3)}; /# METADATA_START/{f=1}' "$script_path"
            exit 0
        fi

        # Check for a files flag (-f or --files)
        if [[ "$arg" == "-f" || "$arg" == "--files" ]]; then
            # Output a space-separated list of dependent files defined in TEST_FILES
            if [[ ${#TEST_FILES[@]} -gt 0 ]]; then
                echo "${TEST_FILES[*]}"
            fi
            exit 0
        fi
    done
}
ensure_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "This script must be run as root"
        exit 1
    fi
}

ensure_command_available() {
    local cmd="$1"
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: '$cmd' command is not available."
        exit 1
    fi
}

# Run an installed-tests runner and translate its output to TAP.
#
# Runner contract, one line per finished case plus a final summary:
#   PASS <case>                    -> ok N - <case>
#   FAIL <case> (exit N)           -> not ok N - <case>
#   skip <case>                    -> ok N - <case> # SKIP
#   skip <case> (reason)           -> ok N - <case> # SKIP reason
#   SUMMARY: pass=N fail=N skip=N  -> required; its counts must match the
#                                     PASS/FAIL/skip lines that were seen
# Other lines are passed through as TAP comments. The runner exits 0 when
# fail=0 and pass>0. A run that reports no PASS and no FAIL (all skipped) is a
# failure, so an all-skipped run cannot pass.
#
# Arguments:
#   $1: test name, used for the "<name>.tap .." header
#   $2: absolute path of the installed-tests runner
#
# Writes results.tap in the current directory and streams the same output to
# stdout, so a timeout in the caller still keeps the diagnostics. The header is
# emitted before the executable check, so a missing runner reports a clean
# "not ok" instead of tripping openQA's TAP parser. A missing or mismatched
# summary is a failure, so a runner that ends early cannot pass silently.
# The runner output is translated by pass2tap.awk in this directory; it is a
# standalone filter (<runner> | awk -v testname=X -f pass2tap.awk) that other
# tests can reuse.
run_installed_tests() {
    local name="$1" runner="$2" libdir
    libdir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    {
        if [ ! -x "$runner" ]; then
            # The header comes first even here, so openQA's TAP parser
            # reports a clean "not ok" instead of dying.
            printf '%s.tap ..\nnot ok 1 - %s is executable\n1..1\n' "$name" "$runner"
        else
            # Keep the runner's exit status with a sentinel line.
            { "$runner" 2>&1; echo "@@RC $?"; } \
                | awk -v testname="$name" -f "$libdir/pass2tap.awk"
        fi
    } | tee results.tap
}
