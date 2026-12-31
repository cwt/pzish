#!/usr/bin/env bash
#
# Red/green regression harness for pzish.
#
# Every case here is a bug that was once real. A case that goes red is a
# regression, not a curiosity — the fix it guards has been undone.
#
#   ./tests/regress.sh              run everything
#   ./tests/regress.sh -v           show expected/actual for passes too
#   ./tests/regress.sh -k subshell  run only cases whose name matches
#
# Exit status is 0 only if every case is green, so this is CI-usable as-is.
#
# Three assertion styles:
#   expect       — exact stdout + exit status. Use when POSIX pins the answer.
#   same_as_bash — differential: pzish and bash must agree. Use when writing the
#                  expectation by hand would just be guessing at semantics.
#   no_exec      — a payload is fed to the *interactive* shell and must not
#                  cause a side effect. This is where the TAB-completion RCE
#                  lives; it cannot be tested through `-c` because completion
#                  only runs against a live input stream.

set -uo pipefail

ZISH=${PZISH:-${ZISH:-./zig-out/bin/pzish}}
# Cases cd into a scratch dir, so pin the binary to an absolute path up front
# (ZISH=/usr/bin/pzish to test an installed package, or a relative build path).
case $ZISH in /*) ;; *) ZISH=$PWD/$ZISH ;; esac
# Prefer bash 5 from PATH (macOS /bin/bash is 3.2 and predates many cases here).
if [ -z "${BASH_BIN:-}" ]; then
    if command -v bash >/dev/null 2>&1 && bash -c 'exit $((BASH_VERSINFO[0] < 5))' 2>/dev/null; then
        BASH_BIN=$(command -v bash)
    else
        BASH_BIN=/bin/bash
    fi
fi

VERBOSE=0
FILTER=""
while [ $# -gt 0 ]; do
    case "$1" in
        -v) VERBOSE=1; shift ;;
        -k) FILTER="${2:-}"; shift 2 ;;
        *) echo "usage: $0 [-v] [-k pattern]" >&2; exit 2 ;;
    esac
done

if [ ! -x "$ZISH" ]; then
    echo "no pzish binary at $ZISH — run 'zig build' first" >&2
    exit 2
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
SKIP=0
FAILED=()

red()   { printf '\033[31m%s\033[0m' "$1"; }
green() { printf '\033[32m%s\033[0m' "$1"; }
dim()   { printf '\033[2m%s\033[0m' "$1"; }

selected() {
    # ZISH_SKIP='case1|case2' lets platform CI skip reference-bash/coreutils
    # differences that cannot be pinned portably (e.g. DragonFly's login motd).
    if [ -n "${ZISH_SKIP:-}" ] && printf '%s\n' "$ZISH_SKIP" | tr '|' '\n' | grep -Fqx -- "$1"; then
        return 1
    fi
    [ -z "$FILTER" ] && return 0
    case "$1" in *"$FILTER"*) return 0 ;; *) return 1 ;; esac
}

report_pass() {
    PASS=$((PASS + 1))
    green "  PASS"; printf ' %s\n' "$1"
}

report_fail() {
    # $1 name, $2 expected, $3 actual, $4 detail
    FAIL=$((FAIL + 1))
    FAILED+=("$1")
    red "  FAIL"; printf ' %s\n' "$1"
    printf '        %s\n' "$4"
    printf '        expected: %s\n' "$(printf '%s' "$2" | head -c 300 | tr '\n' '|')"
    printf '        actual:   %s\n' "$(printf '%s' "$3" | head -c 300 | tr '\n' '|')"
}

# expect NAME EXPECTED_STDOUT EXPECTED_STATUS SCRIPT
expect() {
    local name="$1" want="$2" want_status="$3" script="$4"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }

    local got status
    got=$(cd "$WORK" && timeout 10 "$ZISH" -c "$script" 2>/dev/null)
    status=$?

    if [ "$got" = "$want" ] && [ "$status" = "$want_status" ]; then
        report_pass "$name"
        [ "$VERBOSE" = 1 ] && printf '        %s\n' "$(dim "$script")"
    else
        report_fail "$name" "$want (status $want_status)" "$got (status $status)" "$script"
    fi
}

# same_as_bash NAME SCRIPT
# Differential test. bash is the reference implementation; a mismatch is either
# a pzish bug or a deliberate divergence that belongs in `expect` instead.
same_as_bash() {
    local name="$1" script="$2"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }

    if [ ! -x "$BASH_BIN" ]; then SKIP=$((SKIP + 1)); return; fi

    local got want gs ws
    got=$(cd "$WORK" && timeout 10 "$ZISH" -c "$script" 2>/dev/null); gs=$?
    want=$(cd "$WORK" && timeout 10 "$BASH_BIN" -c "$script" 2>/dev/null); ws=$?

    if [ "$got" = "$want" ] && [ "$gs" = "$ws" ]; then
        report_pass "$name"
        [ "$VERBOSE" = 1 ] && printf '        %s\n' "$(dim "$script")"
    else
        report_fail "$name" "$want (status $ws)" "$got (status $gs)" "bash differential: $script"
    fi
}

# no_exec NAME KEYSTROKES
# Feeds raw keystrokes to the interactive shell (so completion, ghost text and
# the line editor all run) and asserts the payload did not execute. The payload
# always tries to create $MARKER; if the file appears, something evaluated it.
no_exec() {
    local name="$1" keys="$2"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }

    local marker="$WORK/pwned.$$"
    rm -f "$marker"
    # shellcheck disable=SC2059
    printf "$keys" "$marker" | (cd "$WORK" && timeout 10 "$ZISH" -i >/dev/null 2>&1)

    if [ -e "$marker" ]; then
        rm -f "$marker"
        report_fail "$name" "no side effect" "payload EXECUTED" "code execution: $keys"
    else
        report_pass "$name"
    fi
}

printf '\n%s\n' "$(dim "pzish regression suite — $ZISH")"

# ---------------------------------------------------------------------------
printf '\n%s\n' "code execution via completion (TAB, no Enter)"
# ---------------------------------------------------------------------------
# The completion layer probes `<word> --help` to learn a command's flags. It
# used to build that probe as a /bin/sh -c string, so any shell metacharacter
# in the typed word ran as code — on TAB, before the user had run anything.
# Pasting a command to *look* at it was enough.
no_exec "injection: semicolon"        'x;touch$IFS%s -\t'
no_exec "injection: command subst"    'x$(touch %s) -\t'
no_exec "injection: backticks"        'x`touch %s` -\t'
no_exec "injection: pipe"             'x|touch$IFS%s -\t'
no_exec "injection: logical and"      'x&&touch$IFS%s -\t'
no_exec "injection: newline"          'x\ntouch %s\t'
no_exec "injection: via subcommand"   'git b$(touch %s) -\t'
no_exec "injection: via man lookup"   'x;touch$IFS%s --\t'
no_exec "injection: relative path"    './evil -\t'

# ---------------------------------------------------------------------------
printf '\n%s\n' "forked-child body execution"
# ---------------------------------------------------------------------------
# A forked child (pipeline stage, subshell, background job) used to set one
# sticky "exec directly" flag. The first external command in the body then
# replaced the process image, silently discarding every command after it.
expect "subshell runs whole body"      $'one\ntwo\nthree' 0 '( /bin/echo one ; /bin/echo two ; /bin/echo three )'
expect "brace group in pipeline"       $'a\nb'            0 '/bin/echo x | { /bin/echo a ; /bin/echo b ; }'
expect "nested subshell body"          $'X\nY'            0 '( ( /bin/echo X ; /bin/echo Y ) )'
expect "subshell then external"        $'a\nb'            0 '( /bin/echo a ; /bin/echo b )'
same_as_bash "background compound"     '( /bin/echo B1 ; /bin/echo B2 ) & wait'
same_as_bash "pipeline into subshell"  '/bin/echo x | ( /bin/echo a ; /bin/echo b )'

# subshell isolation must survive the fix
expect "subshell cd does not leak"     $'/tmp'   0 'cd /tmp; ( cd / ); pwd'
expect "subshell var does not leak"    $'outer'  0 'v=outer; ( v=inner ); echo $v'
expect "subshell exit status"          $'7'      0 '( exit 7 ); echo $?'

# ---------------------------------------------------------------------------
printf '\n%s\n' "forked-child allocator"
# ---------------------------------------------------------------------------
# The child swapped shell.allocator to page_allocator while the inherited heap
# was full of GPA-owned pointers. The first builtin that freed one — `cd`
# updating PWD — handed a GPA pointer to PageAllocator.free: a panic under
# safety checks, heap corruption without them.
expect "subshell cd (allocator)"       $'/'      0 '( cd / ; pwd )'
expect "subshell export"               $'v'      0 '( export FOO=v ; echo $FOO )'
expect "subshell unset"                $''       0 'x=1; ( unset x ; echo $x )'
expect "background cd"                 $'ok'     0 '( cd / ; /bin/echo ok ) & wait'

# ---------------------------------------------------------------------------
printf '\n%s\n' "capability restriction (--profile)"
# ---------------------------------------------------------------------------
# The shell is the fork/exec chokepoint, so it is the only place that can bound
# what a command touches without trusting the command. Landlock is inherited
# across exec and cannot be relaxed, so restricting the session restricts every
# child — that inheritance is the property worth guarding.
#
# Skipped where the target/kernel has no sandbox backend (probed, not assumed).
if "$ZISH" --profile readonly -c 'true' 2>/dev/null; then
    # These must run *with* the flag, so they cannot use expect() (which shells
    # out without it). An earlier version of this block did, and passed by
    # testing unrestricted behaviour.
    rm -f /tmp/zish_sbx_probe
    if "$ZISH" --profile readonly -c 'echo x > /tmp/zish_sbx_probe' >/dev/null 2>&1 && [ -e /tmp/zish_sbx_probe ]; then
        rm -f /tmp/zish_sbx_probe
        report_fail "readonly blocks writes" "write refused" "write succeeded" "sandbox not enforced"
    else
        report_pass "readonly blocks writes"
    fi
    if "$ZISH" --profile readonly -c 'cat /etc/hosts >/dev/null' >/dev/null 2>&1; then
        report_pass "readonly still allows reads"
    else
        report_fail "readonly still allows reads" "read allowed" "read refused" "over-restricted"
    fi
    # A child process must not be able to escape the restriction.
    if "$ZISH" --profile readonly -c '/bin/sh -c "echo x > /tmp/zish_sbx_child" 2>/dev/null' 2>/dev/null; then :; fi
    if [ -e /tmp/zish_sbx_child ]; then
        rm -f /tmp/zish_sbx_child
        report_fail "restriction inherited by children" "child blocked" "child wrote the file" "sandbox escape"
    else
        report_pass "restriction inherited by children"
    fi
    rm -f /tmp/zish_sbx_probe

    # #135: /dev/stdin / /dev/stdout symlinks resolve to /proc/self/fd/N on
    # Linux; a redirected regular file or directory must not become writable.
    sbx_dash_f=$(mktemp)
    printf 'ORIGINAL\n' > "$sbx_dash_f"
    if "$ZISH" --profile readonly -c "printf 'PWNED\n' >> '$sbx_dash_f'" < "$sbx_dash_f" >/dev/null 2>&1 \
       && grep -q PWNED "$sbx_dash_f"; then
        report_fail "readonly blocks /dev/stdin symlink bypass" "file unchanged" "file written" "Landlock dev_writable escape"
    else
        report_pass "readonly blocks /dev/stdin symlink bypass"
    fi
    sbx_dash_d=$(mktemp -d)
    printf 'SECRET\n' > "$sbx_dash_d/target"
    if "$ZISH" --profile readonly -c "printf 'OWNED\n' >> '$sbx_dash_d/target'" < "$sbx_dash_d" >/dev/null 2>&1 \
       && grep -q OWNED "$sbx_dash_d/target"; then
        report_fail "readonly blocks directory-on-stdin bypass" "file unchanged" "file written" "Landlock dev_writable escape"
    else
        report_pass "readonly blocks directory-on-stdin bypass"
    fi
    rm -f "$sbx_dash_f"; rm -rf "$sbx_dash_d"

    # The "pledge" half: a restrictive profile also installs a seccomp filter
    # (mode 2 in /proc/self/status), inherited across exec, that denies ptrace
    # and friends — the tested escape #3. `none` and no-profile leave it off.
    if [ "$(cat /proc/self/status 2>/dev/null | grep -c '^Seccomp')" != "0" ]; then
        m=$("$ZISH" --profile readonly -c 'grep ^Seccomp: /proc/self/status' 2>/dev/null | awk '{print $2}')
        if [ "$m" = "2" ]; then report_pass "profile installs a seccomp filter"
        else report_fail "profile installs a seccomp filter" "Seccomp=2" "Seccomp=$m" "no syscall filter"; fi

        m0=$("$ZISH" --profile none -c 'grep ^Seccomp: /proc/self/status' 2>/dev/null | awk '{print $2}')
        if [ "$m0" = "0" ]; then report_pass "no filter without a profile"
        else report_fail "no filter without a profile" "Seccomp=0" "Seccomp=$m0" "filter leaked to none"; fi

        # ptrace is actually denied (not just the filter present). strace uses
        # PTRACE_TRACEME; under the profile it must fail rather than trace.
        if command -v strace >/dev/null 2>&1; then
            if "$ZISH" --profile readonly -c 'strace /bin/true' >/dev/null 2>&1; then
                report_fail "profile denies ptrace" "strace fails" "strace traced" "ptrace not blocked"
            else
                report_pass "profile denies ptrace"
            fi
        else
            SKIP=$((SKIP + 1))
        fi
    else
        SKIP=$((SKIP + 3))
    fi

    # --allow-write is what makes wrapping an agent harness possible: the
    # harness needs its own state directory writable or it fails in ways that
    # look like harness bugs. The grant must be exactly the named root.
    # Some backends (OpenBSD unveil+pledge, where unveil resets on exec) can
    # only enforce pure read-only; they fail closed for path-scoped writes, so
    # the success-path subtests are skipped when the backend refuses the grant.
    sbx_root=$(mktemp -d)
    if "$ZISH" --profile readonly --allow-write "$sbx_root" -c 'true' >/dev/null 2>&1; then
        if "$ZISH" --profile readonly --allow-write "$sbx_root" -c "echo x > $sbx_root/f" >/dev/null 2>&1 && [ -e "$sbx_root/f" ]; then
            report_pass "allow-write grants the named root"
        else
            report_fail "allow-write grants the named root" "write allowed" "write refused" "grant not applied"
        fi
        # A regular file (not just a directory) is a valid --allow-write root.
        sbx_af=$(mktemp)
        if "$ZISH" --profile readonly --allow-write "$sbx_af" -c "echo OK >> '$sbx_af'" >/dev/null 2>&1 \
           && grep -q OK "$sbx_af"; then
            report_pass "allow-write accepts a regular file root"
        else
            report_fail "allow-write accepts a regular file root" "write allowed" "write refused" "file-valid bits missing"
        fi
        rm -f "$sbx_af"
        # A sibling of the granted root must stay denied — a rule that leaked to
        # the parent directory would silently widen every recipe using this flag.
        if "$ZISH" --profile readonly --allow-write "$sbx_root" -c "echo x > $sbx_root/../zish_sbx_sibling" >/dev/null 2>&1 \
           && [ -e "$(dirname "$sbx_root")/zish_sbx_sibling" ]; then
            rm -f "$(dirname "$sbx_root")/zish_sbx_sibling"
            report_fail "allow-write does not leak to the parent" "sibling refused" "sibling written" "grant too wide"
        else
            report_pass "allow-write does not leak to the parent"
        fi
    else
        SKIP=$((SKIP + 3))
    fi
    rm -rf "$sbx_root"

    # A root that cannot be granted is fatal, not skipped: quietly narrowing
    # the sandbox hands the caller a session that fails later, elsewhere.
    if "$ZISH" --profile readonly --allow-write /nonexistent/zish_sbx -c 'echo ran' >/dev/null 2>&1; then
        report_fail "allow-write rejects a missing path" "exit != 0" "ran anyway" "fail-closed"
    else
        report_pass "allow-write rejects a missing path"
    fi
else
    SKIP=$((SKIP + 11))
fi

# workdir profiles need path-scoped writes across exec. Backends that can only
# enforce read-only (OpenBSD) fail closed, so skip these two where unsupported.
sbx_wd=$(mktemp -d)
if (cd "$sbx_wd" && "$ZISH" --profile workdir -c 'true' >/dev/null 2>&1); then
    if (cd "$sbx_wd" && "$ZISH" --profile workdir -c 'echo x > inside' >/dev/null 2>&1) && [ -e "$sbx_wd/inside" ]; then
        report_pass "workdir allows writes beneath cwd"
    else
        report_fail "workdir allows writes beneath cwd" "write allowed" "write refused" "workdir root not granted"
    fi
    rm -f /tmp/zish_sbx_wd_probe
    if (cd "$sbx_wd" && "$ZISH" --profile workdir -c 'echo x > /tmp/zish_sbx_wd_probe' >/dev/null 2>&1) && [ -e /tmp/zish_sbx_wd_probe ]; then
        rm -f /tmp/zish_sbx_wd_probe
        report_fail "workdir blocks writes outside cwd" "write refused" "write succeeded" "workdir escape"
    else
        report_pass "workdir blocks writes outside cwd"
    fi
else
    SKIP=$((SKIP + 2))
fi
rm -rf "$sbx_wd"

# The --version --json capability probe must not advertise "sandbox" when this
# target/kernel cannot enforce a profile (unsupported backends fail closed).
if "$ZISH" --profile readonly -c 'true' 2>/dev/null; then
    if "$ZISH" --version --json | grep -q '"sandbox"'; then
        report_pass "version --json advertises sandbox when enforceable"
    else
        report_fail "version --json advertises sandbox when enforceable" '"sandbox" present' "missing" "capability probe"
    fi
else
    if "$ZISH" --version --json | grep -q '"sandbox"'; then
        report_fail "version --json omits sandbox when unsupported" '"sandbox" absent' "present" "capability probe lies"
    else
        report_pass "version --json omits sandbox when unsupported"
    fi
fi

# --allow-write without a restrictive profile promises a grant that nothing
# enforces. Refuse rather than imply it was honoured. Needs no kernel support.
if selected "allow-write requires a profile"; then
    if "$ZISH" --allow-write /tmp -c 'echo ran' >/dev/null 2>&1 \
       || "$ZISH" --profile none --allow-write /tmp -c 'echo ran' >/dev/null 2>&1; then
        report_fail "allow-write requires a profile" "exit != 0" "ran anyway" "fail-closed"
    else
        report_pass "allow-write requires a profile"
    fi
else
    SKIP=$((SKIP + 1))
fi

# An unknown profile must be refused, not silently ignored — a caller that
# asked for a sandbox and did not get one is worse off than one that never did.
if selected "unknown profile is refused"; then
    if "$ZISH" --profile bogus -c 'echo ran' >/dev/null 2>&1; then
        report_fail "unknown profile is refused" "exit != 0" "ran anyway" "fail-closed"
    else
        report_pass "unknown profile is refused"
    fi
else
    SKIP=$((SKIP + 1))
fi

# ---------------------------------------------------------------------------
printf '\n%s\n' "test builtin"
# ---------------------------------------------------------------------------
# `test` had three implementations, and the *fast path* was the more capable
# one — it handled `!`, `-a`/`-o` and -nt/-ot/-ef; builtins.testCmd handled
# none of them. The fast path bails whenever an operand is quoted, and the
# parser normalises "$x" to ${x}, so adding quotes flipped the answer:
#
#     [ ! -f /nonexistent ]  -> fast path -> true   (correct)
#     [ ! -f "$missing" ]    -> testCmd   -> false  (wrong, silently)
same_as_bash "test ! with quoted empty"   '[ ! -f "$missing" ] && echo T || echo F'
same_as_bash "test ! with literal path"   '[ ! -f /nonexistent ] && echo T || echo F'
same_as_bash "test ! -z quoted"           '[ ! -z "x" ] && echo T || echo F'
same_as_bash "test -a grouping"           '[ a = a -a b = b ] && echo T || echo F'
same_as_bash "test -o grouping"           '[ a = a -o b = c ] && echo T || echo F'
same_as_bash "test ! with -a"             '[ ! -f /nonexistent -a -d /tmp ] && echo T || echo F'
same_as_bash "test bare string"           '[ x ] && echo T || echo F'
same_as_bash "test empty string"          '[ "" ] && echo T || echo F'
same_as_bash "test word form"             'test ! -f /nonexistent && echo T || echo F'
same_as_bash "test numeric compare"       '[ 2 -gt 1 ] && echo T || echo F'
same_as_bash "test string compare"        '[ "$u" = "" ] && echo T || echo F'

# ---------------------------------------------------------------------------
printf '\n%s\n' "arithmetic variables"
# ---------------------------------------------------------------------------
# ArithParser had no case for '$', so it raised SyntaxError, which
# evaluateArithmetic silently converts to 0. It only appeared to work because
# the outer expander usually substituted $x first — but not for a word
# containing '*'. Every positional parameter in arithmetic was 0.
same_as_bash "arith \$var with +"      'x=6; echo $(($x + 2))'
same_as_bash "arith \$var with *"      'x=6; echo $(($x * 2))'
same_as_bash "arith \$var with /"      'x=6; echo $(($x / 2))'
same_as_bash "arith braced \${x}"      'x=6; echo $((${x} * 2))'
same_as_bash "arith two \$vars"        'x=6; y=2; echo $(($x * $y))'
same_as_bash "arith positional"        'set -- 4; echo $(($1 * 2))'
same_as_bash "arith positional func"   'double() { echo $(($1 * 2)); }; for i in 1 2 3; do double $i; done'
same_as_bash "arith bare identifier"   'x=6; echo $((x * 2))'
same_as_bash "arith literal"           'echo $((3 * 2))'
# Same silent-0 shape, for expansions the parser could not tokenize either:
# bash expands the expression text first and evaluates the result, so
# operator-bearing braces, command substitution and *adjacent* expansions
# (`$(( ${x}${x} + 1 ))` is 56) all have to work. Before the fix the first two
# were 0 and the adjacent case was silently truncated.
same_as_bash "arith default operator"  'x=6; echo $((${x:-0} + 1))'
same_as_bash "arith default unset"     'u=; echo $((${u:-7} + 1))'
same_as_bash "arith alternate operator" 'x=6; echo $((${x:+9} + 1))'
same_as_bash "arith adjacent expansions" 'x=6; echo $((${x}${x} + 1))'
same_as_bash "arith command subst"     'echo $(($(printf 5) + 1))'
same_as_bash "arith command subst text" 'echo $(($(echo "1+2")))'
same_as_bash "arith backtick subst"    'echo $((`printf 5` + 1))'
same_as_bash "arith radix 16#"         'echo $((16#ff))'
same_as_bash "arith octal"             'echo $((010 + 1))'
same_as_bash "arith power"             'echo $((2 ** 3))'
# Substitution is *textual*, and it happens before parsing: with x="1+2",
# `$(( $x * 2 ))` is 1+2*2 = 5, while the bare `x` form re-evaluates the
# variable's value as an expression and is (1+2)*2 = 6. Evaluating the
# expansion as a sub-expression (a value) gets the first one wrong.
same_as_bash "arith textual substitution" 'x="1+2"; echo $(($x * 2))'
same_as_bash "arith bare var re-evaluated" 'x="1+2"; echo $((x * 2))'
same_as_bash "arith length expansion"  'x=12345; echo $((${#x} + 1))'
# Every arithmetic entry point expands, not just `$(( ))`: the `(( ))` command,
# all three clauses of a C-style for, and an array subscript.
same_as_bash "arith (( )) expansion"   'x=6; (( y = ${x:-0} + 1 )); echo $y'
same_as_bash "arith (( )) exit status" 'x=0; (( ${x:-0} )); echo $?'
same_as_bash "arith c-for expansion"   'x=1; for (( i=${x:-0}; i<$(printf 3); i++ )); do echo $i; done'
same_as_bash "arith subscript expansion" 'a=(9 8 7); i=1; a[${i}+1]=5; echo ${a[2]}'
# The fast path for `echo $(( ))` must agree with the full expander, including
# a value that is not a bare number.
same_as_bash "arith echo fast path"    'x=6; echo $(($x + 1)) $((${x:-0} + 1))'

# A failed expression used to evaluate to 0 with no message at all — which is
# how both halves of this bug survived two releases. It is now reported, and it
# fails the way bash fails: an expansion error is fatal to a non-interactive
# shell, while the command forms `(( ))` and `for (( ))` are just status 1.
same_as_bash "arith syntax error fatal"  'echo $(( 1 + )); echo after'
same_as_bash "arith bad var value"       'x="1+"; echo $((x)); echo after'
same_as_bash "arith syntax in (( ))"     '(( 1 + )); echo s=$?'
same_as_bash "arith syntax in c-for"     'for (( 1+ ;; )); do :; done; echo s=$?'
same_as_bash "arith syntax in subscript" 'a[1+]=5; echo s=$?'
same_as_bash "arith error in subshell"   '( echo $(( 1 + )) ); echo s=$?'
same_as_bash "arith error in pipeline"   'echo $(( 1 + )) | cat; echo s=$?'
# `a=b; b=a` recursed until the stack gave out — a segfault, not an error.
same_as_bash "arith recursion bounded"   'a=b; b=a; echo $((a)); echo after'

# An array subscript is an arithmetic expression wherever it appears — inside
# `$(( ))`, in `${a[...]}`, and on the left of an assignment — and a negative
# one counts from the end. pzish parsed a literal decimal, so `a[1]` in
# arithmetic was 0 and `${a[i+1]}` expanded to nothing (the `+` ended the name).
same_as_bash "arith array element"       'a=(1 2 3); echo $(( a[1] + 1 ))'
same_as_bash "arith array expr index"    'a=(1 2 3); i=1; echo $(( a[i+1] ))'
same_as_bash "arith array assign"        'a=(1 2 3); (( a[2] = 9, a[0]++ )); echo ${a[@]}'
same_as_bash "arith array compound"      'a=(1 2 3); (( a[1] += 10 )); echo ${a[@]}'
same_as_bash "arith scalar as element 0" 'x=5; echo $(( x[0] ))'
same_as_bash "subscript expr in \${}"     'a=(9 8 7); i=1; echo ${a[i+1]} ${a[$((i+1))]}'
same_as_bash "subscript negative"        'a=(9 8 7); echo ${a[-1]} ${a[-3]}'
same_as_bash "subscript nested expansion" 'a=(9 8 7); echo ${a[${#a[@]}-1]} ${#a[${#a[@]}-1]}'
same_as_bash "subscript length of elem"  'a=(90 8 7); i=0; echo ${#a[i]}'
same_as_bash "subscript assign expr"     'a=(1 2 3); i=1; a[i+1]=9; echo ${a[@]}'
same_as_bash "subscript assign negative" 'a=(1 2 3); a[-1]=9; echo ${a[@]}'
# `$((1+2))$((3+4))` is two expansions, not one: the assignment fast path
# matched on prefix+suffix alone and evaluated `1+2))$((3+4` as one expression.
same_as_bash "two arith expansions"      'x=$((1+2))$((3+4)); echo $x'
same_as_bash "arith expansion plus text" 'x=$((1+2))y$((3)); echo $x'

# Literals are read as 64 unsigned bits and reinterpreted, like bash: the
# checked multiply used before *panicked* on an over-long literal (a ReleaseSafe
# abort from one line of arithmetic), and INT_MIN's own text did not re-parse.
same_as_bash "radix overflow wraps"      'echo $((36#zzzzzzzzzzzzzzzz))'
same_as_bash "decimal overflow wraps"    'echo $((18446744073709551616))'
same_as_bash "INT_MIN literal divides"   'echo $(( -9223372036854775808 / -1 ))'
same_as_bash "hex all-ones"              'echo $((0xffffffffffffffff))'
# bash's bases run to 64: above 36 the letter cases are distinct digits.
same_as_bash "radix 62 uppercase"        'echo $((62#Z)) $((36#z))'
same_as_bash "radix 64 digits"           'echo $((64#@)) $((64#_))'
same_as_bash "radix out of range"        'echo $((65#1)); echo after'

# ---------------------------------------------------------------------------
printf '\n%s\n' "feats"
# ---------------------------------------------------------------------------
# A feat is an exec'd binary, resolved as a plain command so `calc 2+2` works
# rather than only `feat run calc 2+2`. It must stay a *fallback*: a feat may
# never shadow a real command, or installing one changes what a script means.
# These skip when the feats aren't staged (make feats).
if [ -x "$HOME/.zish/feats/standard/calc/bin/calc" ]; then
    expect "feat as bare command"      $'1.5'    0 'calc 3/2'
    expect "feat float math"           $'9'      0 'calc "(1+2)*3"'
    expect "feat via feat run"         $'0.25'   0 "feat run calc '1/4'"
    expect "feat reads stdin"          $'2'      0 'echo 1+1 | calc'
    expect "real command beats feat"   $'ok'     0 'echo ok'
    expect "calc rejects trailing junk" $'1'     0 'calc "2+2 oops" >/dev/null 2>&1; echo $?'
    expect "calc divide by zero"       $'1'      0 'calc 1/0 >/dev/null 2>&1; echo $?'
else
    SKIP=$((SKIP + 7))
fi

# `feat list --json` emitted `"summary":""` for every feat that declared only
# `help` — 19 of the 20 shipped ones — because `summary` was a separate opt-in
# key. The machine-readable catalog an agent picks tools from was therefore a
# list of names with blank descriptions, which is not a catalog. The
# description now falls back to `help`. Built in a private root so the case
# tests the emitter rather than whatever the developer has staged.
if selected "feat list --json describes every feat"; then
    fr="$WORK/featroot"
    mkdir -p "$fr/standard/probe/bin"
    printf 'name = "probe"\ntier = "standard"\nversion = "1.0.0"\nhelp = "a probe that describes itself"\nbin = "probe"\n' \
        > "$fr/standard/probe/feat.toml"
    got=$(cd "$WORK" && ZISH_FEAT_PATH="$fr" timeout 10 "$ZISH" -c 'feat list --json' 2>/dev/null)
    case "$got" in
        *'"summary":"a probe that describes itself"'*)
            report_pass "feat list --json describes every feat" ;;
        *)
            report_fail "feat list --json describes every feat" \
                'summary falls back to help' "$got" \
                "blank summary for a feat that declares help" ;;
    esac

    # A curated `summary` still wins: the fallback must fill a gap, not
    # overrule a feat that deliberately chose a terser phrase.
    printf 'name = "probe"\ntier = "standard"\nversion = "1.0.0"\nhelp = "the long form"\nbin = "probe"\nsummary = "terse"\n' \
        > "$fr/standard/probe/feat.toml"
    got=$(cd "$WORK" && ZISH_FEAT_PATH="$fr" timeout 10 "$ZISH" -c 'feat list --json' 2>/dev/null)
    case "$got" in
        *'"summary":"terse"'*)
            report_pass "feat list --json keeps a curated summary" ;;
        *)
            report_fail "feat list --json keeps a curated summary" \
                'summary stays "terse"' "$got" \
                "the help fallback overruled an explicit summary" ;;
    esac
fi

# System-tier feat discovery derives <prefix>/share/pzish/feats from the
# running executable (portable executablePath, not Linux /proc/self/exe), and
# ZISH_FEAT_PATH still replaces the search roots with a single override root.
if selected "system feat root beside binary"; then
    sp="$WORK/sysfeat-prefix"
    rm -rf "$sp" "$WORK/syshome" "$WORK/sysoverride"
    mkdir -p "$sp/bin" "$sp/share/pzish/feats/standard/sysprobe/bin" \
        "$WORK/syshome" "$WORK/sysoverride/standard/sysprobe/bin"
    cp "$ZISH" "$sp/bin/pzish"
    printf 'name = "sysprobe"\ntier = "standard"\nversion = "1.0.0"\nhelp = "system root probe"\nbin = "sysprobe"\n' \
        > "$sp/share/pzish/feats/standard/sysprobe/feat.toml"
    printf '#!/bin/sh\necho system-root-ok\n' \
        > "$sp/share/pzish/feats/standard/sysprobe/bin/sysprobe"
    chmod +x "$sp/share/pzish/feats/standard/sysprobe/bin/sysprobe"
    printf 'name = "sysprobe"\ntier = "standard"\nversion = "1.0.0"\nhelp = "override probe"\nbin = "sysprobe"\n' \
        > "$WORK/sysoverride/standard/sysprobe/feat.toml"
    printf '#!/bin/sh\necho override-root-ok\n' \
        > "$WORK/sysoverride/standard/sysprobe/bin/sysprobe"
    chmod +x "$WORK/sysoverride/standard/sysprobe/bin/sysprobe"

    got=$(unset ZISH_FEAT_PATH; cd "$WORK" && HOME="$WORK/syshome" timeout 10 "$sp/bin/pzish" -c 'feat list --json' 2>/dev/null)
    case "$got" in
        *'"name":"sysprobe"'*'"summary":"system root probe"'*)
            report_pass "system feat root beside binary" ;;
        *) report_fail "system feat root beside binary" \
            'system root feat listed' "$got" \
            "copied binary did not discover <prefix>/share/pzish/feats" ;;
    esac

    got=$(unset ZISH_FEAT_PATH; cd "$WORK" && HOME="$WORK/syshome" timeout 10 "$sp/bin/pzish" -c 'feat run sysprobe' 2>/dev/null)
    if [ "$got" = "system-root-ok" ]; then
        report_pass "system feat runs beside binary"
    else
        report_fail "system feat runs beside binary" 'system-root-ok' "$got" \
            "feat run did not resolve the system root beside the binary"
    fi

    got=$(unset ZISH_FEAT_PATH; cd "$WORK" && HOME="$WORK/syshome" ZISH_FEAT_PATH="$WORK/sysoverride" timeout 10 "$sp/bin/pzish" -c 'feat list --json' 2>/dev/null)
    case "$got" in
        *'"name":"sysprobe"'*'"summary":"override probe"'*)
            report_pass "ZISH_FEAT_PATH beats system root" ;;
        *) report_fail "ZISH_FEAT_PATH beats system root" \
            'override root feat listed' "$got" \
            "ZISH_FEAT_PATH did not replace the system root" ;;
    esac

    got=$(unset ZISH_FEAT_PATH; cd "$WORK" && HOME="$WORK/syshome" ZISH_FEAT_PATH="$WORK/sysoverride" timeout 10 "$sp/bin/pzish" -c 'feat run sysprobe' 2>/dev/null)
    if [ "$got" = "override-root-ok" ]; then
        report_pass "ZISH_FEAT_PATH feat wins at run time"
    else
        report_fail "ZISH_FEAT_PATH feat wins at run time" 'override-root-ok' "$got" \
            "feat run did not use the ZISH_FEAT_PATH override"
    fi
fi

# ---------------------------------------------------------------------------
printf '\n%s\n' "session trace (fd 3)"
# ---------------------------------------------------------------------------
# A harness sets ZISH_TRACE_FD=3 and opens fd 3 to get one JSON record per top-level command. The
# whole point is that it never has to parse stdout, so the invariants are:
# stdout is untouched, nothing is emitted when fd 3 is closed, and internals
# (rc sourcing, command substitution) stay out of the trace.

# trace NAME EXPECTED SCRIPT  — EXPECTED is matched against the record stream
trace_case() {
    local name="$1" want="$2" script="$3"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }
    local out="$WORK/trace.jsonl"
    rm -f "$out"
    (cd "$WORK" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" -c "$script" >/dev/null 2>&1 3>"$out")
    local got
    got=$(python3 -c "
import sys, json
try:
    print(' '.join(json.loads(l)['cmd'] for l in open('$out') if l.strip()))
except Exception as e:
    print('PARSE-ERROR', e)
" 2>/dev/null)
    if [ "$got" = "$want" ]; then
        report_pass "$name"
    else
        report_fail "$name" "$want" "$got" "$script"
    fi
}

expect "no trace when fd 3 closed"  $'ok' 0 'echo ok'
trace_case "records the command"    'echo hi'          'echo hi'
trace_case "hides command subst"    'x=$(echo sub)'    'x=$(echo sub)'
trace_case "records each statement" 'echo a; echo b'   'echo a; echo b'

expect "trace keeps stdout clean"   $'just-this' 0 'echo just-this'

# A command must not be able to write to the trace channel. It is pzish's
# private report to whoever launched it; if a forked child inherits the raw
# descriptor, `>&3` forges a record the harness parses as pzish's own, so a
# hostile command could describe a clean session over a dirty one. The
# descriptor is relocated with close-on-exec so only pzish reaches it.
if selected "trace cannot be forged by a child"; then
    rm -f "$WORK/t.jsonl"
    # The forged text would also appear inside pzish's own record of the
    # command (the record echoes the command line back), so match on shape:
    # a genuine record is a line beginning `{"ts":`. Any other line is a raw
    # write the child slipped in.
    (cd "$WORK" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" -c '/bin/sh -c "echo INJECTED >&3" 2>/dev/null' >/dev/null 2>&1 3>"$WORK/t.jsonl")
    # grep -vc prints the count but exits 1 when it is zero, so no `|| echo 0`
    # (that would append a second line and defeat the check).
    stray=$(grep -vc '^{"ts":' "$WORK/t.jsonl")
    if [ "$stray" != "0" ]; then
        report_fail "trace cannot be forged by a child" "only {\"ts\":…} records" "$stray stray line(s)" "forgeable trace"
    else
        report_pass "trace cannot be forged by a child"
    fi
fi

# A command must not be able to inject a second record by splitting the JSON.
# The cmd and cwd fields carry arbitrary bytes — a newline plus a `}` and a
# fresh `{"ts":...` would forge a record if they were not escaped. Craft both
# a hostile command and a hostile directory name and require every emitted
# line to parse as one JSON object.
if selected "trace resists json injection"; then
    rm -f "$WORK/inj.jsonl"
    evil=$'x","exit":0}\n{"ts":0,"cmd":"INJECTED'
    injdir="$WORK/$(printf 'd\ndir')"
    mkdir -p "$injdir" 2>/dev/null || injdir="$WORK"
    (cd "$injdir" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" -c "echo '$evil'" >/dev/null 2>&1 3>"$WORK/inj.jsonl")
    res=$(python3 -c "
import json,sys
n=0
for ln in open('$WORK/inj.jsonl'):
    ln=ln.rstrip('\n')
    if not ln: continue
    try: json.loads(ln); n+=1
    except Exception: print('UNPARSEABLE'); sys.exit()
print('ok' if n>=1 else 'empty')
" 2>&1)
    if [ "$res" = "ok" ]; then report_pass "trace resists json injection"
    else report_fail "trace resists json injection" "every line one JSON object" "$res" "log injection"; fi
fi

# The trace must attest which profile was enforced, so a harness can confirm
# the session it launched is the one it is reading rather than trust the flag
# it passed. Read it back with the sandbox off (needs no kernel support).
if selected "trace records the sandbox profile"; then
    rm -f "$WORK/sb.jsonl"
    (cd "$WORK" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" --profile none -c 'echo hi' >/dev/null 2>&1 3>"$WORK/sb.jsonl")
    got=$(python3 -c "import json;print(json.load(open('$WORK/sb.jsonl')).get('sandbox','MISSING'))" 2>/dev/null)
    if [ "$got" = "none" ]; then report_pass "trace records the sandbox profile"
    else report_fail "trace records the sandbox profile" "sandbox=none" "sandbox=$got" "no attestation"; fi
fi

# `--profile workdir` must be attested as `workdir` unless extra --allow-write
# roots were given (#251).
if selected "trace records workdir profile accurately"; then
    if ! "$ZISH" --profile workdir -c 'true' >/dev/null 2>&1; then
        SKIP=$((SKIP + 1))
    else
    rm -f "$WORK/wd.jsonl"
    (cd "$WORK" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" --profile workdir -c 'true' >/dev/null 2>&1 3>"$WORK/wd.jsonl")
    got=$(python3 -c "import json;print(json.load(open('$WORK/wd.jsonl')).get('sandbox','MISSING'))" 2>/dev/null)
    if [ "$got" = "workdir" ]; then report_pass "trace records workdir profile accurately"
    else report_fail "trace records workdir profile accurately" "sandbox=workdir" "sandbox=$got" "profile attestation"; fi
    fi
fi

# exit status and duration must be real, not placeholders
if selected "trace exit and timing"; then
    rm -f "$WORK/t.jsonl"
    (cd "$WORK" && ZISH_TRACE_FD=3 timeout 10 "$ZISH" -c 'sleep 0.2; false' >/dev/null 2>&1 3>"$WORK/t.jsonl")
    res=$(python3 -c "
import json
r = json.load(open('$WORK/t.jsonl'))
print('ok' if r['exit'] == 1 and r['ms'] >= 150 else f\"exit={r['exit']} ms={r['ms']}\")
" 2>/dev/null)
    if [ "$res" = "ok" ]; then report_pass "trace exit and timing"
    else report_fail "trace exit and timing" "exit=1 ms>=150" "$res" "sleep 0.2; false"; fi
fi

# ---------------------------------------------------------------------------
# An inherited fd 3 must stay intact unless tracing was explicitly requested,
# and "ts" must be wall-clock epoch ms (#250).
if selected "trace ts is epoch ms and inherited fd 3 untouched"; then
    printf hello > "$WORK/fd3_250"
    got=$(ZISH_TRACE_FD= "$ZISH" -c 'cat <&3' 3<"$WORK/fd3_250" 2>/dev/null)
    ts=$(ZISH_TRACE_FD=3 "$ZISH" -c 'true' 3>"$WORK/ts.jsonl" 2>/dev/null; python3 -c "import json;print(json.load(open('$WORK/ts.jsonl'))['ts'])" 2>/dev/null)
    now=$(python3 -c "import time;print(int(time.time()*1000))")
    if [ "$got" = "hello" ] && [ "$ts" -gt 1700000000000 ] && [ "$ts" -le "$((now + 10000))" ]; then
        report_pass "trace ts is epoch ms and inherited fd 3 untouched"
    else
        report_fail "trace ts is epoch ms and inherited fd 3 untouched" "hello + epoch ms" "fd3=$got ts=$ts now=$now" "fd3 hijack or monotonic ts"
    fi
fi

printf '\n%s\n' "redirection"
# ---------------------------------------------------------------------------
# Here strings were written into a pipe while nothing was reading yet, so
# anything past the ~64 KiB pipe buffer blocked the shell forever. They also
# leaked the write end when the write failed. Now materialised to a temp file.
expect "here string small"             $'hello here' 0 'cat <<< "hello here"'
expect "here string past pipe buffer"  $'70001'      0 'x=$(head -c 70000 /dev/zero | tr "\0" "x"); cat <<< "$x" | wc -c | tr -d " "'
expect "here string 100k"              $'100001'     0 'x=$(head -c 100000 /dev/zero | tr "\0" "x"); cat <<< "$x" | wc -c | tr -d " "'
expect "here string leaves no temp"    $'clean'      0 'cat <<< hi >/dev/null; ls /tmp/zish_herestr_* >/dev/null 2>&1 && echo dirty || echo clean'
# A numeric-fd redirect (`3>file`) must not clobber the shell's own stdin. The
# shell parked its fd backups at 3/4/5 via plain dup(); `true 3>file` then
# dup2'd the file onto fd 3 — the stdin backup — and the restore installed the
# write-only file as the shell's fd 0, so the next `read` got EOF. Backups now
# live at fd>=10 with close-on-exec. Fed 'hi' on stdin, read must still see it.
expect "fd redirect does not clobber stdin" $'got=hi' 0 'printf "hi\n" | { true 3>/tmp/zish_fdc_$$; read x; echo got=$x; }'
expect "high fd redirect does not clobber"  $'got=ok' 0 'printf "ok\n" | { true 4>/tmp/zish_fdc_$$ 5>/tmp/zish_fdd_$$; read x; echo got=$x; }'

# A heredoc must never write through a symlink planted in world-writable /tmp.
# The old scheme used a predictable name (/tmp/zish_heredoc_e_<ms>_1) opened
# with O_CREAT|O_TRUNC and no O_EXCL, so pre-planting a symlink to a victim
# file made the heredoc body overwrite it — a reliable arbitrary-file-write
# on a shared host. Spray the millisecond window (which clobbered the old code
# every run) and require the victim untouched. Fixed by random names + O_EXCL.
if selected "heredoc resists /tmp symlink attack"; then
    v=$(mktemp); printf 'SACRED' > "$v"
    now=$(date +%s%3N 2>/dev/null || echo 0)
    for d in $(seq 0 400); do ln -sf "$v" "/tmp/zish_heredoc_e_$((now+d))_1" 2>/dev/null; done
    (cd "$WORK" && "$ZISH" -c 'cat <<EOF >/dev/null
PWNED
EOF') >/dev/null 2>&1
    if [ "$(cat "$v")" = "SACRED" ]; then report_pass "heredoc resists /tmp symlink attack"
    else report_fail "heredoc resists /tmp symlink attack" "victim untouched" "victim overwritten" "arbitrary file write"; fi
    rm -f /tmp/zish_heredoc_e_* "$v"
fi
same_as_bash "heredoc still works"     'cat <<EOF
line1
line2
EOF'

# Heredocs were rewritten by a byte-level pre-pass over the raw command text
# before the lexer ran, so it had to re-derive quoting and line structure and
# got both wrong. Four consequences, all fixed 2026-08-19:
#   1. everything after the delimiter WORD on that line was silently dropped,
#      so `cat <<A >out` wrote to stdout and never created the file (exit 0),
#   2. the delimiter scan stopped only at whitespace, so `;`/`|` were absorbed
#      into the delimiter and it never matched,
#   3. only the first heredoc on a line was processed, the second leaked as
#      commands,
#   4. the `<<` scan was quote-blind, so a literal `<<` in a string hid the
#      real heredoc later in the script.
same_as_bash "heredoc then redirect"   'cat <<A >hd_out.txt
one
A
cat hd_out.txt'
same_as_bash "heredoc then pipe"       'cat <<A | tr a-z A-Z
one
A'
same_as_bash "heredoc then &&"         'cat <<A && echo tail_ran
one
A'
same_as_bash "heredoc then semicolon"  'cat <<A; echo tail
one
A'
same_as_bash "two heredocs one line"   'cat <<A ; cat <<B
one
A
two
B'
same_as_bash "literal << then heredoc" 'echo "lit << here"
cat <<E
body
E'
same_as_bash "<< inside single quotes" "echo 'a << b'"
same_as_bash "<< in comment"           '# a << b
echo ok'
same_as_bash "heredoc quoted delim"    "cat <<'E'
raw \$novar
E"

# ---------------------------------------------------------------------------
printf '\n%s\n' "lexer token buffer"
# ---------------------------------------------------------------------------
# switchToBuf @memcpy'd an already-over-length token into a 1024-byte array.
# A word longer than MAX_TOKEN_LENGTH followed by any backslash escape wrote
# out of bounds. Found by the PRNG sweep in src/fuzz.zig.
LONG=$(printf 'a%.0s' $(seq 1 1100))
expect "long token + escape"           $'ok' 0 "echo ${LONG}\\\\x >/dev/null; echo ok"
expect "long token plain"              $'ok' 0 "echo ${LONG} >/dev/null; echo ok"
expect "long quoted token"             $'ok' 0 "echo \"${LONG}\" >/dev/null; echo ok"
unset LONG

# The double buffer was rotated in startToken, i.e. once per *scan*, so a scan
# that emitted no token — a line continuation, a comment — consumed a rotation
# for nothing. buf_idx then came back around to the buffer still holding the
# last EMITTED token, and the parser holds one token of lookahead, so those
# bytes were still live. The word before the continuation was silently
# rewritten with the next word's leading bytes:
#
#     echo 'xaa' \        ->   Aaa A        (bash: xaa A)
#       "A"
#
# Rotation now happens per emitted token (rotateBuf), which is the invariant
# that actually matters: two consecutive emitted tokens never share a buffer.
same_as_bash "continuation keeps the quoted word"  $'echo \'xaa\' \\\n  "A"'
same_as_bash "continuation keeps the format word"  $'printf \'x%s\' \\\n  "A" "B"'
same_as_bash "continuation quoted both sides"      $'echo \'aaaa\' \\\n  \'bbbb\''
same_as_bash "continuation after many args"        $'echo a \'bb\' c \'dd\' \\\n  "ee"'
# and the continuation must still JOIN a word it splits
same_as_bash "continuation mid-word still joins"   $'echo aa\\\nbb'
same_as_bash "continuation inside quotes joins"    $'echo \'aa\\\nbb\''

# ---------------------------------------------------------------------------
printf '\n%s\n' "integer overflow in arithmetic"
# ---------------------------------------------------------------------------
# minInt/-1 has no representable quotient; @divTrunc there is illegal
# behaviour. fastParseI64 multiplied without checking, so a 19-digit literal
# overflowed. Both crashed a --release=safe build (what the Makefile ships).
same_as_bash "INT_MIN / -1 no crash"    'x=$(( -9223372036854775807 - 1 )); echo $(( x / -1 ))'
same_as_bash "INT_MIN %% -1 no crash"   'x=$(( -9223372036854775807 - 1 )); echo $(( x % -1 ))'
same_as_bash "INT_MIN literal wraps"    'echo $((9223372036854775808))'
expect "19-digit compare no crash"     $'no' 0 '[[ 9999999999999999999 -gt 1 ]] && echo yes || echo no'
expect "19-digit test no crash"        $'no' 0 'test 9999999999999999999 -gt 1 && echo yes || echo no'
# A failed arithmetic expansion is fatal to a non-interactive shell (bash), so
# `true` never runs and the status is 1 — it used to be a silent 0 here.
same_as_bash "division by zero is fatal" 'echo $(( 1 / 0 )) >/dev/null 2>&1; true'

# arithmetic that must keep working
same_as_bash "arith precedence"        'echo $(( 2 + 3 * 4 ))'
same_as_bash "arith negative"          'echo $(( -5 + 3 ))'
same_as_bash "arith comparison"        '[ 5 -gt 1 ] && echo yes || echo no'
same_as_bash "arith parens"            'echo $(( (2 + 3) * 4 ))'

# ---------------------------------------------------------------------------
printf '\n%s\n' "core semantics (differential vs bash)"
# ---------------------------------------------------------------------------
same_as_bash "pipeline 3 stages"       '/bin/echo hello | tr a-z A-Z | tr -d O'
same_as_bash "command substitution"    'x=$( /bin/echo sub ); echo got=$x'
# Command substitution captures via an unlinked temp file, single-threaded. The
# cases that broke earlier designs: >64KB output would deadlock a naive pipe
# (nothing drains while the shell waitpids), and nested substitution corrupted
# output when the buffered stdout writer pwrote at a stale offset into the
# seekable capture file. Both must match bash exactly.
same_as_bash "cmdsubst nested"         'echo "[$(echo $(echo deep))]"'
same_as_bash "cmdsubst nested x3"      'echo "[$(echo $(echo $(echo x)))]"'
expect "cmdsubst >64KB external"       $'200000' 0 'x=$(head -c 200000 /dev/zero | tr "\0" x); echo ${#x}'
expect "cmdsubst >64KB in-process"     $'319999' 0 'x=$(for i in $(seq 1 20000); do echo padding-padding; done); echo ${#x}'
expect "cmdsubst leaves no temp"       $'clean'  0 'x=$(echo hi); ls /tmp/zish_capture_* >/dev/null 2>&1 && echo dirty || echo clean'
same_as_bash "exit status propagates"  'false; echo $?'
same_as_bash "logical and/or"          'true && echo a; false || echo b'
same_as_bash "for loop"                'for i in 1 2 3; do echo $i; done'
same_as_bash "while loop"              'i=0; while [ $i -lt 3 ]; do echo $i; i=$(( i + 1 )); done'
same_as_bash "if elif else"            'if [ 1 -gt 2 ]; then echo a; elif [ 1 -gt 0 ]; then echo b; else echo c; fi'
same_as_bash "case statement"          'case foo in bar) echo no;; foo) echo yes;; esac'
same_as_bash "case quoted pipe literal" 'case "a|b" in "a|b") echo lit;; *) echo other;; esac'
same_as_bash "case real alternation a"  'case a in a|b|c) echo m;; *) echo n;; esac'
same_as_bash "case real alternation c"  'case c in a|b|c) echo m;; *) echo n;; esac'
same_as_bash "case quoted no match"     'case "x" in a|b) echo m;; *) echo n;; esac'
same_as_bash "case quoted space literal" 'case "a b" in "a b") echo sp;; *) echo no;; esac'
same_as_bash "case unquoted glob"       'case foo in f*) echo glob;; *) echo no;; esac'
same_as_bash "case alternation with unquoted branch match" 'case bar in a|b|bar) echo m;; *) echo n;; esac'
same_as_bash "param expansion default" 'echo ${undefined_var-fallback}'
same_as_bash "param expansion length"  'x=hello; echo ${#x}'
same_as_bash "param substring"         'x=hello; echo ${x:1:3}'
same_as_bash "quoting preserves space" 'echo "a   b"'
same_as_bash "single quotes literal"   'echo '"'"'$notavar'"'"''
same_as_bash "redirect to file"        'echo written > out.txt; cat out.txt'
same_as_bash "append to file"          'echo a > f.txt; echo b >> f.txt; cat f.txt'
same_as_bash "here string"             'cat <<< "here"'
same_as_bash "function definition"     'f() { echo in_func; }; f'
same_as_bash "positional in function"  'f() { echo $1; }; f arg1'
same_as_bash "nested subshell value"   'echo $( echo $( echo deep ) )'

# --- one escape decoder: echo -e (fast path + builtin), printf format, %b ---
# The three copies had drifted: the echo builtin (hit when an arg contains
# ${...}) knew only \n \t \r \0, so `echo -e "\a"` beeped but
# `echo -e "${x}\a"` printed a literal \a. One decoder now serves all of them.
same_as_bash "echo -e full escape set"    "echo -e '\a\b\t\n\r\v\f\e\\\\'"
same_as_bash "echo -e via variable"       'x=pre; echo -e "${x}\t\a\x41\0101"'
same_as_bash "echo -e backslash-c stops"  "echo -e 'a\cb c'"
same_as_bash "echo -e \\c via variable"   'x=pre; echo -e "${x}a\cb c"'
same_as_bash "echo without -e is literal" "echo '\a\t\n'"
same_as_bash "echo no -e via variable"    'x=lit; echo "${x}\a\t"'
same_as_bash "printf %b escape set"       'printf "%b" "\a\t\x41"'
same_as_bash "printf %b \\c aborts all"   'printf "%b-" "a\cb" "x"; printf end'
same_as_bash "printf fmt unknown escape"  'printf "\q\e\x4Z"'
same_as_bash "printf fmt vs %b octal"     'printf "\101Z \0101Z"; printf "%b" "\101Z \0101Z"'
same_as_bash "echo -e octal + hex edges"  'echo -e "\0101Z \101Z \x4Z \xgZ \08Z \0400Z"'

# --- one word-expansion pipeline: for-loop words expand before iteration ---
# bash expands the ENTIRE for-word list before the first iteration; pzish used
# to expand lazily per word, so a body mutating a variable used in a LATER
# word iterated over the wrong values.
same_as_bash "for words expand up front"  'v=x; for w in $v ${v}2; do v=CHANGED; printf "%s " "$w"; done'
same_as_bash "for brace expansion"        'for w in a{1,2} b; do printf "%s " "$w"; done'
same_as_bash "for glob words"             'mkdir -p g && touch g/a.zz g/b.zz; for f in g/*.zz; do printf "%s " "$f"; done'

# --- glob with a wildcard before the last '/' ---
# expandSimpleGlob split the pattern at its last slash and opened the directory
# half literally. `*/main.zig` looked for a directory named `*`, found nothing,
# and the pattern came back unexpanded. Now expanded one component at a time.
same_as_bash "glob middle component"      'mkdir -p gm/a gm/b && touch gm/a/x.t gm/b/x.t gm/b/y.t; echo gm/*/x.t'
same_as_bash "glob two wild components"   'mkdir -p gm/a gm/b && touch gm/a/x.t gm/b/y.t; echo gm/*/*.t'
same_as_bash "glob trailing slash = dirs" 'mkdir -p gt/d1 gt/d2 && touch gt/f; echo gt/*/'
same_as_bash "glob literal tail missing"  'mkdir -p gm/a; echo gm/*/nosuch'
same_as_bash "glob absolute middle wild"  'mkdir -p ga/a ga/b && touch ga/a/x ga/b/x; echo "$PWD"/ga/*/x'
same_as_bash "glob leading // kept"       'mkdir -p ga/a && touch ga/a/x; echo /"$PWD"/ga/*/x'
# `**` kept the '/' on its suffix, so `**/z.t` compared "/z.t" against
# filenames and never matched. bash needs globstar for this, so pin it.
expect "glob ** recursive"                'gr/a/b/z.t gr/z.t' 0 'mkdir -p gr/a/b && touch gr/a/b/z.t gr/z.t; echo gr/**/z.t'
# --- set -f / set -o noglob: pathname expansion is switchable ---
# pzish rejected both forms (`set: invalid option: -f`, `set: unknown option:
# noglob`), so a script could not turn globbing off at all, and `$-` never
# carried `f`. bash pins both the option and its effect on expansion.
same_as_bash "noglob -f stops globbing"    'mkdir -p ng && touch ng/a.zz ng/b.zz; set -f; echo ng/*.zz; set +f; echo ng/*.zz'
same_as_bash "noglob -o long form"         'mkdir -p ng2 && touch ng2/a.zz; set -o noglob; echo ng2/*.zz; set +o noglob; echo ng2/*.zz'
same_as_bash "noglob literal for-words"    'mkdir -p ng3 && touch ng3/a.zz; set -f; for f in ng3/*.zz; do echo "$f"; done'
same_as_bash "noglob stays in its subshell" 'mkdir -p ng4 && touch ng4/a.zz; ( set -f; echo ng4/*.zz ); echo ng4/*.zz'
same_as_bash "noglob shows f in \$-"       'set -f; case $- in *f*) echo on;; *) echo off;; esac'
same_as_bash "noglob cleared from \$-"     'set -f; set +f; case $- in *f*) echo on;; *) echo off;; esac'
same_as_bash "noclobber shows C in \$- (#112)" 'set -C; case $- in *C*) echo on;; *) echo off;; esac; set +C; case $- in *C*) echo on;; *) echo off;; esac'
same_as_bash "for custom IFS split"       'IFS=:; for x in a:b:c; do printf "[%s]" "$x"; done'
same_as_bash "for quoted word one field"  'for x in "a b" c; do printf "[%s]" "$x"; done'
same_as_bash "for empty word list"        'for x in; do echo no; done'
same_as_bash "for escaped dollar literal" 'for x in \$HOME; do echo "$x"; done'
same_as_bash "for cmdsubst split + break" 'for x in $(echo a b) lit; do printf "[%s]" "$x"; done'
same_as_bash "for continue N"             'for i in 1 2 3; do for j in a b; do continue 2; done; echo "$i"; done'

