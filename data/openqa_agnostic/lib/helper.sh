# Shared helpers for openQA-agnostic tests.
#
# Each package keeps one thin artifact and one thin module:
#   data/<domain>/openqa_agnostic/<lang>/<Name>/runtest
#   tests/<domain>/oqa_agnostic/<Name>.pm
# The per-package files only install the package and call these helpers, so a
# change to the contract is made here once instead of in every package. To run
# one test standalone from a git checkout, copy this file to ../lib/helper.sh
# relative to the test directory (openQA downloads it there already).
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
        echo "Error: TEST_FILES array must be defined in $script_name"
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
run_installed_tests() {
    local name="$1" runner="$2"
    {
        echo "$name.tap .."
        if [ ! -x "$runner" ]; then
            printf 'not ok 1 - %s is executable\n1..1\n' "$runner"
        else
            # Keep the runner's exit status with a sentinel line.
            { "$runner" 2>&1; echo "@@RC $?"; } | awk -v testname="$name" '
                function esc(s) { gsub(/\\/, "\\\\", s); gsub(/#/, "\\#", s); return s }
                /^PASS / {
                    n++; np++
                    printf "ok %d - %s\n", n, esc(substr($0, 6))
                    fflush()
                    next
                }
                /^FAIL / {
                    n++; nf++; f = 1
                    printf "not ok %d - %s\n", n, esc(substr($0, 6))
                    fflush()
                    next
                }
                /^skip / {
                    line = substr($0, 6)
                    if (match(line, / \(.*\)$/)) {
                        casename = substr(line, 1, RSTART - 1)
                        reason = substr(line, RSTART + 2, RLENGTH - 3)
                    } else {
                        casename = line
                        reason = ""
                    }
                    n++; ns++
                    if (reason == "")
                        printf "ok %d - %s # SKIP\n", n, esc(casename)
                    else
                        printf "ok %d - %s # SKIP %s\n", n, esc(casename), reason
                    fflush()
                    next
                }
                /^SUMMARY:/ {
                    seen = 1
                    sp = sf = ss = -1
                    if (match($0, /pass=[0-9]+/)) sp = substr($0, RSTART + 5, RLENGTH - 5) + 0
                    if (match($0, /fail=[0-9]+/)) sf = substr($0, RSTART + 5, RLENGTH - 5) + 0
                    if (match($0, /skip=[0-9]+/)) ss = substr($0, RSTART + 5, RLENGTH - 5) + 0
                    next
                }
                /^@@RC / { rc = substr($0, 6) + 0; next }
                { printf "# %s\n", $0; fflush() }
                END {
                    if (!seen) {
                        n++
                        printf "not ok %d - %s runner summary missing\n", n, testname
                        fflush()
                    } else if (sp != np || sf != nf || ss != ns) {
                        n++
                        printf "not ok %d - %s runner summary mismatch (summary pass=%d fail=%d skip=%d, saw pass=%d fail=%d skip=%d)\n", n, testname, sp, sf, ss, np, nf, ns
                        fflush()
                    }
                    if (rc != 0 && !f) {
                        n++
                        printf "not ok %d - %s runner exited with %d\n", n, testname, rc
                        fflush()
                    }
                    if (!np && !nf) {
                        n++
                        printf "not ok %d - %s ran no case\n", n, testname
                        fflush()
                    }
                    printf "1..%d\n", n
                    fflush()
                }'
        fi
    } | tee results.tap
}
