# Translate the output of an installed-tests runner to TAP.
#
#   <runner> | awk -v testname=<name> -f pass2tap.awk
#
# Input, one line per finished case plus a summary:
#   PASS <case>
#   FAIL <case> (exit N)
#   skip <case>
#   skip <case> (reason)
#   SUMMARY: pass=N fail=N skip=N
# Any other line becomes a TAP comment. With -v testname=<name> the TAP
# stream starts with the "<name>.tap .." header, which openQA's TAP
# parser requires.
#
# Exit status of the runner: feed it as a final "@@RC <status>" line
# (see run_installed_tests in helper.sh). Without that line the exit
# status is not checked.
#
# Portable POSIX awk. Escaping walks the characters instead of using
# gsub() replacements, whose backslash handling differs between gawk,
# mawk and busybox awk.
function esc(text,   out, i, len, ch) {
    out = ""; len = length(text)
    for (i = 1; i <= len; i++) {
        ch = substr(text, i, 1)
        if (ch == "\\") out = out "\\\\"
        else if (ch == "#") out = out "\\#"
        else out = out ch
    }
    return out
}
BEGIN {
    # Emit the header before any case, so openQA's TAP parser sees it early.
    if (testname != "") { printf "%s.tap ..\n", testname; fflush() }
}
/^PASS / {
    # A passing case.
    count++; passed++
    printf "ok %d - %s\n", count, esc(substr($0, 6)); fflush(); next
}
/^FAIL / {
    # A failing case. Remember it, so a later zero exit does not hide it.
    count++; failed++; any_failed = 1
    printf "not ok %d - %s\n", count, esc(substr($0, 6)); fflush(); next
}
/^skip / {
    # A skipped case, with an optional "(reason)" suffix.
    line = substr($0, 6)
    if (match(line, / \(.*\)$/)) {
        case_name = substr(line, 1, RSTART - 1)
        reason = substr(line, RSTART + 2, RLENGTH - 3)
    } else {
        case_name = line
        reason = ""
    }
    count++; skipped++
    if (reason == "")
        printf "ok %d - %s # SKIP\n", count, esc(case_name)
    else
        printf "ok %d - %s # SKIP %s\n", count, esc(case_name), reason
    fflush(); next
}
/^SUMMARY:/ {
    # The runner's own counts, compared with what was seen in END.
    saw_summary = 1
    summary_pass = summary_fail = summary_skip = -1
    if (match($0, /pass=[0-9]+/)) summary_pass = substr($0, RSTART + 5, RLENGTH - 5) + 0
    if (match($0, /fail=[0-9]+/)) summary_fail = substr($0, RSTART + 5, RLENGTH - 5) + 0
    if (match($0, /skip=[0-9]+/)) summary_skip = substr($0, RSTART + 5, RLENGTH - 5) + 0
    next
}
/^@@RC / {
    # The runner's exit status, sent by the caller as a sentinel line.
    exit_status = substr($0, 6) + 0; next
}
{
    # Any other line is a diagnostic, kept as a TAP comment.
    printf "# %s\n", $0; fflush()
}
END {
    if (!saw_summary) {
        count++
        printf "not ok %d - %s runner summary missing\n", count, testname; fflush()
    } else if (summary_pass != passed || summary_fail != failed || summary_skip != skipped) {
        count++
        printf "not ok %d - %s runner summary mismatch (summary pass=%d fail=%d skip=%d, saw pass=%d fail=%d skip=%d)\n", count, testname, summary_pass, summary_fail, summary_skip, passed, failed, skipped
        fflush()
    }
    if (exit_status != 0 && !any_failed) {
        count++
        printf "not ok %d - %s runner exited with %d\n", count, testname, exit_status; fflush()
    }
    if (!passed && !failed) {
        count++
        printf "not ok %d - %s ran no case\n", count, testname; fflush()
    }
    printf "1..%d\n", count; fflush()
}