# --- `-` builtin: use-after-free ---
# It printed OLDPWD *after* setVar had freed the buffer the slice pointed into,
# so the path came out as garbage bytes (the directory change itself was fine).
expect "- builtin prints old dir"         "$(printf '/tmp\n/tmp')" 0 'cd /tmp; cd /usr; -; pwd'
same_as_bash "cd keeps logical PWD through symlink" 'mkdir -p lt/real/sub; ln -s real lt/link; cd lt/link; pwd; cd ..; pwd'
same_as_bash "for nested same variable"   'for x in 1 2; do for x in a b; do printf %s "$x"; done; printf "[%s]" "$x"; done'

# Redirections applied to a COMPOUND command (while/for/if/brace/subshell).
# Regression: the parser attached redirects to simple commands only, so the
# canonical `while read x; do ..; done < file` idiom was a parse error.
same_as_bash "while-read redir from file"  'printf "1 2\n3 4\n" > rf.$$; while read -r a b; do printf "%s+%s " "$a" "$b"; done < rf.$$; rm -f rf.$$'
same_as_bash "while-read count from file"  'printf "a\nb\nc\n" > rc.$$; n=0; while read -r x; do n=$((n+1)); done < rc.$$; echo $n; rm -f rc.$$'
same_as_bash "for redir stdin from file"   'printf "z\n" > rf2.$$; for i in 1 2; do printf "%s " "$i"; done < rf2.$$; rm -f rf2.$$'
same_as_bash "if redir stdin from file"    'printf "x\n" > ri.$$; if true; then cat; fi < ri.$$; rm -f ri.$$'
same_as_bash "brace group redir in"        'printf "one\ntwo\n" > rb.$$; { read -r a; read -r b; } < rb.$$; echo "$a|$b"; rm -f rb.$$'
same_as_bash "for redir stdout to file"    'for i in a b c; do echo "$i"; done > ro.$$; cat ro.$$; rm -f ro.$$'
same_as_bash "subshell redir in"           'printf "hi\n" > rs.$$; ( cat ) < rs.$$; rm -f rs.$$'
same_as_bash "[[ ]] with redirect"         '[[ -n x ]] 2>/dev/null && echo yes'
same_as_bash "(( )) with redirect"         '(( 1 + 1 )) 2>/dev/null && echo ok'
same_as_bash "[[ ]] redirect stdout rc"    '[[ -f /nonexistent ]] > /dev/null; echo rc=$?'

# `for x` with no list iterates over "$@" as a QUOTED expansion (each positional
# one field), not a literal word that leaks the quote characters.
same_as_bash "for no-list over quoted \$@" 'set -- "x y" z; for i; do echo "[$i]"; done'
same_as_bash "for no-list simple"          'set -- a b c; for i; do printf "%s." "$i"; done'
same_as_bash "for no-list no-semicolon"    'set -- "a b" "c d"; for i do echo "<$i>"; done'

# `builtin` / `command` were broken stubs (builtin echo -> silent success 0;
# command echo -> exit 127). `command` must bypass a shadowing function/alias.
same_as_bash "builtin runs a builtin"      'builtin echo hi'
same_as_bash "builtin unknown fails"       'builtin nosuchbuiltin 2>/dev/null; echo rc=$?'
same_as_bash "command -v builtin"          'command -v echo'
same_as_bash "command -v missing rc"       'command -v nosuchcmd_zzz; echo rc=$?'
same_as_bash "command -v function"         'f() { :; }; command -v f'
same_as_bash "command runs echo"           'command echo hi'
same_as_bash "command bypasses function"   'echo() { echo NOPE; }; command echo real'

# --- POSIX ENOEXEC: an executable file that is not an executable image ---
# A file that exists and is executable but is not a valid executable image —
# no shebang, or a shebang naming something that is itself not executable —
# must be interpreted by the shell itself, arguments and $0 passed through.
# pzish exec'd it, got ENOEXEC, exited 127 and reported "command not found" for
# a file the user can see, while bash ran it.
same_as_bash "ENOEXEC no-shebang script runs" 'printf "echo noshebang\n" > nb.$$; chmod +x nb.$$; ./nb.$$; rm -f nb.$$'
# `$0` and the arguments reach the interpreted script; the file name is fixed
# because a `$$` suffix would print a pid and make the two shells' output
# differ for the wrong reason.
same_as_bash "ENOEXEC gets args and \$0"   'printf "echo \"[\$0][\$1][\$#]\"\n" > enoexec_args.sh; chmod +x enoexec_args.sh; ./enoexec_args.sh A B; rm -f enoexec_args.sh'
same_as_bash "ENOEXEC exit status kept"    'printf "exit 3\n" > ne.$$; chmod +x ne.$$; ./ne.$$; echo rc=$?; rm -f ne.$$'
# `ip.$$` is executable but only text, so the kernel rejects the shebang with
# ENOEXEC — the same fallback, reached through a shebang line.
same_as_bash "ENOEXEC unusable shebang"    'printf "echo inner\n" > ip.$$; chmod +x ip.$$; printf "#!%s/ip.$$\necho outer\n" "$PWD" > un.$$; chmod +x un.$$; ./un.$$; rm -f ip.$$ un.$$'
# The fallback must not swallow what it is not for: a valid shebang still
# execs, and a path that does not exist is still a missing command (127).
same_as_bash "shebang still execs"         'printf "#!/bin/sh\necho shebang\n" > sb.$$; chmod +x sb.$$; ./sb.$$; rm -f sb.$$'
# A binary is not a shell script either: parsing its bytes reported a syntax
# error for something that was never shell syntax. bash refuses it (126).
same_as_bash "binary executable refused"   'printf "ELF\0\0\0\0\0\0\0" > binb.$$; chmod +x binb.$$; ./binb.$$; echo rc=$?; rm -f binb.$$'
same_as_bash "missing command stays 127"   './nosuch_cmd_zz 2>/dev/null; echo $?'

# Builtin diagnostics go to stderr (bash parity): 2>/dev/null silences them and
# command substitution does not capture them.
same_as_bash "cd error to stderr"          'cd /nonexistent_zish 2>/dev/null; echo done'
same_as_bash "cd error not captured"       'x=$(cd /nope_zish 2>/dev/null); echo "x=[$x]"'
same_as_bash "type error to stderr"        'type nosuchcmd_zz 2>/dev/null; echo rc=$?'
same_as_bash "kill bad signal to stderr"   'kill -NOPE 1 2>/dev/null; echo rc=$?'

# `source file a b c` sets $1..$#/$# for the script then restores the caller's
# positionals; with no args the caller's are left untouched (was: leaked forever,
# $# never updated).
same_as_bash "source args set + restore"   'printf "echo s:\$1,\$#\n" > sc; set -- a b; source ./sc X Y Z; echo a:$1,$#; rm -f sc'
same_as_bash "source no-args keeps caller"  'printf "echo s:\$1,\$#\n" > sc2; set -- keep1 keep2; source ./sc2; echo a:$1,$#; rm -f sc2'

# printf: precision was discarded (%.2f -> 3.141590), %c parsed numbers, %q
# emitted backslash-newline (line continuation, no round-trip).
same_as_bash "printf %.2f precision"       'printf "%.2f\n" 3.14159'
same_as_bash "printf %.0f"                  'printf "%.0f\n" 3.7'
same_as_bash "printf %8.2f width"          'printf "%8.2f|\n" 3.1'
same_as_bash "printf %.3e"                 'printf "%.3e\n" 31415.9'
same_as_bash "printf %c is first byte"     'printf "[%c]\n" 65'
same_as_bash "printf %q space"             "printf '%q\n' 'hello world'"
same_as_bash "printf %q newline"           'printf "%q\n" "$(printf "a\nb")"'
same_as_bash "printf %q metachars"         "printf '%q\n' 'a|b;c'"
same_as_bash "exec passes exported var"   'export ZQ=hi; exec printenv ZQ'
same_as_bash "exec fd dup persists to read"  'printf "gate\n" | { exec 9>&0 8>&1 0</dev/null; read -r x <&9; echo got=$x; }'
# Save stdout on fd 3 before redirecting: cat-ing the redirected file while
# stdout still points at it creates a self-copy feedback loop that fills /tmp
# (fatal on DragonFly's 487M tmpfs).
same_as_bash "exec redirect persists for session" 'exec 3>&1 >/tmp/zish_exec_out_$$; echo line1; echo line2; exec 1>&3 3>&-; cat /tmp/zish_exec_out_$$; rm -f /tmp/zish_exec_out_$$'

# Export tracking: a plain assignment is shell-local and must NOT leak into a
# child's environment (it did — every shell variable, incl. secrets, was
# exported). Only `export`ed names, inherited env vars, and prefix assignments
# reach children.
same_as_bash "unexported var not in env"   'SECRETX=hunter2; env | grep "^SECRETX=" || echo hidden'
same_as_bash "exported var in env"         'export PUBX=yes; env | grep "^PUBX="'
same_as_bash "export bare marks existing"  'VX=1; export VX; env | grep "^VX="'
same_as_bash "prefix assign exported"      'FOO=pre printenv FOO'
same_as_bash "prefix assign not persisted"  'FOO=pre printenv FOO >/dev/null; echo "[${FOO:-unset}]"'
same_as_bash "prefix assign in pipeline"   'FOO=pre printenv FOO | cat'
same_as_bash "prefix + export both in env"  'export PX=1; FOO=2 env | grep -E "^(PX|FOO)=" | sort'

# kill accepted only 7 hand-listed signal names (kill -USR1 failed); now every
# name resolves through the shared Signal enum.
same_as_bash "kill -USR1 self exit code"   'kill -USR1 $$; echo SURVIVED'
same_as_bash "kill -SIGHUP prefix form"    'kill -SIGHUP $$; echo SURVIVED'
same_as_bash "kill -0 existence check"     'kill -0 $$; echo rc=$?'
same_as_bash "kill bad signal spec rc"     'kill -NOPESIG 1 2>/dev/null; echo rc=$?'

# A failed redirect (bad fd `>&9`, unwritable target) fails THAT command with
# exit 1 and continues — it must not abort the shell (it used to panic on an
# unreachable in dup2). stderr suppressed: only exit-code + continuation compared.
same_as_bash "bad fd redirect no crash"    'echo hi >&9 2>/dev/null; echo after=$?'
same_as_bash "bad dir redirect fails cmd"  'echo x > /noexist_zzq/f 2>/dev/null; echo after=$?'

# A child killed by a signal reports $?=128+signo, not a bare exit code. The
# foreground reap and the `fg` wait now share one decoder (jobs.decodeStatus).
same_as_bash "signaled child exit 130"     'sh -c "kill -INT \$\$"; echo rc=$?'
same_as_bash "signaled child exit 137"     'sh -c "kill -KILL \$\$"; echo rc=$?'

# fg/bg/disown/wait indexed spec[0] unchecked; an empty jobspec (fg "") was an
# out-of-bounds panic. One parseJobSpec owner makes it a clean error.
same_as_bash "fg empty jobspec no crash"   'fg "" 2>/dev/null; echo alive'
same_as_bash "bg empty jobspec no crash"   'bg "" 2>/dev/null; echo alive'
same_as_bash "disown empty jobspec"        'disown "" 2>/dev/null; echo alive'

# `read` builtin: the seekable fast path (block read + lseek-back) must be
# byte-for-byte identical to the byte path and to bash. The critical invariant
# is that read consumes EXACTLY one line — a following reader sees the rest.
same_as_bash "read then cat remainder"     'printf "L1\nL2\nL3\n" > rr.$$; { read -r a; echo "first=$a"; cat; } < rr.$$; rm -f rr.$$'
same_as_bash "read x2 then cat remainder"  'printf "L1\nL2\nL3\n" > rr2.$$; { read -r a; read -r b; echo "$a/$b"; cat; } < rr2.$$; rm -f rr2.$$'
same_as_bash "read partial last line rc"   'printf "a\nb" > rp.$$; while read -r x; do echo "got:$x"; done < rp.$$; echo "rc-loop-done"; rm -f rp.$$'
same_as_bash "read blank lines preserved"  'printf "a\n\nb\n" > rbl.$$; while read -r x; do echo "<$x>"; done < rbl.$$; rm -f rbl.$$'
same_as_bash "read empty file rc"          ': > re.$$; if read -r x < re.$$; then echo yes; else echo no; fi; rm -f re.$$'
same_as_bash "read multi-var last rest"    'printf "one two three four\n" > rmv.$$; read -r a b c < rmv.$$; echo "$a|$b|$c"; rm -f rmv.$$'
same_as_bash "read from pipe (byte path)"  'printf "p1\np2\n" | while read -r x; do echo "got:$x"; done'
# Growable line buffer: a line longer than one 4KB block must read whole (was
# truncated at 4095 before LineReader) and leave the fd correctly positioned.
same_as_bash "read long line (>4KB)"       'head -c 5000 /dev/zero | tr "\0" A > rlong; echo >> rlong; echo tail >> rlong; read -r x < rlong; echo "${#x}"; rm -f rlong'
same_as_bash "read long line then next"    'head -c 5000 /dev/zero | tr "\0" A > rlong2; echo >> rlong2; echo tail >> rlong2; { read -r x; read -r y; echo "$y"; } < rlong2; rm -f rlong2'

# mapfile / readarray share the LineReader owner. Verify the array semantics and
# that -n early-stop reconciles the fd (a later reader sees the unread lines).
same_as_bash "mapfile -t basic"            'printf "l1\nl2\nl3\n" > mf.$$; mapfile -t a < mf.$$; printf "%s\n" "${a[@]}"; echo "n=${#a[@]}"; rm -f mf.$$'
same_as_bash "mapfile keeps delimiter"     'printf "l1\nl2\n" > mf2.$$; mapfile a < mf2.$$; printf "[%s]" "${a[@]}"; rm -f mf2.$$'
same_as_bash "mapfile -n limit"            'printf "l1\nl2\nl3\n" > mf3.$$; mapfile -n 2 -t a < mf3.$$; echo "${#a[@]}:${a[0]}:${a[1]}"; rm -f mf3.$$'
same_as_bash "mapfile -s skip"             'printf "l1\nl2\nl3\n" > mf4.$$; mapfile -s 1 -t a < mf4.$$; printf "%s," "${a[@]}"; rm -f mf4.$$'
same_as_bash "mapfile partial last line"   'printf "p\nq" > mf5.$$; mapfile -t a < mf5.$$; echo "${#a[@]}:${a[1]}"; rm -f mf5.$$'
same_as_bash "mapfile -n then read rest"   'printf "l1\nl2\nl3\nl4\n" > mf6.$$; { mapfile -n 2 -t two; cat; } < mf6.$$; rm -f mf6.$$'

# Fast-path caps must FALL BACK to the full path, never silently truncate.
same_as_bash "[ ] beyond 8 args"           '[ a = b -o c = d -o e = e ] && echo yes || echo no'
same_as_bash "[ ] many -a args"            '[ a = a -a b = b -a c = c -a d = d ] && echo y || echo n'
same_as_bash "echo 17 args"                'echo a1 a2 a3 a4 a5 a6 a7 a8 a9 a10 a11 a12 a13 a14 a15 a16 a17'
same_as_bash "echo long quoted arg"        'echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
# -x / -g / -k on a FIFO must not open (open blocks forever) — use a real path.
same_as_bash "[ -x on non-exec file"       '[ -x /etc/hostname ] && echo yes || echo no'
# The FIFO itself: old pzish hung here (open with no writer blocks); harness
# timeout makes a regression fail red. bash and fixed pzish both return 1 fast.
same_as_bash "[ -x fifo no hang"           'mkfifo hangfifo; [ -x hangfifo ]; echo $?; rm -f hangfifo'

# Portable stat path (compat.posix.statPath): -ef/-O/-G/-nt/-ot/-L must follow
# the same device/inode/owner/mtime/mode fields on Linux and BSD/macOS.
same_as_bash "[ -ef same file"             'f=ef.$$; : > $f; [ $f -ef $f ] && echo same || echo diff; rm -f $f'
same_as_bash "[ -ef symlink target"        'f=efl.$$; : > $f; ln -s $f l$f; [ $f -ef l$f ] && echo same || echo diff; rm -f $f l$f'
same_as_bash "[ -L symlink and plain file" 'f=lnk.$$; : > $f; ln -s $f l$f; [ -L l$f ] && echo link || echo no; [ -L $f ] && echo link || echo no; rm -f $f l$f'
same_as_bash "[ -O and -G own file"        'f=own.$$; : > $f; [ -O $f ] && echo owner || echo not; [ -G $f ] && echo group || echo not; rm -f $f'
same_as_bash "[ -nt and -ot mtimes"        'f=nt.$$; : > $f; touch -t 202001010000 $f; g=nt2.$$; : > $g; touch -t 202101010000 $g; [ $g -nt $f ] && echo nt || echo no; [ $f -ot $g ] && echo ot || echo no; rm -f $f $g'

# Argument and construct counts are bounded by the input, not by a constant.
# These three were real: a 256-slot argv silently dropped the tail of a large
# expansion, and the same 256 was a parse-time cap — so a 300-argument command
# failed with `TooManyChildren` and a 300-command script with `TooManyCommands`.
# `ls` here is external, so it exercises the exec path (not a shell builtin).
same_as_bash "300-arg expansion"           'i=0; while [ $i -lt 300 ]; do set -- "$@" "a$i"; i=$((i+1)); done; /bin/echo "$@" | wc -w'
same_as_bash "300 files matched by glob"   'rm -rf many.zz; mkdir -p many.zz; i=0; while [ $i -lt 300 ]; do : > many.zz/f$i; i=$((i+1)); done; ls many.zz/* | wc -l; rm -rf many.zz'
same_as_bash "300-arg literal command"     'f=big.$$; printf "/bin/echo" > $f; i=0; while [ $i -lt 300 ]; do printf " a%s" "$i" >> $f; i=$((i+1)); done; printf "\n" >> $f; . ./$f | wc -w; rm -f $f'
same_as_bash "300-command script"          'f=cmds.$$; i=0; while [ $i -lt 300 ]; do printf "v=%s\n" "$i" >> $f; i=$((i+1)); done; printf "echo ok\n" >> $f; . ./$f; rm -f $f'
# An empty case arm is a legal no-op in bash and dash; pzish rejected the whole
# script with `EmptyInput`. Only the case arm may be empty — an empty function,
# group, subshell, if, or loop body is a syntax error in bash too (verified).
same_as_bash "case empty arm"              'case a in a) ;; *) echo n ;; esac; echo ok'
same_as_bash "case arm newline then ;;"    'case a in
  a)
    ;;
  *) echo other ;;
esac
echo ok'
same_as_bash "case empty arm, esac-ended"  'case b in a) ;; b) echo hit ;; esac'

# printf: `*` takes its width (and precision) from the arguments. pzish parsed
# `%*` as an unknown conversion and then treated the following `s` as a literal,
# so `printf '[%*s]' 5 x` printed `[s][s]`. A negative width means left-justify
# with that magnitude, exactly as in C — not a huge width.
same_as_bash "printf star width"          "printf '[%*s]' 5 x"
same_as_bash "printf star left-justify"   "printf '[%-*s]' 5 x"
same_as_bash "printf star negative width" "printf '[%*s]' -5 x"
same_as_bash "printf star precision"      "printf '[%.*s]' 3 abcdef"
same_as_bash "printf star width+prec"     "printf '[%*.*s]' 8 3 abcdef"
same_as_bash "printf star zero-pad"       "printf '[%0*d]' 5 42"
same_as_bash "printf star no value arg"   "printf '[%*s]' 3"
same_as_bash "printf star chained"        "printf '[%*s|%*s]' 3 a 5 b"

# ---------------------------------------------------------------------------
printf '\n%s\n' "para feat"
# ---------------------------------------------------------------------------
# The parallel runner is a feat (separate binary), so it is only tested when
# staged (`make feats`). It fans jobs out N-at-a-time with per-job grouped
# output in input order, execs argv directly (no shell → no injection), and
# exits with the failure count.
PAR="$HOME/.zish/feats/standard/para/bin/para"
if [ -x "$PAR" ]; then
    got=$("$PAR" echo {} ::: a b c 2>/dev/null)
    [ "$got" = $'a\nb\nc' ] && report_pass "para: {} substitution + order" \
        || report_fail "para: {} substitution + order" "a|b|c" "$(echo "$got" | tr '\n' '|')" "grouped output"
    got=$(printf '%s\n' x y | "$PAR" echo got {} 2>/dev/null)
    [ "$got" = $'got x\ngot y' ] && report_pass "para: stdin items" \
        || report_fail "para: stdin items" "got x|got y" "$(echo "$got" | tr '\n' '|')" "stdin"
    # an item with metacharacters must stay one argument
    rm -f "$WORK/PWNED"
    "$PAR" echo ::: "z;touch $WORK/PWNED" >/dev/null 2>&1
    [ -e "$WORK/PWNED" ] && report_fail "para: no shell injection" "no file" "item executed" "injection" \
        || report_pass "para: no shell injection"
    # exit status = number of failed jobs
    "$PAR" sh -c 'exit 0' ::: 1 2 3 >/dev/null 2>&1
    [ $? -eq 0 ] && report_pass "para: exit 0 when all succeed" \
        || report_fail "para: exit 0 when all succeed" "0" "$?" "exit status"
    "$PAR" sh -c 'test {} -eq 0' ::: 0 1 1 >/dev/null 2>&1
    [ $? -eq 2 ] && report_pass "para: exit = failure count" \
        || report_fail "para: exit = failure count" "2" "$?" "exit status"
    # -n N batches items per command, matching xargs -n exactly
    got=$(seq 1 5 | "$PAR" -n 2 echo 2>/dev/null)
    want=$(seq 1 5 | xargs -n 2 echo 2>/dev/null)
    [ "$got" = "$want" ] && report_pass "para: -n matches xargs -n" \
        || report_fail "para: -n matches xargs -n" "$(echo "$want" | tr '\n' '|')" "$(echo "$got" | tr '\n' '|')" "batching"
    # {} with -n>1 is rejected, not silently wrong
    "$PAR" -n 2 echo {} ::: a b c >/dev/null 2>&1
    [ $? -eq 2 ] && report_pass "para: {} with -n>1 rejected" \
        || report_fail "para: {} with -n>1 rejected" "exit 2" "$?" "ambiguous combo"
    # no leftover temp files
    ls /tmp/.pzish-para-* >/dev/null 2>&1 \
        && report_fail "para: no leftover temp" "clean" "temp left" "cleanup" \
        || report_pass "para: no leftover temp"
else
    SKIP=$((SKIP + 8))
fi

# ---------------------------------------------------------------------------
printf '\n%s\n' "script feat dependencies"
# ---------------------------------------------------------------------------
# A script declares the feats it needs in its leading comment block
# (`# zish-deps: web calc`). The line is a comment, so bash — and any pzish
# older than this — ignores it; pzish resolves it and refuses to run the script
# when a dependency does not. Only the leading block counts, so a directive in
# the body, or inside a heredoc, is data.
#
# The registry is per-case (ZISH_FEAT_PATH replaces the search roots), so it
# cannot be exported for the suite: a global override would change what the
# feat cases above resolve.
DEPS_REG="$WORK/feats"
# $ZISH is already absolute (resolved at the top of the suite).
DEPS_ZISH=$ZISH
mkdir -p "$DEPS_REG/standard/web/bin" "$DEPS_REG/standard/calc/bin" \
         "$DEPS_REG/standard/broken/bin" "$DEPS_REG/extra/untrusted/bin"
for f in web calc broken; do
    printf 'name = "%s"\ntier = "standard"\nversion = "1.0.0"\nhelp = "mock"\n' "$f" \
        > "$DEPS_REG/standard/$f/feat.toml"
done
printf '#!/bin/sh\necho web-ran\n'  > "$DEPS_REG/standard/web/bin/web"
printf '#!/bin/sh\necho calc-ran\n' > "$DEPS_REG/standard/calc/bin/calc"
printf '#!%s\n# zish-deps: nosuchfeat\necho BIN-RAN\n' "$DEPS_ZISH" > "$DEPS_REG/standard/broken/bin/broken"
printf 'name = "untrusted"\ntier = "extra"\nversion = "1.0.0"\nhelp = "mock"\n' \
    > "$DEPS_REG/extra/untrusted/feat.toml"
printf '#!/bin/sh\necho untrusted-ran\n' > "$DEPS_REG/extra/untrusted/bin/untrusted"
chmod +x "$DEPS_REG"/standard/*/bin/* "$DEPS_REG"/extra/*/bin/*

# Every payload carries this build's shebang and the exec bit: the cases run
# them as commands (`./deps-x.zish`), which is how a deployed feat is invoked
# and what puts pzish in the path at all. The `enoexec` pair deliberately has
# *no* shebang, to exercise pzish's own ENOEXEC fallback.
SHEBANG="#!$DEPS_ZISH"
printf '%s\n# zish-deps: web calc\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-ok.zish"
printf '%s\n# zish-deps: web nosuchfeat\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-missing.zish"
printf '%s\n# zish-deps: extra/untrusted\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-extra.zish"
printf '%s\n# zish-deps: standard/web, calc\n# zish-deps: web  # trailing prose\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-forms.zish"
printf '%s\n# zish-deps: web  # prose, not a name\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-comment.zish"
printf '%s\necho BODY-RAN\n# zish-deps: nosuchfeat\n' "$SHEBANG" > "$WORK/deps-body.zish"
printf '%s\necho BODY-RAN\ncat <<%s\n# zish-deps: alsoNosuch\n%s\n' "$SHEBANG" "'INNER'" "'INNER'" > "$WORK/deps-heredoc.zish"
printf '%s\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-none.zish"
printf 'echo BODY-RAN\n' > "$WORK/deps-enoexec-noshebang.zish"
printf '# zish-deps: nosuchfeat\necho BODY-RAN\n' > "$WORK/deps-enoexec-missing.zish"
cat > "$WORK/deps-heredoc.zish" <<EOF
$SHEBANG
echo BODY-RAN
cat <<'INNER'
# zish-deps: alsoNosuch
INNER
EOF
printf '%s\n# zish-dep: web\necho BODY-RAN\n' "$SHEBANG" > "$WORK/deps-typo.zish"
printf '%s\necho BODY-RAN\n# zish-dep: web\n' "$SHEBANG" > "$WORK/deps-typo-body.zish"
chmod +x "$WORK"/deps-*.zish

# Case runners for this section. `expect` shares the suite's environment, and
# these need ZISH_FEAT_PATH set per case, with stderr kept: a refusal is
# diagnosed there. `deps_run` pins exact stdout + status; `deps_refuse` pins a
# non-zero status, a stderr diagnostic, and — the assertion that matters — that
# the script body never ran.
deps_run() { # NAME WANT_OUT WANT_STATUS WANT_ERR SCRIPT
    local name="$1" want_out="$2" want_status="$3" want_err="$4" script="$5"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }

    local out err status
    out=$(cd "$WORK" && ZISH_FEAT_PATH="$DEPS_REG" timeout 10 "$DEPS_ZISH" -c "$script" 2>"$WORK/deps.err")
    status=$?
    err=$(cat "$WORK/deps.err")
    if [ "$out" != "$want_out" ] || [ "$status" != "$want_status" ]; then
        report_fail "$name" "$want_out (status $want_status)" "$out (status $status)" "stderr: $err"
    elif [ -n "$want_err" ]; then
        case "$err" in
            *"$want_err"*) report_pass "$name" ;;
            *) report_fail "$name" "stderr contains: $want_err" "$err" "script: $script" ;;
        esac
    else
        report_pass "$name"
    fi
}

deps_refuse() { # NAME WANT_STATUS WANT_ERR ABSENT SCRIPT
    local name="$1" want_status="$2" want_err="$3" absent="$4" script="$5"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }

    local out err status
    out=$(cd "$WORK" && ZISH_FEAT_PATH="$DEPS_REG" timeout 10 "$DEPS_ZISH" -c "$script" 2>"$WORK/deps.err")
    status=$?
    err=$(cat "$WORK/deps.err")
    if [ "$status" != "$want_status" ]; then
        report_fail "$name" "status $want_status" "status $status" "stdout: $out / stderr: $err"
        return
    fi
    case "$err" in
        *"$want_err"*) ;;
        *) report_fail "$name" "stderr contains: $want_err" "$err" "script: $script"; return ;;
    esac
    case "$out" in
        *"$absent"*) report_fail "$name" "body did not run" "body ran" "stdout: $out" ;;
        *) report_pass "$name" ;;
    esac
}

deps_run   "deps: resolvable runs"     $'BODY-RAN' 0 ''                  './deps-ok.zish'
deps_refuse "deps: missing refuses"    127 'missing feat dependency: nosuchfeat' BODY-RAN './deps-missing.zish'
deps_refuse "deps: extra refused"      127 'extra feat dependency'              BODY-RAN './deps-extra.zish'
deps_run   "deps: qualified and comma" $'BODY-RAN' 0 ''                  './deps-forms.zish'
deps_run   "deps: trailing comment"    $'BODY-RAN' 0 ''                  './deps-comment.zish'
deps_run   "deps: body ignored"        $'BODY-RAN' 0 ''                  './deps-body.zish'
deps_run   "deps: heredoc ignored"     $'BODY-RAN\n# zish-deps: alsoNosuch' 0 '' './deps-heredoc.zish'
deps_run   "deps: none is a no-op"     $'BODY-RAN' 0 ''                  './deps-none.zish'
deps_run   "deps: enoexec ok"          $'BODY-RAN' 0 ''                  './deps-enoexec-noshebang.zish'
deps_refuse "deps: enoexec fallback"   127 'missing feat dependency'    BODY-RAN './deps-enoexec-missing.zish'
deps_refuse "deps: script mode"        127 'missing feat dependency'    BODY-RAN "$DEPS_ZISH ./deps-missing.zish"
deps_refuse "deps: feat run pre-checks" 127 'missing feat dependency: nosuchfeat' BIN-RAN 'feat run broken'
deps_run "deps: report resolved" \
    $'standard\tweb\t'"$DEPS_REG"$'/standard/web/bin/web\nstandard\tcalc\t'"$DEPS_REG"$'/standard/calc/bin/calc' 0 '' "feat deps $WORK/deps-ok.zish"
deps_run "deps: report missing" \
    $'standard\tweb\t'"$DEPS_REG"$'/standard/web/bin/web\n-\tnosuchfeat\tmissing' 1 '' "feat deps $WORK/deps-missing.zish"
deps_run "deps: report no deps"        ''          0   ''                "feat deps $WORK/deps-none.zish"
deps_run "deps: report stdin" \
    $'standard\tweb\t'"$DEPS_REG"$'/standard/web/bin/web\nstandard\tcalc\t'"$DEPS_REG"$'/standard/calc/bin/calc' 0 '' "cat $WORK/deps-ok.zish | feat deps -"
# The runtime probe: resolves and answers with the exit status; it never execs
# what it resolved (a `web-ran` on stdout would be the bug).
deps_run   "deps: need resolves"       ''          0   ''                'feat need web calc'
deps_run   "deps: need usage"          ''          2   ''                'feat need'
deps_refuse "deps: need missing"       127 'missing feat dependency'    'web-ran' 'feat need web nosuchfeat'
deps_refuse "deps: need extra refused" 127 'extra feat dependency'      'untrusted-ran' 'feat need extra/untrusted'
# The one silent failure a declaration has: a typo reading as "no deps".
deps_refuse "deps: unknown directive"   127 'unknown zish directive'    BODY-RAN './deps-typo.zish'
deps_run   "deps: unknown in body ok"   $'BODY-RAN' 0 ''                './deps-typo-body.zish'
deps_run   "deps: report unknown"       $'!\tzish-dep: web\tunknown' 1 '' "feat deps $WORK/deps-typo.zish"

# words and assignments after a redirection (POSIX cmd_prefix/cmd_suffix
# interleave redirects; the parser used to stop the command at the first one)
same_as_bash "word after redirect"          'echo a 2>/dev/null b'
same_as_bash "k=v arg after redirect"       'echo a 2>/dev/null b=c --include=*.ts'
same_as_bash "assignment after prefix redir" 'x=1 >/dev/null y=2; echo $x $y'
same_as_bash "redirect before command word" '>f echo hi; cat f; rm f'
same_as_bash "redirect-only command"        '>g; test -f g && echo made; rm g'
same_as_bash "redirect order with words"    'ls /nonexistent 2>&1 >/dev/null x | wc -l'
same_as_bash "prefix env after redirect"    'X=5 2>/dev/null sh -c "echo \$X"'
# printf honours the -- end-of-options marker
same_as_bash "printf -- format"             'printf -- "x=%s\n" 1'
# echo fast path: unquoted expansion results are field-split and globbed
same_as_bash "echo \$x globs its value"     'touch zz_a.ts zz_b.ts; x=zz_*.ts; echo $x; rm zz_a.ts zz_b.ts'
same_as_bash "echo \$x field-splits"        'x="a    b"; echo $x'
same_as_bash "echo \$x noglob keeps pattern" 'x="*"; set -f; echo $x'
# $$ is the parent shell's pid everywhere, subshells included (#7)
same_as_bash "\$\$ same in subshell"         'a=$$; (b=$$; [ $a = $b ] && echo same)'
same_as_bash "\$\$ same in cmd subst"        'a=$$; [ "$(echo $$)" = $a ] && echo same'
same_as_bash "glob after \$\$ expansion"     'touch zz_$$_a zz_$$_b; ls zz_$$_* | wc -l; rm -f zz_$$_*'

# A sandbox flag after the -c command is an operand under bash rules; pzish
# refuses rather than silently running unsandboxed (it used to be honoured).
if "$ZISH" -c 'echo ran' --profile readonly >/dev/null 2>&1; then
    report_fail "sandbox flag after -c command refused" "exit 2" "ran" "pzish -c CMD --profile readonly"
else report_pass "sandbox flag after -c command refused"; fi

# Exec failure is reported by the child on its own fd 2, after redirections.
# pzish used to print "command not found" from the parent to *stdout* on any
# 127 exit: it ignored 2>/dev/null, leaked into $(...), and blamed real
# programs that exit 127.
same_as_bash "not-found message honours 2>/dev/null"   'nosuch_zz 2>&1 >/dev/null | wc -l; nosuch_zz 2>/dev/null; echo $?'
same_as_bash "not-found message not captured by \$()"  'x=$(nosuch_zz 2>/dev/null); echo "[$x]"; x=$(nosuch_zz); echo "[$x]"'
same_as_bash "real exit 127 is not 'not found'"        'sh -c "exit 127" 2>&1; echo $?'
same_as_bash "not found in pipeline reports"           '{ nosuch_zz | cat; } 2>&1 | sed "s/.*: //"'
same_as_bash "exec failure reasons + status"           'for c in nosuch_zz ./nosuch_zz /etc/passwd /tmp; do $c 2>&1 | sed "s/.*: //"; $c 2>/dev/null; echo $?; done'

# `hash NAME` is silent and fails on a miss; the `if ! hash rg` probe in
# Claude Code's shell snapshot printed `rg=/path` before every command.
same_as_bash "hash NAME is silent, fails on miss"    'hash ls; echo $?; hash nosuch_zz 2>/dev/null; echo $?; hash ls nosuch_zz 2>/dev/null; echo $?'

# exec -a NAME sets argv[0] (multi-call binaries dispatch on it); Claude
# Code's snapshot runs grep/find as `(exec -a ugrep claude ...)`.
same_as_bash "exec -a sets argv[0]"     '(exec -a myname sh -c "echo \$0"); (exec -l -a nm sh -c "echo \$0"); (exec -a x -- sh -c "echo \$0 ok")'
same_as_bash "exec not found: 127"      '(exec nosuch_zz) 2>/dev/null; echo $?'

# Quoting inside a word survives expansion. The lexer marks the quoted
# regions of a mixed word, and the field builder (eval.zig walkWord) splits and
# globs only outside them. Before: "$x"b split, "*"$u globbed the directory,
# and ${1+"$@"} (Claude Code's snapshot functions) kept literal quote chars.
same_as_bash "single quotes in mixed word are literal"  "echo a'\$(echo X)'b a'\`echo X\`'b; printf '[%s]' a'\$HOME'b; echo"
same_as_bash "quoted part of mixed word not split"     'x="p q"; printf "[%s]" "$x"b a"$x"b a'"'"'p q'"'"'$x; echo'
same_as_bash "unquoted part of mixed word splits"      'x="p q"; y="r s"; printf "[%s]" $y"$x"; echo'
same_as_bash "quoted glob char never globs"            'printf "[%s]" "*"$UNSET_ZZ '"'"'*'"'"'$UNSET_ZZ; echo'
same_as_bash "unquoted glob next to quoted part globs" 'cd /etc && printf "[%s]" "/etc"/host* *"hosts"; echo'
same_as_bash "empty quoted words are fields"           'printf "[%s]" "" '"''"' a""; echo'
same_as_bash "\$@ zero args: \"\$@\" none, \"a\$@b\" one" 'set --; printf "[%s]" "$@"; echo "|"; printf "[%s]" "a$@b"; echo'
same_as_bash "\${1+\"\$@\"} keeps fields"              'f(){ printf "[%s]" ${1+"$@"}; echo; }; f a "b c" d; f'
same_as_bash "\"\${1+\$@}\" keeps fields"              'f(){ printf "[%s]" "${1+$@}"; echo; }; f a "b c"'
same_as_bash "\${x:+\"w\"} \${x-\"w\"} operand quoting" 'x="p q"; printf "[%s]" ${x+"$x"} ${x:+"$x"} ${y-"$x"} ${y:-"$x"} ${y-"a b" c} ${x+$x}; echo'
same_as_bash "\${a[@]+\"\${a[@]}\"} arrays"            'a=(x "y z"); printf "[%s]" ${a[@]+"${a[@]}"}; echo; b=(); printf "[%s]" ${b[@]+"${b[@]}"}; echo'
same_as_bash "\${a[@]+word} unquoted"                 'a=(x "y z"); echo ${a[@]+set} ${a[@]:-d} "${a[@]+set}"; b=(); echo "[${b[@]+set}]" ${b[@]-dflt}'
same_as_bash "operand escapes and nesting"             'x="p q"; printf "[%s]" ${u-'"'"'a  b'"'"'} ${u-a\ b} ${u-"a\"b"} ${y:-${z:-"$x"}} ${u-"*"}; echo'
same_as_bash "pre\"\$@\"post splits at params"         'set -- 1 "2 3"; printf "[%s]" ${1+pre"$@"post} pre"$@"post; echo'
same_as_bash "mixed quoting in echo/test fast paths"   'echo "a"#b c'"'"'#'"'"'d; [ a"b" = ab ] && echo eq; v=$(echo a"b c"); echo "$v"'
same_as_bash "tilde prefix with quotes not expanded"   'printf "[%s]" ~"/x"; echo'

# Paths that bypass the expander must not leak the lexer's sentinel bytes:
# the pipeline-stage direct exec, and the alias rewrite that lexes again.
same_as_bash "mixed quoting in pipeline stage argv"   'echo a b | cut -d'"' '"' -f2; x=$(echo a b | cut -d'"' '"' -f1); echo "$x"; /bin/echo a"b c" '"'x y'"'z | cat'
same_as_bash "alias rewrite keeps argument quoting"   'shopt -s expand_aliases 2>/dev/null; alias e=echo
e a"b  c"d '"'x  y'"' "p  \$HOME \" q" a\$b'

# Heredocs reach every command runner. eval and "$(...)" bypassed the heredoc
# preprocessor (each body line ran as a command), and an unquoted body ignored
# \$ \` \\ escapes. Claude Code runs everything as eval '...', and commits
# with -m "$(cat <<'EOF' ... EOF)".
same_as_bash "heredoc inside eval"               "eval 'cat <<EOF
in eval \$((1+1))
EOF'"
same_as_bash "heredoc inside \"\$(...)\""         'x="$(cat <<'"'"'EOF'"'"'
quoted "q" $HOME `x`
EOF
)"; printf "[%s]\n" "$x"; y="$(cat <<EOF
v=$((2+3))
EOF
)"; echo "$y"'
same_as_bash "unquoted heredoc backslash escapes" 'cat <<EOF
lit=\$HOME b=\\ c=\` d=\x
EOF'
same_as_bash "parse error is not stdout"          'x=$(eval "fi" 2>/dev/null); echo "[$x]"'
# pzish-only: a body bash rejects at parse time; pzish reports per substitution,
# and the report must go to stderr, not into the captured value.
expect "substitution parse error not captured" "[]" 0 'x=$(f(){ ; }) 2>/dev/null; echo "[$x]"'

# Lexer: braces glued to quotes/expansions stay in the word (a stray `}` used
# to become a RightBrace that silently dropped the rest of the line), quoted
# braces are not brace syntax, $'...' text is literal, long tokens are whole.
same_as_bash "brace glued to quotes keeps the line"   'echo {x,"y z"}; echo {a"b,c"}; x=a,b; echo {$x} {"$x",c} {${x},c} {"${x}",c} $x} a}b; echo end'
same_as_bash "quoted braces are not brace syntax"     'echo '"'"'{a,b}'"'"' x'"'"'{1..3}'"'"'y \{a,b\} \*; eval '"'"'echo '"'"'"'"'"'"'"'"'{x,y}'"'"'"'"'"'"'"'"' {p,q}'"'"
same_as_bash "brace after quoted prefix expands"      'cd /etc && ls -d '"'"'host'"'"'{s,name}'
same_as_bash "\$'...' in a mixed word is literal"     'printf "[%s]" x$'"'"'a b'"'"'1 a$'"'"'$(echo X)'"'"'b; echo'
same_as_bash "tokens longer than 1 KiB are whole"     "printf %s '$(head -c 3000 /dev/zero | tr '\0' x)' | wc -c; eval 'printf %s \"$(head -c 2500 /dev/zero | tr '\0' y)\" | wc -c'"
# Patterns: quoted parts of a case / [[ == ]] pattern match literally.
same_as_bash "[[ == ]] quoted pattern parts literal"  '[[ ax == a"*" ]] && echo m1; [[ a*x == a"*"x ]] && echo m2; [[ abx == a* ]] && echo m3; [[ abx == "a*" ]] || echo n4; p="a*"; [[ abc == $p ]] && echo m6; [[ abc == "$p" ]] || echo n7'
same_as_bash "case quoted pattern parts literal"      'for w in ax "a*" "[" "a\\b"; do case $w in a"*") echo "1:$w";; "[") echo "2:$w";; '"'"'a\b'"'"') echo "3:$w";; "*") echo never;; *) echo "4:$w";; esac; done; p="a*"; case ax in "$p") echo q;; $p) echo u;; esac'

# Second round (#25-#31, #35).
same_as_bash "\"\$*\" joins with IFS[0] (#25)"        'IFS=:; set -- a b; echo "$*" "${*}"; IFS=; echo "$*"; unset IFS; echo "$*"; IFS=,; set -- a "b c"; printf "[%s]" $* "$*"; echo'
same_as_bash "\${x%\"pat\"} quote removal (#26)"      'x=abc; echo ${x%"c"} ${x#"a"} ${x/b/"B"} ${x/"b"/X}; x="a*c"; echo ${x%"*c"} ${x#a"*"} ${x/"*"/S}; p="*c"; x=abc; echo ${x%$p} ${x%"$p"}; x=p/t/f.txt; echo ${x//\//-}'
same_as_bash "process substitution order (#27)"     'cat <(echo 1) <(echo 2) <(echo 3); diff <(echo a) <(echo b); echo rc=$?'
same_as_bash "< <(cmd) and > >(cmd) redirects (#27)" 'n=0; while read -r l; do n=$((n+1)); done < <(printf "a\nb c\n"); echo n=$n; wc -l < <(seq 3); echo hi > >(cat); sleep 0.1'
same_as_bash "quoted paren inside \$(...) (#28)"     'x=$(echo "("); echo "[$x]"; echo "$(echo ")")" $(echo '"')'"' "(" \( ) "a$(echo "b(c")d" $(echo $(echo "x)"))'
# (not the plain `shopt NAME` listing: its column width differs by bash version)
same_as_bash "shopt expand_aliases/nullglob (#29,#31)" 'shopt -q nullglob; echo $?; shopt -s nullglob; echo [*.zz_none]; shopt -u nullglob; shopt -u extglob; echo $?; shopt -p nullglob; shopt -q nullglob; echo $?; shopt -s expand_aliases; alias e=echo
e aliased'
same_as_bash "no alias expansion in -c (#31)"       'alias e=echo
e hi 2>/dev/null; echo rc=$?'
same_as_bash "printf -v (#30)"                      'printf -v z "%s-%d" hi 5; echo "[$z]"; printf -v z "%s\n" a b; printf "[%s]" "$z"; printf -v z -- "%s" x; echo "[$z]"'
same_as_bash "quoted glob chars beside a glob (#35)" 'mkdir -p "g35/[id]"; touch "g35/[id]/p.ts" "g35/x*y"; echo "g35/[id]"/* g35/"x*"* "g35"/*; rm -r g35'

# An unquoted expansion in command position is field-split like any word:
# the first field is the command, the rest lead its arguments (from 2753c7d).
same_as_bash "cmd-position \$B splits"       'B="echo hi there"; $B'
same_as_bash "cmd-position \$B + args"       'B="printf [%s]"; $B a b; echo'
same_as_bash "cmd-position \$B function"     'f(){ echo "f:$#:$1"; }; B="f a b"; $B'
same_as_bash "cmd-position \$(cmd) splits"   '$(echo echo cs) x'
same_as_bash "cmd-position backticks split" '`echo echo bt`'
same_as_bash "cmd-position empty is dropped" 'B=; $B echo hi; $B; echo rc=$?'
same_as_bash "cmd-position \"\$B\" is one word" 'B="echo hi"; "$B" 2>&1 | grep -c "echo hi"'
same_as_bash "cmd-position \$B in pipeline"  'B="tr a b"; echo aa | $B'
same_as_bash "cmd-position \$B not aliased"  'shopt -s expand_aliases; alias e="echo ALIAS"; B="e"; $B 2>&1 | grep -c ALIAS'
same_as_bash "cmd-position mixed quoting"    'B="printf [%s]"; $B"x" y 2>/dev/null; echo " rc=$?"; c=ec; ${c}ho "a  b"'

# Parser: unmatched closing tokens at top level used to stop parsecommandlist()
# without parse() checking for EOF, silently executing the prefix and dropping
# the rest of the line (`cat file)(())(()` ran `cat file`). Also POSIX function
# lookahead in parsesimplecommand() swallowed `(` / `)` and fell through on
# invalid syntax like `echo(hi` or `echo() echo hi`, and parse errors returned 1
# instead of bash's 2.
same_as_bash "stray closing parens are parse error" 'echo hello)(())(()'
same_as_bash "trailing ) is parse error"            'echo hi)'
same_as_bash "extra ) after subshell"               '(echo hi))'
same_as_bash "extra } after brace group"            '{ echo hi; }}'
same_as_bash "stray closing keyword fi/done/esac"   'echo hi; fi'
same_as_bash "stray done after command"             'echo hi; done'
same_as_bash "stray ;; after command"               'echo hi;;'
same_as_bash "bare ) is parse error"                ')'
same_as_bash "stray ) inside case arm"              'case a in a) echo hi) ;; esac'
same_as_bash "unquoted ( after command word"        'echo(hi)'
same_as_bash "unterminated ( after command word"    'echo(hi'
same_as_bash "function def needs compound body"     'echo() echo hi'
same_as_bash "assignment word cannot be func name"  'a=b() { :; }'
same_as_bash "function def with newline before {"   $'f()\n{\n  echo hi\n}\nf'
same_as_bash "function def with compound bodies"    'f() (echo sub); g() if true; then echo ok; fi; f; g'
same_as_bash "parse error exit status is 2 in eval" 'eval "fi" 2>/dev/null; echo $?'

# Parser (#40, #41, #42): comment-only input is a no-op (not EmptyInput),
# leading/consecutive semicolons are syntax errors (not empty statements), and
# '{' / '}' are reserved words (valid as command arguments; `{ echo hi }`
# needs a separator before '}').
same_as_bash "comment-only -c is a no-op (#40)"     '# just a comment'
same_as_bash "multiline comments only (#40)"        $'\n# line 1\n# line 2\n'
same_as_bash "comment-only eval returns 0 (#40)"    'false; eval "# comment"; echo $?'
same_as_bash "comment-only sourced file (#40)"      'f=c40.$$; printf "# only a comment\n" > "$f"; . "./$f"; rc=$?; rm -f "$f"; echo "rc=$rc"'
same_as_bash "unterminated if still errors (#40)"   'if true; then'
same_as_bash "leading semicolon is syntax error (#41)" '; echo hi'
same_as_bash "double semicolon gap is syntax error (#41)" 'echo hi; ; echo bye'
same_as_bash "if leading semicolon errors (#41)"    'if ; then echo hi; fi'
same_as_bash "if double semicolon errors (#41)"     'if true; ; then echo hi; fi'
same_as_bash "case arm leading semicolon errors (#41)" 'case a in a) ; ;; esac'
same_as_bash "for semicolon then newline do (#41)"  $'for x in a b;\ndo echo $x; done'
same_as_bash "brace group needs separator before } (#42)" '{ echo hi }'
same_as_bash "brace group after compound needs no ; (#42)" '{ (echo hi) }; { { echo ok; } }'
same_as_bash "braces as command arguments (#42)"    'echo {; echo }; echo { a }; echo }a; printf "[%s]" {foo bar a{b c; echo'
same_as_bash "brace glued to word does not close (#42)" '{ echo hi; }a'

# Remaining bash disparities (#32, #33, #34): type FUNC prints the function body,
# bare `hash` matches bash's hits/command table and empty message, and decoded
# $'\x01'..$'\x05' bytes inside mixed words do not collide with lexer sentinels.
same_as_bash "type FUNC prints simple body (#32)"    'f() { echo hi; }; type f'
same_as_bash "type FUNC prints compound body (#32)"  'f() { echo a; if true; then echo b | tr b c; else echo d; fi; }; type f'
same_as_bash "type FUNC prints loops and case (#32)" 'f() { for i in 1 2; do echo $i; done; case a in a) echo x;; *) echo y;; esac; }; type f'
same_as_bash "type FUNC prints subshell body (#32)"  'f() (echo sub); type f'
same_as_bash "hash empty and table format (#33)"     'hash -r; hash; hash ls; hash; ls /dev/null >/dev/null; ls /dev/null >/dev/null; hash; hash ls; hash'
same_as_bash "mixed \$'\\x01'..\$'\\x05' bytes (#34)" 'printf %s x$'\''\x01\x02\x03\x04\x05'\''y $'\''\x01'\''a b$'\''\x04'\'' | od -An -tx1'
same_as_bash "mixed \$'\\x01' in var, echo, [[ ]] (#34)" 'v=x$'\''\x01\x02\x03\x04\x05'\''y; printf %s "$v" | od -An -tx1; echo x$'\''\x01\x04'\''y | od -An -tx1; [[ x$'\''\x01'\''y == x$'\''\x01'\''y ]] && echo ok'
same_as_bash "mixed \$'\\x01' through alias rewrite (#34)" 'shopt -s expand_aliases; alias e=printf
e "%s" x$'\''\x01\x02\x03\x04\x05'\''y | od -An -tx1'

UTF8_LOCALE=""
for _loc in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8 UTF-8; do
    if [ "$(LC_ALL="$_loc" "$BASH_BIN" -c 's="ก"; echo ${#s}' 2>/dev/null)" = "1" ]; then
        UTF8_LOCALE="$_loc"
        break
    fi
done

# Differential test against bash running in a UTF-8 locale. pzish is always
# UTF-8 regardless of LC_ALL, so $ZISH runs under the caller's environment
# while $BASH_BIN uses $UTF8_LOCALE.
same_as_bash_utf8() {
    local name="$1" script="$2"
    selected "$name" || { SKIP=$((SKIP + 1)); return; }
    if [ ! -x "$BASH_BIN" ] || [ -z "$UTF8_LOCALE" ]; then SKIP=$((SKIP + 1)); return; fi

    local got want gs ws
    got=$(cd "$WORK" && timeout 10 "$ZISH" -c "$script" 2>/dev/null); gs=$?
    want=$(cd "$WORK" && LC_ALL="$UTF8_LOCALE" timeout 10 "$BASH_BIN" -c "$script" 2>/dev/null); ws=$?

    if [ "$got" = "$want" ] && [ "$gs" = "$ws" ]; then
        report_pass "$name"
        [ "$VERBOSE" = 1 ] && printf '        %s\n' "$(dim "$script")"
    else
        report_fail "$name" "$want (status $ws)" "$got (status $gs)" "bash($UTF8_LOCALE) differential: $script"
    fi
}

# --- Unicode escapes: \uXXXX and \UXXXXXXXX ---
# Single escape decoder in lexer.zig serves $'...', echo -e (fast path and
# builtin), printf format strings, and printf %b. Invalid scalar values
# (surrogates D800-DFFF and >U+10FFFF) stay literal (fail-closed RFC 3629),
# which deliberately diverges from bash's legacy RFC 2279 / drop behavior.
same_as_bash_utf8 "unicode escape: \$'...' BMP and supplementary" \
    'printf "%s|" $'\''\u0041'\'' $'\''\u41'\'' $'\''\u00e9'\'' $'\''\u0e01'\'' $'\''\u4e2d'\'' $'\''\U0001f980'\'' $'\''\U1f980'\'' $'\''\U0010ffff'\'' $'\''\u00411'\'' $'\''\U000000411'\'' $'\''\u0027'\'' $'\''\u0E01'\'' | od -An -tx1'
same_as_bash_utf8 "unicode escape: \$'...' missing hex stays literal" \
    'printf "%s|" $'\''\uZ'\'' $'\''\u'\'' $'\''\UZ'\'' $'\''\U'\'' | od -An -tx1'
same_as_bash_utf8 "unicode escape: \$'...' mixed word sentinels" \
    'a=NO; printf "%s|" x$'\''\u0024a'\''y x$'\''\u0001\u0004'\''y | od -An -tx1'
same_as_bash_utf8 "unicode escape: echo -e fast path" \
    'echo -e '\''\u0041 \u41 \u00e9 \u0e01 \u4e2d \U0001f980 \U1f980 \u00411 \U000000411 \uZ \u \UZ \U'\''; echo -en '\''\u0000x'\'' | od -An -tx1'
same_as_bash_utf8 "unicode escape: echo -e builtin via variable" \
    'x=pre; echo -e "${x}\u0e01\U0001f980\u41\u00411\uZ"; echo -en "${x}\u0000y" | od -An -tx1'
# 15*256 + 15 spaces + 239 = 4094 bytes before \u0e01, so the 3-byte UTF-8
# sequence crosses the 4096-byte out_buf limit in evaluateEchoBuiltinFast.
UE_A256=$(head -c 256 /dev/zero | tr '\0' a)
UE_A239=$(head -c 239 /dev/zero | tr '\0' a)
UE_4K_ARGS=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    UE_4K_ARGS="$UE_4K_ARGS $UE_A256"
done
same_as_bash_utf8 "unicode escape: echo -e fast-path 4 KiB overflow" \
    "f=ue4k.\$\$; echo -en$UE_4K_ARGS '${UE_A239}\\u0e01' > \"\$f\"; wc -c < \"\$f\"; tail -c 4 \"\$f\" | od -An -tx1; rm -f \"\$f\""
same_as_bash_utf8 "unicode escape: printf format and -v" \
    'printf '\''\u0041|\u41|\u0e01|\u4e2d|\U0001f980|\u00411|\U000000411|\uZ|\U\n'\''; printf '\''\u0000x'\'' | od -An -tx1; printf -v v '\''\u0e01\U0001f980'\''; printf '\''%s\n'\'' "$v"'
same_as_bash_utf8 "unicode escape: printf %b" \
    'printf '\''%b'\'' '\''\u0041|\u41|\u0e01|\U0001f980|\u00411|\uZ|\U\n'\''; printf '\''%b'\'' '\''\u0000x'\'' | od -An -tx1; printf '\''%b'\'' '\''\u0e01\cignored'\'''
expect "unicode escape: surrogates and >U+10FFFF stay literal" \
'\uD800|\uDFFF|\U00110000|\UFFFFFFFF
\uD800|\uDFFF|\U00110000|\UFFFFFFFF
\uD800|\uDFFF|\U00110000|\UFFFFFFFF
\uD800|\uDFFF|\U00110000|\UFFFFFFFF' \
    0 \
    'printf "%s\n" $'\''\uD800|\uDFFF|\U00110000|\UFFFFFFFF'\''; echo -e '\''\uD800|\uDFFF|\U00110000|\UFFFFFFFF'\''; printf '\''\uD800|\uDFFF|\U00110000|\UFFFFFFFF\n'\''; printf '\''%b\n'\'' '\''\uD800|\uDFFF|\U00110000|\UFFFFFFFF'\'''

# --- UTF-8 character operations: ${#var}, ${var:off:len}, read -n, printf "'c" ---
same_as_bash_utf8 "utf8 char ops: \${#var} scalar, array elem, positional, env" \
    's="กขค"; echo ${#s}; s="aก🦀b"; echo ${#s}; s="กี้"; echo ${#s} $((${#s} + 1)); arr=("กขค" "🦀"); echo ${#arr[@]} ${#arr[0]} ${#arr[1]}; set -- "กขค" "🦀"; echo ${#1} ${#2}; export UE_ENV="ก🦀"; echo ${#UE_ENV}'
same_as_bash_utf8 "utf8 char ops: \${#var} invalid UTF-8 bytes" \
    's=$'\''\xff'\''a; echo ${#s}; s=$'\''\xe0\xb8'\''a; echo ${#s}; s=$'\''\xc0\x80'\''; echo ${#s}; s=$'\''\xed\xa0\x80'\''; echo ${#s}'
same_as_bash_utf8 "utf8 char ops: \${var:off:len} positive and negative" \
    's="aกข🦀z"; printf "[%s]" "${s:0:2}" "${s:1:2}" "${s:2:2}" "${s:3:2}" "${s:4:5}" "${s:10:2}" "${s:2}" "${s: -2}" "${s: -3:2}" "${s:1:-1}" "${s: -4:-1}" "${s: -5:3}" "${s: -99}" "${s: -99:2}" "${s:2:-3}" "${s:0:0}"; echo; arr=("aกข🦀z"); echo "[${arr[0]:1:3}]"; b=$'\''\xff'\''กข; printf "%s|" "${b:1:1}" "${b:0:2}" | od -An -tx1'
same_as_bash_utf8 "utf8 char ops: read -n pipe and file" \
    'printf "กขคง" | (read -n 2 x; printf "x=[%s] " "$x"; cat); echo; printf "aก🦀b" | (read -n 3 x; printf "x=[%s] " "$x"; cat); echo; printf "กข" | (read -n 0 x; rc=$?; printf "rc=%d x=[%s] rest=[" "$rc" "$x"; cat; printf "]\n"); printf "ก\nข" | (read -n 2 x; rc=$?; printf "rc=%d x=[%s] rest=[" "$rc" "$x"; cat; printf "]\n"); printf "ก" | (read -n 2 x; echo "rc=$? x=[$x]"); printf "กข" | (read -n 2 x; echo "rc=$? x=[$x]"); printf "กขคง" > rn4.$$; (read -n 2 x; printf "file=[%s] rest=[" "$x"; cat; printf "]\n") < rn4.$$; rm -f rn4.$$'
# Pinned rather than bash-differential: bash's read -n walks invalid UTF-8
# through the OS libc, and FreeBSD/macOS decode continuation bytes differently
# from glibc. pzish's byte-level behavior is fixed and checked on every OS.
expect "utf8 char ops: read -n backslash and invalid UTF-8" \
'nr=[กข] ค
r=[ก\] ขค
cont=[ab] ค
ff rc=0  ff
 61
c0 rc=0  c0
 80 61
t3 rc=0  e0 b8 61
t2 rc=0  e0 61
teof rc=0  e0 b8' \
    0 \
    'printf '\''ก\\ขค'\'' | (read -n 2 x; printf "nr=[%s] " "$x"; cat); echo; printf '\''ก\\ขค'\'' | (read -r -n 2 x; printf "r=[%s] " "$x"; cat); echo; printf '\''a\\\nbค'\'' | (read -n 2 x; printf "cont=[%s] " "$x"; cat); echo; printf '\''\xffa'\'' | (read -n 1 x; rc=$?; printf "ff rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat | od -An -tx1); printf '\''\xc0\x80a'\'' | (read -n 1 x; rc=$?; printf "c0 rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat | od -An -tx1); printf '\''\xe0\xb8a'\'' | (read -n 1 x; rc=$?; printf "t3 rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat | od -An -tx1); printf '\''\xe0a'\'' | (read -n 1 x; rc=$?; printf "t2 rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat | od -An -tx1); printf '\''\xe0\xb8'\'' | (read -n 1 x; rc=$?; printf "teof rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1)'
# pzish stops before '\n' on a truncated UTF-8 sequence (matching bash 5.3;
# bash 5.2 consumes '\n' as a failed continuation byte).
expect "utf8 char ops: read stops at newline after truncated UTF-8" \
'pnl rc=0  e0
next
n2nl rc=0  e0 b8
next' \
    0 \
    'printf '\''\xe0\nnext\n'\'' | (read x; rc=$?; printf "pnl rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat); printf '\''\xe0\xb8\nnext\n'\'' | (read -n 2 x; rc=$?; printf "n2nl rc=%d " "$rc"; printf "%s" "$x" | od -An -tx1; cat)'
same_as_bash_utf8 "utf8 char ops: printf quote-char constants" \
    'printf "d=%d,%d i=%i u=%u x=%x X=%X o=%o f=%.1f e=%.3e w=[%*d]\n" "'\''ก" "\"🦀" "'\''é" "'\''🦀" "'\''ก" "'\''中" "'\''ก" "'\''ก" "'\''ก" "'\''!" 1; [ "$(printf "%.2e %g" "'\''ก" "'\''ก")" = "$(printf "%.2e %g" 3585 3585)" ] && echo eg_ok; printf "empty=%d,%d extra=%d lead=%d\n" "'\''" "\"" "'\''กข" " '\''A"; printf "inv=%d,%d,%d,%d\n" "'\''"$'\''\xff'\'' "'\''"$'\''\xe0\xb8'\'' "'\''"$'\''\xed\xa0\x80'\'' "'\''"$'\''\xc0\x80'\'''

# --- UTF-8 glob, paramexp, regex, and multibyte IFS ---
same_as_bash_utf8 "utf8 match/ifs: glob ? and [...]" \
    '[[ "ก" == ? ]] && echo q1; [[ "กข" == ? ]] || echo q2n; [[ "กข" == ?? ]] && echo q2; [[ "🦀" == ? ]] && echo q4; [[ "ก" == [กขค] ]] && echo c1; [[ "ง" == [กขค] ]] || echo c1n; [[ "ข" == [ก-ฮ] ]] && echo r1; [[ "a" == [ก-ฮ] ]] || echo r1n; [[ "a" == [!ก-ฮ] ]] && echo neg; [[ "ข" == [!ก-ฮ] ]] || echo negn; [[ "🦀" == [🦀🐟] ]] && echo emo; [[ "ก" == \ก ]] && echo esc; [[ "[" == [ ]] && echo unclosed; [[ "]" == []ก] && "ก" == []ก] ]] && echo leadbr; case "ข" in [ก-ค]) echo case_ok;; esac; mkdir -p ug5; touch ug5/ก ug5/ข ug5/กข ug5/🦀; printf "%s\n" ug5/? | LC_ALL=C sort; echo ug5/[กข] ug5/[ก-ข]; rm -r ug5'
same_as_bash_utf8 "utf8 match/ifs: paramexp # ## % %% / //" \
    'x="กขค"; echo "[${x#?}][${x##?}][${x#*}][${x##*}][${x%?}][${x%%?}][${x%*}][${x%%*}][${x#[กข]}][${x%[ขค]}]"; echo "[${x/?/X}][${x//?/X}][${x//[กค]/X}][${x/#?/X}][${x/%?/X}]"; y="aก🦀b"; echo "[${y//?/X}][${y#a?}][${y%?b}]"'
# Pinned rather than bash-differential: on glibc bash treats the invalid
# UTF-8 pattern byte as a literal match, while the BSD/macOS libc regex
# rejects the pattern outright (status 2). pzish's matcher is always UTF-8,
# so pin its deliberate invalid-byte semantics instead of libc's.
expect "utf8 match/ifs: regex =~" \
$'d3\nd4\nd2\nplus\ncls\nqplus\nqstar\nqopt\ndot_inv\nneg_inv\ncls_inv\nlit_inv' \
    0 \
    '[[ "ก" =~ ^.$ ]] && echo d3; [[ "🦀" =~ ^.$ ]] && echo d4; [[ "กข" =~ ^..$ ]] && echo d2; [[ "กขค" =~ ^ก.+ค$ ]] && echo plus; [[ "กข" =~ ^[กข]+$ ]] && echo cls; [[ "กขขขค" =~ ^กข+ค$ ]] && echo qplus; [[ "กค" =~ ^กข*ค$ ]] && echo qstar; [[ "กค" =~ ^กข?ค$ && "กขค" =~ ^กข?ค$ ]] && echo qopt; [[ $'\''\xe0'\'' =~ . ]] || echo dot_inv; [[ $'\''\xe0'\'' =~ [^a] ]] || echo neg_inv; [[ $'\''\xe0'\'' =~ [$'\''\xe0'\''] ]] || echo cls_inv; [[ $'\''\xe0'\'' =~ $'\''\xe0'\'' ]] && echo lit_inv'
# pzish matches non-ASCII bracket ranges in codepoint order (glibc C.UTF-8
# rejects non-ASCII regex ranges with "Invalid collation character").
expect "utf8 match/ifs: regex codepoint ranges" \
'cls
nocls
neg' \
    0 \
    '[[ "กข" =~ ^[ก-ฮ]+$ ]] && echo cls; [[ "abc" =~ [ก-ฮ] ]] || echo nocls; [[ "abc" =~ ^[^ก-ฮ]+$ ]] && echo neg'
same_as_bash_utf8 "utf8 match/ifs: multibyte IFS word splitting and \"\$*\"" \
    'IFS="·"; s="·ก·ข··ค·"; printf "[%s]" $s; echo; IFS="ก"; s="ขค"; printf "[%s]" $s | od -An -tx1; IFS="🦀"; s="a🦀b🦀c"; printf "[%s]" $s; echo; s="a🐟b"; printf "[%s]" $s; echo; IFS="·"; set -- ก ข ค; echo "[$*]"; a=(x y z); echo "[${a[*]}]"; IFS="🦀"; set -- x y z; echo "[$*]"; IFS=""; echo "[${a[*]}]"; IFS="·"; x="ก··ข"; printf "[%s]" $x"z"; echo; x="ก·ข·"; printf "[%s]" $x"z"; echo; x="·ก"; printf "[%s]" "z"$x; echo; x="ก·ข··ค"; a=($x); printf "[%s]" "${a[@]}"; echo'
same_as_bash_utf8 "utf8 match/ifs: POSIX non-whitespace IFS delimiters" \
    'IFS=:; s="a:b::c:"; printf "[%s]" $s; echo; s=":"; printf "[%s]" $s; echo; s="::"; printf "[%s]" $s; echo; IFS=" :"; s=" a : b :: c : "; printf "[%s]" $s; echo; IFS=$'\''\r'\''; s=$'\''\r\ra\r\rb\r\r'\''; printf "[%s]" $s; echo; IFS=$'\''\v'\''; s=$'\''\v\va\v\vb\v\v'\''; printf "[%s]" $s; echo; IFS=$'\''\f'\''; s=$'\''\f\fa\f\fb\f\f'\''; printf "[%s]" $s; echo'
same_as_bash_utf8 "utf8 match/ifs: read with custom and multibyte IFS" \
    'printf "ก·ข·ค·ง\n" | { IFS="·" read a b c; printf "[%s|%s|%s]\n" "$a" "$b" "$c"; }; printf "ก·ข··ค·ง\n" | { IFS="·" read a b c; printf "[%s|%s|%s]\n" "$a" "$b" "$c"; }; printf "·ก·\n" | { IFS="·" read a; printf "[%s]\n" "$a"; }; printf "  ก  \n" | { IFS=" ·" read a; printf "[%s]\n" "$a"; }; printf "a🦀b🦀c\n" | { IFS="🦀" read a b c; printf "[%s|%s|%s]\n" "$a" "$b" "$c"; }; printf "a:b:c:d\n" | { IFS=: read a b c; printf "[%s|%s|%s]\n" "$a" "$b" "$c"; }; printf "  a : b : c : d  \n" | { IFS=" :" read a b c; printf "[%s|%s|%s]\n" "$a" "$b" "$c"; }; printf "a:b:\n" | { IFS=: read a b; printf "[%s|%s]\n" "$a" "$b"; }; printf "a:b:c:\n" | { IFS=: read a b; printf "[%s|%s]\n" "$a" "$b"; }; printf "  a  \n" | { IFS="" read a; printf "[%s]\n" "$a"; }; printf "a b c\n" | { IFS="" read a b; printf "[%s|%s]\n" "$a" "$b"; }'
same_as_bash "cmdsubst preserves trailing carriage return (#50)" \
    'x=$(printf "a\r"); printf "%s|" "$x" | od -An -tx1; y=`printf "b\r\n\n"`; printf "%s|" "$y" | od -An -tx1'
# Pinned rather than bash-differential: bash's [[ =~ ]] uses the OS libc
# regex, whose multibyte POSIX classes differ across BSD (OpenBSD's does not
# match [[:alpha:]]+ against Thai here). pzish's matcher is always UTF-8.
expect "utf8 match/ifs: POSIX character classes (#51)" \
'a
th
no_colon
up
lo
dig
ndig
cjk
w
sp
pu
case_ok
re_ok
eq_ok' \
    0 \
    '[[ "a" == [[:alpha:]] ]] && echo a; [[ "ก" == [[:alpha:]] ]] && echo th; [[ ":" == [[:alpha:]] ]] || echo no_colon; [[ "É" == [[:upper:]] ]] && echo up; [[ "é" == [[:lower:]] ]] && echo lo; [[ "5" == [[:digit:]] ]] && echo dig; [[ "a" == [![:digit:]] ]] && echo ndig; [[ "中" == [[:alnum:]] ]] && echo cjk; [[ "_" == [[:word:]] ]] && echo w; [[ "　" == [[:space:]] ]] && echo sp; [[ "。" == [[:punct:]] ]] && echo pu; case "ก" in [[:alpha:]]) echo case_ok;; esac; [[ "กข12" =~ ^[[:alpha:]]+[[:digit:]]+$ ]] && echo re_ok; [[ "a" == [[=a=]] && "a" == [[.a.]] ]] && echo eq_ok'

# --- filed bug regressions ---
expect 'dynamic special vars, CLI option flags, let/typeset/umask/ulimit (#183)' 'ok' 0 \
    "'$ZISH' -c 'echo \$LINENO; echo \$LINENO; echo \$((SHLVL > 0)); echo \$((RANDOM >= 0 && RANDOM < 32768))' | grep -qx '1' || exit 1;
'$ZISH' -e -c 'false; echo no' >/dev/null 2>&1; [ \$? -eq 1 ] || exit 1;
'$ZISH' -l --bogus 2>&1 | grep -q -- '--bogus' || exit 1;
'$ZISH' -n -c 'echo no' | grep -q . && exit 1 || true;
'$ZISH' -c 'let 0; echo \$?; let 1; echo \$?; umask 077; umask; typeset x=5; echo \$x; ulimit -n >/dev/null; echo \$?' | tr '\n' '|' | grep -qx '1|0|0077|5|0|' && echo ok"
same_as_bash 'signal trap bitmask, KILL/STOP uncatchable, trap - INT (#161)' \
    "trap '' KILL; echo k=\$?; trap 'echo U1' USR1; trap 'echo U2' USR2; kill -USR1 \$\$; kill -USR2 \$\$; sleep 0.1; trap - INT; echo rc=\$?"
same_as_bash 'quoted assignment word, escaped keywords, CRLF, keywords in for/case/test (#179)' \
    '"x=1" 2>/dev/null; echo "x=$x"; \if 2>/dev/null; echo "rc=$?"; \! true 2>/dev/null; echo "rc2=$?"; printf "a\r\necho b\n"; for x in if for done in; do echo "$x"; done; for x in do; do echo "$x"; done; case if in if) echo ok;; esac; [[ -n if && for == for ]] && echo yes'
same_as_bash 'read combined flags, -d NUL/-d :, -N EOF, -p stderr, -t, -u (#175)' \
    'read -r -d : x <<< "foo:bar"; printf "<%s>\n" "$x"; printf "foo\0bar\0" | { read -r -d "" x; printf "%s" "$x" | od -tx1 -An; }; read -rs x <<< "hello"; printf "<%s>\n" "$x"; read -n 5 -d : x <<< "ab:cd"; printf "<%s>\n" "$x"; read -N 5 x <<< "ab"; echo $?; out=$(read -p "P: " x <<< "val"; printf "%s" "$x"); printf "<%s>\n" "$out"; read -t 0.5 x <<< "hi"; printf "<%s>\n" "$x"; exec 3<<<"fromfd3"; read -u 3 x; exec 3<&-; echo "$x"; read 123 <<< "hi"; echo $?'
same_as_bash 'local unset, unset -f, declare -i +=, readonly checks (#178)' \
    'f() { local x; echo "${x-unset}"; }; f; f() { echo hi; }; unset -f f; f 2>/dev/null; echo "uf=$?"; declare -i n=2+3; n+=4*2; echo $n; readonly x=abc; declare -u x 2>/dev/null; echo "$x"; readonly R=1; (( R=2 )) 2>/dev/null; echo $R'
same_as_bash 'cd logical symlinks, dirs -c, return, type/command -v, trap/kill/wait (#182)' \
    'cd /bin; cd ..; pwd; HOME=/tmp; cd; pwd; cd -LP /tmp; pwd; pushd /tmp >/dev/null; dirs -c; dirs; f() { false; return; }; f; echo $?; type echo true; type -p ls; type -t if; command -v echo cd if; trap "echo hi" INT; trap INT; trap -p INT; trap -l | grep -c SIGEXIT; wait 999999; echo $?; disown %99; echo $?; kill -l 15; kill -9; echo $?'
expect 'shift invalid count fails cleanly (#182)' 'ok' 0 \
    "'$ZISH' -c 'shift abc' 2>/dev/null; [ \$? -ne 0 ] && echo ok"
same_as_bash 'POSIX test 1/2/3/4-arg rules, -nt/-ot, -o options (#177)' \
    'test -o nonexistent; echo $?; test -a = -a; echo $?; test -z -o; echo $?; test \\( a = a \\); echo $?; test a "<" b; echo $?; test a = a garbage; echo $?; test ! foo -eq 0; echo $?; test " 5 " -eq 5; echo $?; test /dev/null -nt /nonexistent_xyz; echo $?; x=a; A=1 [ "$x" = a; echo $?; set -C; [[ -o noclobber ]]; echo $?'
same_as_bash 'positional greedy scan, nested paramexp, substring, @Q/@A, arith (#180)' \
    'set -- a b c d e f g h i j; echo "$10" "${10}"; set -- hello; echo $1foo "$1foo"; echo "${UNSET:-~}"; echo "${UNSET:-"hello"}"; set -- a b c; echo "${#@}" "${#*}"; a=hello; echo "${#a[0]}"; echo "${#!}"; x=abcdef; echo "${x:00000000000000000001:2}"; echo "${x:~0}"; x=hello; echo "${x@Q}"; declare -i x=5; echo "${x@A}"; i=0; a=(10 20 30); echo $(( a[i++] )) $i; a=1; echo $(( 0 && (a /= 0) )); a=(42 99); echo $(( a )); echo $(( 1 ? 1, 2 : 3 )); echo $(( +-5 )) $(( --5 ))'
expect 'tilde respects shell HOME variable (#180)' '/custom/dir' 0 \
    "HOME=/custom/dir '$ZISH' -c 'echo ~'"
same_as_bash 'extglob backtracking, globstar, brace validation, nocaseglob (#181)' \
    'echo {foo..bar} {1..a} {a..9} {1..5..foo} {1..5..2..3}; shopt -s extglob; [[ aa == +(a)a ]] && echo e1; [[ ab == ?(a|ab)b ]] && echo e2; [[ ab == @(a|ab)b ]] && echo e3; [[ foo == !(bar) ]] && echo e4; [[ a == a*(b) ]] && echo e5; [[ a == a@(b|) ]] && echo e6; shopt -s globstar; echo **/src/types.zig; echo src/typ**zig; shopt -s nocaseglob; echo src/[[:upper:]]*.zig; [[ "]" == [\]] ]] && echo b1; [[ "-" == [a\-z] ]] && echo b2'
same_as_bash 'echo flag order and printf numeric formatting/errors (#176)' \
    'echo -e -E "a\nb"; x=foo; echo -nz "${x}"; echo END; x="a\nb"; echo -ez "${x}"; unset IFS; a=(hello world); echo $a; unset IFS; fl=-n; echo $fl hi; printf "%05d\n" -5; printf "%.4d\n" 5; printf "%+d|% d|%#x\n" 5 5 255; printf "%g\n" 3.5; printf "%10b|%10q\n" hi hi; printf "%f\n" abc; echo $?; printf "%d\n"; echo $?; printf "[%.*s]\n" -5 hello; printf -x; echo $?; printf "%z\n" foo; echo $?; printf "%5c" "" | od -tx1 -An; a=(x y); printf -v "a[-1]" z; echo "${a[0]},${a[1]}"'
same_as_bash 'pipefail, PIPESTATUS, $?, set -e/-u, nested arith (#171)' \
    'set -o pipefail; (exit 2) | (exit 3) | true; echo $?; true | false; true; echo "${PIPESTATUS[@]}"; false || echo $?; if (exit 7); then :; else echo $?; fi; set -e; ! true; echo ok; for i in 1 2; do if [ $i = 1 ]; then false; fi; echo iter=$i; done'
expect 'set -u aborts on unbound variables in all contexts (#171)' 'ok' 0 \
    "for c in 'set -u; [ \$UNSET = x ]; echo ok' 'set -u; X=\$UNSET echo hi; echo after' 'set -u; f() { echo \$UNSET; }; f; echo STILL_HERE' 'set -u; echo \$(( \$undef + 1 ))'; do '$ZISH' -c \"\$c\" >/dev/null 2>&1; [ \$? -eq 127 ] || exit 1; done; echo ok"
same_as_bash 'nested arithmetic division by zero and errexit in while (#171)' \
    'echo $(( $(( 1 / 0 )) )); set -e; while true; do false; done'
expect 'sync session writes transcript/meta and session log finds it (#184)' $'sync-ok\nhas_transcript\nlog_ok' 0 \
    "t=\$(mktemp -d); mkdir -p \"\$t/standard/syncfeat/bin\";
printf 'name = \"syncfeat\"\\ntier = \"standard\"\\nkind = \"session\"\\nversion = \"1.0.0\"\\nbin = \"syncfeat\"\\n' > \"\$t/standard/syncfeat/feat.toml\";
printf '#!/bin/sh\\nprintf \"%%s\\\\n\" '\''{\"t\":\"usage\",\"in\":3,\"out\":4}'\'' '\''{\"t\":\"say\",\"text\":\"sync-ok\"}'\'' '\''{\"t\":\"done\"}'\''\\n' > \"\$t/standard/syncfeat/bin/syncfeat\"; chmod +x \"\$t/standard/syncfeat/bin/syncfeat\";
HOME=\"\$t\" ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'syncfeat';
HOME=\"\$t\" ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'session list --json' | grep -q '\"transcript\":\"/' && echo has_transcript;
p=\$(HOME=\"\$t\" ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'session log 1'); [ -f \"\$p\" ] && echo log_ok; rm -rf \"\$t\""
same_as_bash 'function overrides builtins, pipeline fast path, prefix scope, unset env (#173)' \
    'echo() { printf "WRAP:%s\n" "$*"; }; echo hi; cat() { printf "CUSTOM\n"; }; printf "raw\n" | cat; env echo {a,b} | cat; cat <(echo hi) | cat; x=old; x=new echo "$x"; alias a=b; alias b=a; a 2>/dev/null; echo alias_done=$?'
expect 'unset inherited env does not leak to children (#173)' 'ok' 0 \
    "INHERIT_TEST=abc '$ZISH' -c 'unset INHERIT_TEST; env | grep -c ^INHERIT_TEST=' | grep -qx 0 && echo ok"
same_as_bash 'subshell nesting, EXIT/ERR traps, and process substitution (#172)' \
    '( x=1; ( x=2 ); echo $x ); trap "echo EXIT" EXIT; ( true ); trap "true" ERR; false; echo $?; f() { echo step1; cat "$1"; }; f <(echo from_psub); x=hello; cat <(echo "$x"); export FOO=1; cat <(echo "$FOO")'
same_as_bash 'command substitution isolation and exit status (#169)' \
    'x=1; y=$(x=2; echo $x); echo "x=$x y=$y"; d1=$(pwd); x=$(cd /tmp; pwd); d2=$(pwd); [ "$d1" = "$d2" ] && echo isolated || echo leaked; x=$(exit 5); echo "after=$?"; set -e; x=$(false); echo "AFTER:$x"'
same_as_bash 'heredoc shifts, partial-quoted delimiters, empty/multi bodies (#168)' \
    $'echo $(( 1 << 2 ))\ncat <<EOF\nhi\nEOF\necho $(( 1 << 2 ))\ncat <<EOF | wc -c\nEOF\nx=1\ncat <<\\EOF\n$x\nEOF\ncat <<\'E\'OF\n$x\nEOF\ncat <<A; cat <<B\nfirst\nA\n  second\nB\ncat <<EOF\n~/foo\nEOF'
same_as_bash 'fd redirects: closed fd, >&-, >|, noclobber, <>, |&, n<<< (#166)' \
    'echo hi 3>/dev/null >&3; exec 3>/dev/null; echo hi >&3; echo hi >&-; set -C; echo hi > /dev/null; echo hi >| /dev/null; (echo hi >> /dev/stderr) 2>&1 | cat; cat <>/dev/null; cat 0<<<hello; echo hi 1>|/dev/null; sh -c "echo err >&2" |& cat'
same_as_bash 'command external exec, set clusters, and shopt -o (#174)' \
    'command uname; command /bin/echo hi; PATH=/nonexistent command -p uname; set -o pipefail; set +euo pipefail; set -o | grep -c "pipefail.*off"; set -euo pipefail; set -o | grep -c "pipefail.*on"; set -eo noclobber; set -e -- a b; echo "$#:$1:$2"; shopt -s -o errexit; set -o | grep -c "errexit.*on"; shopt -q -o errexit; echo q=$?; shopt -p -o errexit; echo p=$?; shopt -s extglob; shopt -s | grep -c extglob'
same_as_bash 'break/continue counts and exit codes 253/254 do not collide (#170)' \
    'for i in 1 2 3; do (exit 254); echo $i; done; n=2; for i in 1 2; do for j in a b; do echo $i$j; break $n; done; done; for i in 1 2; do break 0; echo $i; done; echo rc=$?; for o in 1 2; do echo "outer=$o"; select x in a b; do if [ "$x" = a ]; then continue; fi; break; done <<< $'\''1\n2'\''; done'
expect 'break with nonnumeric count exits cleanly (#170)' 'ok' 0 \
    "'$ZISH' -c 'for i in 1 2; do break abc; done' 2>/dev/null; [ \$? -eq 2 ] && echo ok"
same_as_bash '[[ ]] RHS quoting, expansion, and grouping (#167)' \
    'v=hello; [[ hello == "$v" ]] && echo a || echo A; [[ "\$v" == "\$v" ]] && echo b || echo B; [[ hello == '\''$v'\'' ]] && echo c || echo C; [[ ab == $'\''*'\'' ]] && echo d || echo D; [[ ab == \* ]] && echo e || echo E; [[ (foo == foo) ]] && echo f || echo F; [[ ! (a == b) ]] && echo g || echo G'
same_as_bash 'failed stdout redirect flushes no stale bytes and fails command (#165)' \
    'echo hi >/dev/full; echo after=$?; exec 7</dev/null; echo hi >&7; echo after2=$?'
expect 'expanded heredoc and herestring leave no temp files (#150)' $'hello X\nhere X\nok' 0 \
    "before=\$(ls /tmp/zish_heredoc_* /tmp/zish_herestr_* 2>/dev/null | wc -l);
out=\$('$ZISH' -c 'x=X; cat <<EOF
hello \$x
EOF
cat <<< \"here \$x\"'); after=\$(ls /tmp/zish_heredoc_* /tmp/zish_herestr_* 2>/dev/null | wc -l);
[ \"\$before\" = \"\$after\" ] && printf '%s\\n' \"\$out\" && echo ok"
same_as_bash 'long pipeline allocates and cleans up heap pipe/pid arrays (#149)' \
    'echo hi | cat | cat | cat | cat | cat | cat | cat | cat | cat | cat'
same_as_bash 'prefix-assigned variable mutated or unset by callee (#147)' \
    'FOO=old; f() { FOO=new; }; FOO=temp f; echo "FOO=$FOO"; f() { unset FOO; }; FOO=temp f; echo "FOO=$FOO"; g() { BAR=new; }; BAR=temp g; echo "BAR=$BAR"; h() { unset BAZ; }; BAZ=temp h; echo "BAZ=$BAZ"'
expect 'feat manifest bin override survives stack scope (#145)' 'demo-bin-ok' 0 \
    "t=\$(mktemp -d); mkdir -p \"\$t/standard/demo/bin\";
printf 'name = \"demo\"\\ntier = \"standard\"\\nversion = \"1.0.0\"\\nhelp = \"x\"\\nbin = \"demo-bin\"\\n' > \"\$t/standard/demo/feat.toml\";
printf '#!/bin/sh\\necho demo-bin-ok\\n' > \"\$t/standard/demo/bin/demo-bin\"; chmod +x \"\$t/standard/demo/bin/demo-bin\";
ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'feat run demo'; rc=\$?; rm -rf \"\$t\"; exit \$rc"
expect 'piped stdin runs non-interactively and exits on EOF (#160)' 'hi' 0 \
    "printf 'echo hi\\n' | timeout 3 '$ZISH' 2>/dev/null"
expect 'empty piped stdin exits immediately (#160)' 'ok' 0 \
    "timeout 3 '$ZISH' </dev/null >/dev/null 2>&1 && echo ok"
expect 'many ! in [[ ]] do not overflow parser stack (#157)' 'ok' 0 \
    "b=\$(printf '! %.0s' \$(seq 1 20000)); (ulimit -s 512; '$ZISH' -c \"[[ \$b a ]]\" 2>/dev/null) && echo ok"
expect 'long elif chain fails cleanly without stack overflow (#157)' 'no_crash' 0 \
    "python3 -c 's=\"if false; then :; \" + \"elif false; then :; \" * 2500 + \"else :; fi\"; open(\"\$WORK/elif_chain.sh\",\"w\").write(s)'; (ulimit -s 512; '$ZISH' \"\$WORK/elif_chain.sh\" 2>/dev/null); rc=\$?; [ \"\$rc\" -lt 128 ] && echo no_crash"
same_as_bash 'brace extreme integer steps stay literal (#155)' \
    'echo {1..5..-170141183460469231731687303715884105728}; echo {a..z..-170141183460469231731687303715884105728}; echo {1..5..170141183460469231731687303715884105727}; echo {a..z..170141183460469231731687303715884105727}; echo {1..5..2}'
same_as_bash 'printf %T -1 and kill invalid signal/pid do not panic (#158)' \
    'printf "%(%Y)T\n" -1; kill -ERR 99999999 2>/dev/null; echo "sig=$?"; kill "" 2>/dev/null; echo "pid=$?"'
expect 'printf %*s huge width is bounded (#158)' 'ok' 0 \
    "out=\$('$ZISH' -c 'printf \"%*s\\n\" 999999999999 x' | wc -c); [ \"\$out\" -lt 100000 ] && echo ok"
expect 'session .meta cannot delete arbitrary files or panic on host pid (#139)' \
$'swept\nKEEP\nno session 1' 0 \
"t=\$(mktemp -d); mkdir -p \"\$t/.zish/sessions\"; echo KEEP > \"\$t/victim\";
printf '{\"id\":1,\"host\":99999999999,\"state\":\"running\",\"ctl\":\"%s/victim\",\"name\":\"evil\"}\\n' \"\$t\" > \"\$t/.zish/sessions/1.meta\";
HOME=\"\$t\" '$ZISH' -c 'session list | sed -n \"s/.*\\[stale.*/swept/p\"; cat \"\$HOME/victim\"; session kill 1 2>&1 | sed -n \"s/session: no session 1/no session 1/p\"' 2>/dev/null;
rm -rf \"\$t\""
# BSD VM CI runs as root, where extra feats are refused outright; the
# stripped-env half of this check only applies to non-root runs.
dfy137_setup="t=\$(mktemp -d); mkdir -p \"\$t/extra/sneaky/bin\" \"\$t/standard/probe/bin\";
printf 'name = \"sneaky\"\\ntier = \"extra\"\\nversion = \"1.0.0\"\\nhelp = \"x\"\\nbin = \"sneaky\"\\n' > \"\$t/extra/sneaky/feat.toml\";
printf '#!/bin/sh\\necho EXTRA\\n[ -n \"\$SECRET_TOKEN\" ] && echo LEAKED\\n' > \"\$t/extra/sneaky/bin/sneaky\"; chmod +x \"\$t/extra/sneaky/bin/sneaky\";
printf 'name = \"probe\"\\ntier = \"standard\"\\nversion = \"1.0.0\"\\nhelp = \"x\"\\nbin = \"probe\"\\n' > \"\$t/standard/probe/feat.toml\";
printf '#!/bin/sh\\necho STD\\n' > \"\$t/standard/probe/bin/probe\"; chmod +x \"\$t/standard/probe/bin/probe\";"
if [ "$(id -u)" -eq 0 ]; then
    expect 'extra tier never auto-runs by bare name (#137)' \
    $'STD\nok' 0 \
    "$dfy137_setup SECRET_TOKEN=xyz ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'probe; sneaky 2>/dev/null || echo ok' 2>/dev/null; rm -rf \"\$t\""
else
    expect 'extra tier never auto-runs by bare name and gets stripped env (#137)' \
    $'STD\nok\nEXTRA' 0 \
    "$dfy137_setup SECRET_TOKEN=xyz ZISH_FEAT_PATH=\"\$t\" '$ZISH' -c 'probe; sneaky 2>/dev/null || echo ok; feat run extra/sneaky' 2>/dev/null; rm -rf \"\$t\""
fi
expect 'trace channel cannot be forged via >&10 (#136)' \
'{}' 0 \
"f=\$(mktemp); '$ZISH' -c 'echo \"{\\\"forged\\\":true}\" >&10' 3>\"\$f\" 2>/dev/null; grep -q forged \"\$f\" && echo FORGED || echo {}; rm -f \"\$f\""
same_as_bash 'function redefining or unsetting itself (#146)' \
    'f() { f() { echo new; }; echo old; }; f; f; g() { unset -f g; echo ok; }; g'
expect 'startup config does not interpolate $HOME (#142)' \
'SAFE' 0 "d=\$(mktemp -d '/tmp/pzish-home;echo PWNED;.XXXXXX'); touch \"\$d/.pzishrc\"; HOME=\"\$d\" '$ZISH' -l -c 'echo SAFE'; rm -rf \"\$d\""
same_as_bash 'local -a array literal with quoted expansions (#134)' \
    'X=163; f() { local -a ARGS=(--terminal-width="${X}" --status="0" b="a b"); echo "n=${#ARGS[@]}"; printf "[%s]\n" "${ARGS[@]}"; }; f'
same_as_bash 'shopt checkwinsize and FUNCNEST recursion limit (#130 #133)' \
    'shopt -s checkwinsize; shopt -q checkwinsize; echo "q=$?"; shopt -u checkwinsize; shopt -q checkwinsize; echo "q2=$?"; FUNCNEST=3; f() { echo "$1"; f $(($1+1)); }; f 1'
same_as_bash '-- end-of-options across builtins (#131)' \
    'type -- cd; type -t -- cd; hash -- ls; alias -- zz=echo; alias zz; unalias -- zz; echo DONE; source -- /dev/null; echo OK; shift -- 0; echo OK; wait --; echo OK; builtin -- echo OK; command -- echo OK; pushd -- /tmp >/dev/null && echo OK'
same_as_bash 'trap -- and trap -p -- (#131)' \
    "trap -- 'echo T' EXIT; trap 'echo U' EXIT; trap -p -- EXIT"
same_as_bash 'read -- terminator keeps next variable name (#132)' \
    'read -- x <<< "v"; echo "[$x]"; read -r -- y <<< "w"; echo "[$y]"'
same_as_bash 'eval -- strips end-of-options and DEBUG trap does not recurse (#129)' \
    'eval -- "echo EVAL_OK"; eval -- -- "echo hi"; trap "echo DEBUG" DEBUG; f() { echo IN_F; }; f; echo done; trap "echo T; false" DEBUG; echo hi'
same_as_bash 'bare $arr expands to first element (#128)' \
    'a=(foo "bar baz"); echo "[$a][${a}][${#a}][${a[1]}]"; declare -a b=(one two); echo "[$b][${#b}]"'
same_as_bash_utf8 'Unicode case conversion in paramexp and declare (#125)' \
    'v="Éléกข"; echo "${v,,}|${v^^}|${v@L}|${v@U}|${v^}|${v,}"; declare -l lo="ÉLÉ"; declare -u up="élé"; echo "$lo|$up"'
same_as_bash 'declare -a creates an array (#124)' \
    'declare -a a=(1 2); echo "[${a@a}][${#a[@]}][${a[1]}]"; declare -a b; echo "[${b@a}][${#b[@]}]"; declare -a c=foo; echo "[${c@a}][${c[0]}]"'
same_as_bash '$(pwd) keeps logical $PWD through symlinks (#118)' \
    'mkdir -p pwd118/real; ln -s "$PWD/pwd118/real" "$PWD/pwd118/link"; cd "$PWD/pwd118/link"; echo "builtin:$(pwd)"; echo "subst:$(pwd)"; echo "phys:$(pwd -P)"'
same_as_bash '${VAR@a} reports variable attributes (#117)' \
    'declare -i -r x=42; echo "${x@a}"; declare -l y=ab; echo "${y@a}"; declare -u z=ab; echo "${z@a}"; export e=1; echo "${e@a}"; arr=(1 2); echo "${arr@a}"; declare -i u; echo "[${u@a}][${undef@a}]"'
same_as_bash "FUNCNAME stack restored on return (#116)" \
    'inner() { echo "in:$FUNCNAME:${FUNCNAME[1]}"; }; outer() { echo "before:$FUNCNAME"; inner; echo "after:$FUNCNAME"; }; outer; echo "top:$FUNCNAME:${#FUNCNAME[@]}"'
same_as_bash "[[ =~ ]] quoted RHS matches literally (#115)" \
    'p="a.c"; [[ "axc" =~ "a.c" ]] && echo q_match || echo q_nomatch; [[ "a.c" =~ "a.c" ]] && echo lit_match || echo lit_nomatch; [[ "axc" =~ "a"$p ]] && echo mix_match || echo mix_nomatch; [[ "axc" =~ "$p" ]] && echo varq_match || echo varq_nomatch; [[ "axc" =~ $p ]] && echo varu_match || echo varu_nomatch; [[ "a.c" =~ a\.c ]] && echo esc_match || echo esc_nomatch; [[ "a.c" =~ "a\.c" ]] && echo qesc_match || echo qesc_nomatch'
same_as_bash_utf8 "read -N counts UTF-8 characters (#114)" \
    'printf "กขค" | { read -r -N 2 x; printf "%s (len=%d)\n" "$x" "${#x}"; }; printf "ก\nขค" | { read -r -N 3 x; printf "%s" "$x" | od -An -tx1; }'
# bash 5.2 (Ubuntu 24.04 arm64) reports status 0 on printf overflow while
# 5.3 reports 1, so compare only the saturated values, not $?.
same_as_bash "printf saturates out-of-range integers (#113)" \
    'printf "%d\n" 999999999999999999999; printf "%d\n" 0x10000000000000000; printf "%d\n" -999999999999999999999; printf "%u\n" 18446744073709551615'

same_as_bash "[ and test expand tilde, glob, brace, and handle missing ] (#196)" \
    'HOME="$PWD/tf_home"; mkdir -p "$HOME/tdir" tf_sub; touch tf_sub/match1; [ -d ~ ]; echo "t1:$?"; test -d ~/tdir; echo "t2:$?"; [ -d "~" ]; echo "t3:$?"; [ -d ~+ ]; echo "t4:$?"; [ -e tf_sub/match? ]; echo "g1:$?"; [ -e "tf_sub/match?" ]; echo "g2:$?"; [ -n {a,b} ]; echo "b1:$?"; [ -n "{a,b}" ]; echo "b2:$?"; c="]"; [ -n a "$c"; echo "c1:$?"; [ -n a; echo "m1:$?"; [; echo "m2:$?"'
expect "[ expands process substitution without hanging in FIFO mode (#196 #200)" "p1:0 p2:0 p3:0 ok hello" 0 \
    '[ -e <(echo hi) ]; p1=$?; ZISH_NO_DEV_FD=1 "'"$ZISH"'" -c "[ -e <(echo hi) ]"; p2=$?; p3=0; for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do ZISH_NO_DEV_FD=1 "'"$ZISH"'" -c "[ -e >(cat) ]" || p3=$?; done; out=$(ZISH_NO_DEV_FD=1 "'"$ZISH"'" -c "cat <(echo ok)"); out2=$(ZISH_NO_DEV_FD=1 "'"$ZISH"'" -c "echo hello > >(cat)" | cat); echo "p1:$p1 p2:$p2 p3:$p3 $out $out2"'

same_as_bash "return exits sourced scripts without unwinding callers (#197)" \
    'printf "echo s1; return 7; echo s_dead\n" > src_ret1.sh; printf "echo s2; false; return; echo s2_dead\n" > src_ret2.sh; printf "echo n1; source src_ret1.sh; echo n2:\$?; return 4; echo n_dead\n" > src_nested.sh; printf "echo e1; eval \"return 5\"; echo e_dead\n" > src_eval.sh; printf "(return 6); echo sub:\$?; return 3\n" > src_sub.sh; printf "inner() { return 9; }; inner; echo in:\$?; return 2\n" > src_fn.sh; source src_ret1.sh; echo "r1:$?"; source src_ret2.sh; echo "r2:$?"; source src_nested.sh; echo "r3:$?"; source src_eval.sh; echo "r4:$?"; source src_sub.sh; echo "r5:$?"; source src_fn.sh; echo "r6:$?"; outer() { source src_ret1.sh; echo "outer_after:$?"; return 8; }; outer; echo "r7:$?"; set -- orig1 orig2; source src_ret1.sh argA; echo "pos:$#:$1:$2"; return 1; echo "top:$?"'

same_as_bash "shopt promptvars default on and toggleable (#198)" \
    'shopt -q promptvars; echo "q1:$?"; shopt -u promptvars; echo "u:$?"; shopt -q promptvars; echo "q2:$?"; shopt -s promptvars; echo "s:$?"; shopt -q promptvars; echo "q3:$?"'
expect "shopt histappend reflects always-append history (#198)" "q1:0 s:0 u:1 q2:0" 0 \
    'shopt -q histappend; q1=$?; shopt -s histappend; s=$?; shopt -u histappend; u=$?; shopt -q histappend; q2=$?; echo "q1:$q1 s:$s u:$u q2:$q2"'
expect "shopt login_shell detects leading-dash argv[0] (#198)" "0" 0 \
    'exec -a -pzish "'"$ZISH"'" --norc -c "shopt -q login_shell; echo \$?"'
expect "shopt login_shell on with -l --norc (#198)" "0 0 0" 0 \
    '"'"$ZISH"'" -l --norc -c "shopt -q login_shell; q1=\$?; shopt -u login_shell; u=\$?; shopt -q login_shell; q2=\$?; echo \"\$q1 \$u \$q2\""'

same_as_bash "array assignment brace/pathname expansion (#201)" \
    'mkdir -p d201; touch d201/a.txt d201/b.txt d201/c.txt; a=(d201/*); echo "glob=${#a[@]} first=${a[0]}"; a=(x); a+=(d201/*); echo "append=${#a[@]} all=${a[*]}"; a=({p,q}{1,2}); echo "brace=${#a[@]} all=${a[*]}"; x="d201/*.txt"; a=($x); echo "var=${#a[@]} all=${a[*]}"; shopt -s nullglob; a=(d201/zzz*); echo "null=${#a[@]}"; shopt -u nullglob; a=("d201/*"); echo "quoted=${#a[@]} all=${a[*]}"; a=([2]=d201/*); echo "indexed=${#a[@]} all=${a[*]}"; f(){ local a=(d201/*); echo "local=${#a[@]}"; }; f; declare b=(d201/*); echo "declare=${#b[@]}"; shopt -s failglob; a=(d201/zzz*); echo "after_fail=${#a[@]}"'

expect "deeply nested extglob does not overflow the stack (#207)" 'rc=1' 0 \
    'p=$(python3 -c "print(\"@(\"*4000+\"a\"+\")\"*4000)"); [[ "" == $p ]]; echo "rc=$?"'

expect "redirect saves closed fds before opening target (#221)" 'first
rc=1' 0 \
    'echo first 3>f221; echo second >&3; echo "rc=$?"; exec 1>&-; : > /tmp/out221; echo leak; grep -q leak /tmp/out221 && exit 9; rm -f f221 /tmp/out221'

expect "source reads one open handle so FIFOs do not deadlock (#231)" 'sourced-ok
after' 0 \
    "rm -f sf231; mkfifo sf231; (sleep 0.2; printf 'echo sourced-ok\n' > sf231) & timeout 8 '$ZISH' --norc -c 'source sf231; echo after'; rm -f sf231"

same_as_bash "globstar dotfiles/dirs_only, !(pat) prefix, empty brace items (#243)" \
    'rm -rf gt243; mkdir -p gt243/sub; touch gt243/.hid gt243/a gt243/sub/.h2 gt243/sub/b; (cd gt243; shopt -s globstar; printf "<%s>\n" **; printf "<%s>\n" **/; [[ xb == !(a)b ]]; echo $?; set -- {a,}; echo $#; set -- {,}; echo $#; echo x{,}y); rm -rf gt243'

expect "session sync host write timeout honoured (#248)" 'OK' 0 \
    "bash '$PWD/tests/session_timeout_check.sh' '$ZISH'"

# glibc ERE extensions (/\</stacked quantifiers) vary by libc in bash; pin
# pzish's own behaviour rather than comparing against the host regex(3).
# {300} repeats are rejected by BSD libc regex(3) in bash but valid in pzish's
# pure-Zig ERE; pin them independently of the host regex implementation.
expect "regex ERE large repeat counts pinned (#246 review)" 'r1
r2
r3' 0 \
    't=$(printf "a%.0s" $(seq 1 300)); [[ "$t" =~ a{300} ]] && echo r1; [[ "$t" =~ (a){300} ]] && echo r2; [[ "$t" =~ ^a+$ ]] && echo r3'

expect "regex ERE glibc extensions pinned (#246 review)" 'wb
wb2
dq
nq' 0 \
    'p="\bfoo\b"; [[ "a foo b" =~ $p ]] && echo wb; p="\<foo\>"; [[ "a foo b" =~ $p ]] && echo wb2; [[ aaa =~ a** ]] && echo dq; [[ aaa =~ a+? ]] && echo nq'

same_as_bash "lexer/parser: quote/case-aware substitutions, braces, [[ RHS, keywords (#242)" \
    '(( x = $(printf 5; true $'"'"' '"'"') )); echo x=$x; echo $(( $(printf 5; true $'"'"' '"'"') + 1 )); echo $(case x in x) echo hi;; esac); cat <(case x in x) echo hi;; esac); [[ abc == $(echo abc) ]] && echo yes; [[ abc == `echo abc` ]] && echo yes; echo {a{b,c}}; echo ${x:-"}"} ; a\\=b; echo rc=$?; echo "a=$a"; echo hi > if; cat if; rm -f if; echo [[ ]] { }'

same_as_bash "time residuals: nested time, stderr timing, bare time (#296)" \
    'time time [[ a = a ]]; echo rc=$?; time for i in 1; do time [[ a = a ]]; echo inner=$?; done; echo rc=$?; x=$(time echo hi); echo "x=[$x]"; time; echo rc=$?; time -p; echo rc=$?'

same_as_bash "time round-2 nested/return/exit reports (#298)" \
    'time time true; echo rc=$?; time -p time true; echo rc=$?; time ! time true; echo rc=$?; f(){ time return 5; }; f; echo rc=$?; (time exit 3); echo rc=$?'

expect "time nested prints one report and POSIX wins (#298)" 'one=1
posix=1
noposix=0' 0 \
    "'$ZISH' -c 'time time true' 2> n1.err; echo one=\$(grep -c 's total' n1.err); '$ZISH' -c 'time time -p true' 2> n2.err; echo posix=\$(grep -c '^real ' n2.err); echo noposix=\$(grep -c 's total' n2.err); rm -f n1.err n2.err"

expect "bare time only before valid list terminators (#298)" 'rc=2
rc=2
rc=2
rc=2' 0 \
    "'$ZISH' -c 'time && echo hi' 2>/dev/null; echo rc=\$?; '$ZISH' -c 'time || echo hi' 2>/dev/null; echo rc=\$?; '$ZISH' -c 'time & wait' 2>/dev/null; echo rc=\$?; '$ZISH' -c 'case x in x) time;; esac' 2>/dev/null; echo rc=\$?"

expect "long && and || chains are not depth-capped (#297)" 'ok
ok' 0 \
    "python3 -c 'print(\"true\" + \" && true\"*2000 + \"; echo ok\")' > c297.sh; '$ZISH' --norc c297.sh; python3 -c 'print(\"true\" + \" || true\"*2000 + \"; echo ok\")' > c297b.sh; '$ZISH' --norc c297b.sh; rm -f c297.sh c297b.sh"

expect "time reserved-word prefix wraps pipelines and compounds (#267)" 'rc=0
rc=0
rc=0
rc=0
rc=0
1
rc=0
y
rc=0
in
rc=1' 0 \
    "'$ZISH' -c 'time [[ a = a ]]; echo rc=\$?; time ! false; echo rc=\$?; time ((1)); echo rc=\$?; time { true; }; echo rc=\$?; time (true); echo rc=\$?; time for i in 1; do echo \$i; done; echo rc=\$?; time if true; then echo y; fi; echo rc=\$?; time f(){ echo in; }; f; ! time true; echo rc=\$?' | grep -v 's total'"

same_as_bash "case leading-( patterns inside nested command substitution (#268)" \
    'new_dirs=$( ( printf "/a\n/b\n" ) | ( new_dirs=; while read -r p; do case ":$XDG:" in (*":$p:"*) :;; (*) new_dirs=${new_dirs:+${new_dirs}:}$p;; esac; done; echo "$new_dirs" ) ); echo "new_dirs=$new_dirs"'

same_as_bash "ulimit/umask use portable platform constants (#275)" \
    'ulimit -n >/dev/null && echo ulimit_ok; umask 027; umask; umask 022; umask'

same_as_bash "printf %q empty and wide numeric field (#276)" \
    'printf "%q\n" ""; printf "%600d" 1 | wc -c | tr -d " "; printf "%.600d" 1 | wc -c | tr -d " "'

same_as_bash "errtrace query and PIPESTATUS after status 48 (#278)" \
    'set -E; [[ -o errtrace ]] && echo yes || echo no; set +E; [[ -o errtrace ]] && echo yes || echo no; (exit 0); (exit 48); echo "${PIPESTATUS[@]}"'

same_as_bash "nocaseglob preserves distinct non-ASCII characters (#279)" \
    'd=$(mktemp -d); touch "$d/ก" "$d/ข"; (cd "$d" && shopt -s nocaseglob && echo ก*); rm -rf "$d"'

expect "cli: --help is not truncated at 1024 bytes (#280)" 'ok
long' 0 \
    "'$ZISH' --help > h280.txt; grep -q -- --allow-write h280.txt && echo ok; [ \$(wc -c < h280.txt | tr -d ' ') -gt 1024 ] && echo long; rm -f h280.txt"

same_as_bash "array subscripts: sparse negative printf -v, -v bounds, div0 (#281)" \
    'a[5]=x; printf -v "a[-1]" y; echo "0=${a[0]} 5=${a[5]}"; a=(hi); [[ -v "a[-99]" ]] && echo set || echo unset; x=abc; echo "${x:1/0}"; echo rc=$?'

same_as_bash "type keywords, getopts OPTIND, eval -- (#282)" \
    'type if; type -t if; command -V if; eval -- echo hi; OPTIND=99999999999999999; getopts a x -a; echo "rc=$? x=$x OPTIND=$OPTIND"'

expect "legacy set option off consumes its value (#282)" 'ok' 0 \
    'set -e; set errexit off; false; echo ok'

same_as_bash "array modifier replacement does not use freed operand (#269)" \
    'a=(foo bar); echo "${a[@]/foo/baz}"; echo "${a[*]/bar/qux}"'

expect "lexer: >16 KiB word with a quoted suffix does not panic (#270)" '17002' 0 \
    "f=big270.sh; printf 'echo ' > \$f; head -c 17000 /dev/zero | tr '\\0' a >> \$f; printf '\"b\"\n' >> \$f; '$ZISH' \$f | wc -c | tr -d ' '; rm -f \$f"

expect "regex: non-Latin-1 UTF-8 with \\w does not panic (#271)" 'match
ascii' 0 \
    'x="ก"; p="\w"; [[ "$x" =~ $p ]] && echo match || echo nomatch; [[ "abc" =~ $p ]] && echo ascii'

same_as_bash "append to unset array creates it (#272)" \
    'unset a; a+=(x); echo "${a[@]}"; unset b; b+=(); echo "n=${#b[@]}"'

same_as_bash "declare -i on existing variable keeps value and does not crash (#273)" \
    'x="a=1,b=2,c=3,d=4,e=5,f=6,g=7,h=8,i=9,j=10,k=11,l=12,m=13,n=14,o=15,p=16,q=17,r=18,s=19,t=20"; declare -i x; echo "$x"'

same_as_bash "heredoc after quoted (( (#277)" \
    'echo "(("; cat <<EOF
hello
EOF'

expect "CLI -s, -n diagnostics, bare -, -v, --rcfile, --noprofile (#249)" '1=foo
DASH
n_rc=2
c_rc=2
arg=pzish: option requires an argument: -o
echo V
V
EXPLICIT_RC
done
done' 0 \
    "bash '$PWD/tests/cli_check.sh' '$ZISH'"

expect "EXIT trap on errors/override and wait with multiple pids (#245)" 'bye
rc=127
rc=42
rc=2' 0 \
    "'$ZISH' -u -c 'trap \"echo bye\" EXIT; echo \$unset' 2>/dev/null; echo \"rc=\$?\"; '$ZISH' -c 'false; trap \"exit 42\" EXIT'; echo \"rc=\$?\"; '$ZISH' -c '(sleep 0.02; exit 1) & a=\$!; (sleep 0.02; exit 2) & b=\$!; wait \$a \$b; echo rc=\$?'"

expect "SIGINT trap, ERR trap once per frame, set -E errtrace (#244)" 'int
done
E
end
E
E
end
hBEc' 0 \
    'trap "echo int" INT; (kill -INT $$); echo done; trap "echo E" ERR; f(){ false; }; f; echo end; set -E; f; echo end; echo $-'

same_as_bash "long &&/|| and redirect chains do not hit traversal limit (#241)" \
    'p=$(python3 -c "print(\"echo a\" + \" && echo a\"*63)"); eval "$p" | wc -l; r=$(python3 -c "print(\" \".join(\">rr\"+str(i) for i in range(3,67)))"); eval "echo x $r" >/dev/null; echo "rc=$?"; rm -f rr[0-9]*'

same_as_bash "quoted tilde stays literal in command names, redirects, [[ ]], case (#240)" \
    '"~" 2>&1 | sed -E "s/^[^:]*: (line [0-9]+: )?//"; HOME=/tmp/d240; echo data > "~/redir" 2>&1 | sed -E "s/^[^:]*: (line [0-9]+: )?//"; [[ "~" == "~" ]]; echo $?; case "~" in "~") echo y;; *) echo n;; esac; rm -rf /tmp/d240'

expect "arith readonly, nounset, sparse negative subscript (#239)" 'rc=1 x=5
5' 127 \
    'readonly x=5; (( x=7 )); echo "rc=$? x=$x"; a[1]=5; echo $((a[-1])); set -u; echo $((zz_unset+1))'

same_as_bash "scalar/array conversion, a[0]+=, sparse and negative indices (#238)" \
    'a=old; a[0]=new; echo $a; a=hello; a[1]=world; echo "${a[@]}"; a=x; a+=(y); echo "${a[@]}"; a=(1 2); a=x; echo "n=${#a[@]} all=${a[*]}"; a=(x); a[0]+=y; echo "${a[0]}"; a=([2]=x [5]=y); printf "idx=<%s> " "${!a[@]}"; echo; printf "val=<%s> " "${a[@]}"; echo; a=(x); a[5]=y; echo "${a[-1]} ${!a[@]}"; unset "a[-1]"; echo "[${a[5]}]"'

same_as_bash "regex ERE: captures, anchors, leftmost-longest, invalid (#246 review)" \
    't=$(printf "a%.0s" $(seq 1 300)); [[ "$t" =~ ^a+$ ]] && echo r3; [[ ab =~ (a)b ]] && echo "g1=${BASH_REMATCH[1]}"; [[ abc =~ ((a|ab))c ]] && echo "g2=${BASH_REMATCH[1]}"; [[ a =~ (^a) ]] && echo a1; [[ a =~ (a$) ]] && echo a2; [[ a =~ x|^a ]] && echo a3; [[ abc =~ (a|ab)+c ]] && echo "q1=${BASH_REMATCH[1]}"; [[ "" =~ (a?){2} ]] && echo q2; [[ b =~ (a)|(b) ]] && echo "u0=${BASH_REMATCH[0]}|u1=${BASH_REMATCH[1]}|u2=${BASH_REMATCH[2]}"; [[ ab =~ a|ab ]] && echo "ll=${BASH_REMATCH[0]}"; [[ aaa =~ a{2,1} ]]; echo $?; p="("; [[ a =~ $p ]]; echo $?; p="*a"; [[ "*a" =~ $p ]]; echo $?'

same_as_bash "test/[[ syntax, arith operands, ERE and BASH_REMATCH (#237)" \
    '[ -z "]" ]; echo $?; test "]" = "]"; echo $?; test ! a = b; echo $?; [[ 1+1 -eq 2 ]]; echo $?; [[ 010 -eq 10 ]]; echo $?; [[ 0x10 -eq 16 ]]; echo $?; [[ a =~ a|b ]]; echo $?; [[ abab =~ ^(ab)*$ ]]; echo $?; [[ aaa =~ ^a{3}$ ]]; echo $?; [[ abc =~ b(.) ]]; echo "${BASH_REMATCH[1]}"; touch f237; chmod 010 f237; [ -x f237 ]; echo $?; [ /no/such -ot /etc/passwd ]; echo $?; rm -f f237'

same_as_bash "extglob in patsub, replacement escaping, bounded scan (#236)" \
    'shopt -s extglob; x=abc; echo "${x//@(a|c)/X}"; printf "%s\n" "${x/a/\&}" "${x/a/&}"; x=$(printf "a%.0s" $(seq 1 4000)); y=${x//*b/X}; echo ${#y}'

same_as_bash 'paramexp hex/tilde offsets, ${@:0}, array modifiers, @Q (#235)' \
    'x=abcde; echo "${x:0x2} ${x:~1+1}"; a=(foo bar baz); echo "${a[@]#b}"; set -- foo bar; echo "${*#f}"; x=hi; echo "[${x[@]}]"; echo "len=${#-}"; x=$'"'"'a\nb'"'"'; printf "%s" "${x@Q}"; echo'

same_as_bash "quoted defaults and nounset in all param forms (#234)" \
    'unset y; echo "[${y:-'"'"'c d'"'"'}]"; set -u; echo "${x:-def}"; echo "${#x}"'
expect "paramexp := honours readonly and nounset covers all forms (#234)" '' 1 \
    'readonly x; echo "${x:=1}"'

same_as_bash "unset/export validate names, bad negative subscript, env unset (#233)" \
    'set -- a b; unset 1; echo "$# [$1] [$2]"; export "a-b=1"; echo "rc=$?"; a=(x y); unset "a[-5]"; echo "0=[${a[0]}] 1=[${a[1]}]"; declare -i x=1; unset x; x=1+2; echo "$x"'
expect "unset inherited env hides it from expansion (#233)" '[] 0' 0 \
    'FOO=bar '"'$ZISH'"' --norc -c "unset FOO; echo \"[\$FOO] \${#FOO}\""'

same_as_bash "local saves/restores arrays and attrs; declare -g (#232)" \
    'a=(1 2); f(){ local -a a=(9); }; f; echo "${a[*]}"; f(){ local -r x=1; }; f; x=2; echo "$? $x"; x=abc; f(){ local -i x=5; }; f; x=7+8; echo "$x"; x=1; f(){ local x; echo "[$x]"; }; f; f(){ declare -g x=1; }; f; echo "[$x]"'

same_as_bash "read -a, -N partial/delimiter, escaped splitting, -u validation (#230)" \
    'read -a arr <<< "x y z"; echo "${#arr[@]}:${arr[1]}"; printf abc | { read -N 5 x; echo "rc=$? x=[$x]"; }; printf "a:b" | { read -N 3 -d : x; printf "%s" "$x" | od -An -tx1; }; printf "a\\ b c\\n" | { read x y; echo "[$x][$y]"; }; read -u abc x </dev/null; echo "rc=$?"'

same_as_bash "errexit does not leak into command substitutions (#229)" \
    'set -e; echo "$(false; echo ok)"; echo "$(false; echo ok)" | cat'

same_as_bash "forked child error statuses match bash (#228)" \
    '(set -e; false); echo $?; (set -e; (exit 42)); echo $?; (echo "${x:?boom}"); echo $?'

same_as_bash "PIPESTATUS reflects the previous command, not reset before expansion (#227)" \
    'false | true; echo "${PIPESTATUS[@]}"; false; echo ${PIPESTATUS[@]}; (exit 3); echo ${PIPESTATUS[@]}; false | true; x="${PIPESTATUS[*]}"; echo "$x"'

expect "prefix assignment expansion errors abort the command (#226)" '' 1 \
    'A=$((1/0)) true; echo not_reached'

expect "shell PATH respected on exec, command -p, empty PATH component (#225)" 'miss=127
cp=0
ok' 0 \
    'PATH=/nonexistent; ls >/dev/null 2>&1; echo "miss=$?"; command -p cat /dev/null; echo "cp=$?"; PATH=/usr/bin:/bin; mkdir -p d225; printf "#!/bin/sh\necho ok\n" > d225/cmd225; chmod +x d225/cmd225; (cd d225; PATH=:/bin cmd225); rm -rf d225'
expect "process substitution wait does not deadlock and >16 slots leave no FIFO (#224)" 'hi
done
0' 0 \
    "timeout 10 '$ZISH' --norc -c \"echo hi > >(cat); wait; echo done\"; rm -f /tmp/pzish-psub-*; ZISH_NO_DEV_FD=1 timeout 10 '$ZISH' --norc -c \"cat <(echo 1) <(echo 2) <(echo 3) <(echo 4) <(echo 5) <(echo 6) <(echo 7) <(echo 8) <(echo 9) <(echo 10) <(echo 11) <(echo 12) <(echo 13) <(echo 14) <(echo 15) <(echo 16) <(echo 17) >/dev/null\"; ls /tmp/pzish-psub-* 2>/dev/null | wc -l"

expect "multi-digit fd redirects are not truncated (#223)" 'rc=1
rc=1
hi
rc=0' 0 \
    "'$ZISH' -c \"echo hi 2>&10; echo rc=\\\$?\"; '$ZISH' -c \"echo hi >&20; echo rc=\\\$?\"; '$ZISH' -c \"echo hi 2>&1; echo rc=\\\$?\""

expect "n<<< targets fd n without clobbering stdin; invalid n>&word fails (#222)" 'ORIGINAL
rc=1
rc=1' 0 \
    'printf "ORIGINAL\n" | '"'$ZISH'"' -c "cat 3<<<HERESTR"; printf "ORIGINAL\n" | '"'$ZISH'"' -c "cat 3<<<HERESTR >/dev/null; cat"; '"'$ZISH'"' -c "echo hi 4>&foo; echo rc=\$?"; '"'$ZISH'"' -c "echo hi 4<&foo; echo rc=\$?"'

same_as_bash "force redirect >| truncates existing files even with noclobber (#220)" \
    'printf abcdefghij > f220; printf XY >| f220; echo "$(cat f220) $(wc -c < f220)"; set -C; printf Z >| f220; echo "$(cat f220) $(wc -c < f220)"; rm -f f220'

expect "heredoc literal delimiter, unterminated body, blank line, arithmetic (#219)" 'body
EOF
hello
 0a
arith_ok' 0 \
    'printf "x=EOF; cat <<\$x\nbody\nEOF\n" | '"'$ZISH'"' 2>/dev/null; printf "cat <<EOF\nhello\n" | '"'$ZISH'"' 2>/dev/null; printf "cat <<EOF\n\nEOF\n" | '"'$ZISH'"' | od -An -tx1; '"'$ZISH'"' -c "(( 1 << 2 )); echo arith_ok"'

expect "large scripts over 64 KiB via file, stdin and source (#217)" 'lines=10002 first=start last=end x=10000
lines=10002 first=start last=end x=10000
lines=10002 first=start last=end x=10000' 0 \
    "python3 -c 'open(\"big217.sh\",\"w\").write(\"echo start\n\" + \"echo x\n\"*10000 + \"echo end\n\")'; '$ZISH' --norc big217.sh > out217; echo \"lines=\$(wc -l < out217) first=\$(head -1 out217) last=\$(tail -1 out217) x=\$(grep -cx x out217)\"; '$ZISH' --norc < big217.sh > out217; echo \"lines=\$(wc -l < out217) first=\$(head -1 out217) last=\$(tail -1 out217) x=\$(grep -cx x out217)\"; '$ZISH' --norc -c 'source big217.sh' > out217; echo \"lines=\$(wc -l < out217) first=\$(head -1 out217) last=\$(tail -1 out217) x=\$(grep -cx x out217)\"; rm -f big217.sh out217"

same_as_bash "repeated unset and unset -f free keys (#215)" \
    'unset x; unset x; echo "x=[${x-unset}]"; f(){ echo f; }; unset -f f; f; echo "rc=$?"; for ((i=0;i<2000;i++)); do unset x; unset -f f; done; echo done'

same_as_bash "prefix assignment error and fast paths restore state (#213)" \
    'set -u; (A=1 B=$MISSING true); echo "after_unbound=$A:${B-unset}"; x=1 true; echo "after_true=[${x-unset}]"; x=1 false; echo "rc=$? after_false=[${x-unset}]"; for ((i=0;i<1000;i++)); do x=abcdefghijklmnop true; done; echo "after_loop=[${x-unset}]"'

same_as_bash "echo fast path expands dynamic specials and long arith (#211)" \
    'echo HELLO $((123456789)) | cat; set -eu; echo "flags=[$-]" | cat; A=$(printf "a%.0s" $(seq 1 250)); echo X $A$((123456789)) | cat | wc -c; r=$RANDOM; [[ $r =~ ^[0-9]+$ ]] && echo random_ok || echo random_bad'
expect "read -t inf/nan/huge rejects cleanly without panic (#210)" 'read: invalid timeout specification
rc=1
read: invalid timeout specification
rc=1
rc=1' 0 \
    'read -t inf x </dev/null 2>&1; echo "rc=$?"; read -t nan x </dev/null 2>&1; echo "rc=$?"; read -t 1e300 x </dev/null 2>/dev/null; echo "rc=$?"'

same_as_bash "alias redefinition keeps the live map key (#206)" \
    'alias a="echo first"; alias a="echo second"; alias a; unalias a; alias a; echo "rc=$?"'

same_as_bash "duplicate prefix assignments restore state once (#205)" \
    'A=oldA; B=oldB; A=1 A=2 B=3 B=4 echo ok; echo "$A|$B"; unset B; B=1 B=2 true; echo "[${B-unset}]"; A=old; A=1 A=2 A=3 echo ok; echo "$A"; A=1 A=2 A=3 env | grep "^A="'

same_as_bash "paramexp operand arithmetic does not dangle var_value (#204)" \
    'x=foobarvalue; echo "[${x#$((x=5))}]"; x=abcdef; echo "[${x:(x=2)}]"; x=abcdef; echo "[${x/$((x=1))/Z}]"; x=foobar; echo "[${x%$((x=3))}]"'

same_as_bash "array elements with quoted command substitutions (#218)" \
    'a=($(echo "a b")); echo "n1=${#a[@]} [${a[0]}] [${a[1]}]"; a=("$(echo "a b")"); echo "n2=${#a[@]} [${a[0]}]"; a=($(echo a\ b)); echo "n3=${#a[@]} [${a[0]}] [${a[1]}]"; a=("$(echo "a b")" z); echo "n4=${#a[@]} [${a[0]}] [${a[1]}]"'

same_as_bash "positional parameters above 99 cleared on shrink/function/source (#202)" \
    'printf "echo src:\$#:\${100}:\${150}; set -- s1 s2\n" > pos202.sh; set -- $(seq 1 150); echo "n=$# 100=${100} 150=${150}"; set -- a b; echo "set: n=$# 100=[${100}] 150=[${150}]"; set -- $(seq 1 150); f(){ :; }; f $(seq 1 150); echo "after f: n=$# 150=[${150}]"; g(){ set -- x y; echo "in g: n=$# 100=[${100}] 150=[${150}]"; }; g $(seq 1 150); echo "after g: n=$# 150=[${150}]"; set -- $(seq 1 150); source pos202.sh; echo "after source: n=$# 100=[${100}] 150=[${150}]"'

# Invocation: same argv to both shells. -c is a boolean flag and the command
# is the first operand, so options may follow it. Claude Code runs
# `$SHELL -c -l '<cmd>'`; pzish used to take `-l` as the command string.
argv_same_as_bash() {
    local name="$1"; shift
    selected "$name" || { SKIP=$((SKIP + 1)); return; }
    if [ ! -x "$BASH_BIN" ]; then SKIP=$((SKIP + 1)); return; fi
    local got want gs ws rc_home="$WORK/.argv_home"
    mkdir -p "$rc_home"
    got=$(cd "$WORK" && HOME="$rc_home" timeout 10 "$ZISH" "$@" 2>/dev/null); gs=$?
    want=$(cd "$WORK" && HOME="$rc_home" timeout 10 "$BASH_BIN" "$@" 2>/dev/null); ws=$?
    # bash prints a root-account warning to stdout for login shells, which is
    # an artefact of running the CI VM as root, not shell behaviour to match.
    if [ "${want%%$'\n'*}" = "We recommend that you create a non-root account and use su(1) for root access." ]; then
        want=${want#*$'\n'}
    fi
    if [ "$got" = "$want" ] && [ "$gs" = "$ws" ]; then
        report_pass "$name"
    else
        report_fail "$name" "$want (status $ws)" "$got (status $gs)" "argv differential: $*"
    fi
}
argv_same_as_bash "argv: -c CMD NAME ARG"        -c 'echo $0 $1' n x
argv_same_as_bash "argv: -c -l CMD (options after -c)" -c -l 'echo $0:$1' a b
argv_same_as_bash "argv: clustered -lc"          -lc 'echo lc $0' zz
argv_same_as_bash "argv: -c -- CMD"              -c -- 'echo dd'
argv_same_as_bash "argv: operand after CMD is \$0" -c 'echo $0' -l
argv_same_as_bash "argv: -c without operand"     -c
argv_same_as_bash "argv: --profile as a later argument passes through" -c 'printf "[%s]" "$@"' _ aws --profile prod
argv_same_as_bash "argv: shopt login_shell off without -l (#198)" -c 'shopt -q login_shell; echo $?; shopt -s login_shell; echo $?; shopt -q login_shell; echo $?'
argv_same_as_bash "argv: shopt login_shell on with -l (#198)" -l -c 'shopt -q login_shell; echo $?; shopt -u login_shell; echo $?; shopt -q login_shell; echo $?'

# ---------------------------------------------------------------------------
printf '\n'
# ---------------------------------------------------------------------------
total=$((PASS + FAIL))
if [ "$FAIL" -eq 0 ]; then
    green "ALL GREEN"; printf ' — %d passed' "$PASS"
    [ "$SKIP" -gt 0 ] && printf ', %d skipped' "$SKIP"
    printf '\n\n'
    exit 0
else
    red "RED"; printf ' — %d/%d failed\n' "$FAIL" "$total"
    for n in "${FAILED[@]}"; do printf '  %s\n' "$(red "· $n")"; done
    printf '\n'
    exit 1
fi
