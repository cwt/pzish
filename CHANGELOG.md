# changelog

pzish keeps its own `pzish-v<semver>` release line (fork baseline: upstream `zish 0.26.4`). The `v0.26.x` entries below are upstream history.

## pzish-v0.3.3

### fixed
- Reserved-word `time` round-2 semantics: consecutive `time`/`!` prefixes collapse into one timing report (any `-p` selects POSIX), bare `time` is restricted to valid list terminators/closers, and `time return` unwinds without printing while `exit`/`break`/`continue` retain reports (#298).

## pzish-v0.3.2

### fixed
- Portable `ulimit`/`umask` (std.posix RLIMIT_NOFILE + mode_t), `printf` empty `%q` and wide numeric fields (#275, #276).
- `errtrace` shell-option query, `PIPESTATUS` after status 48, `nocaseglob` Unicode folding, `--help` streaming, shared array subscript bounds and arithmetic-error propagation (#278–#282).
- `type` keywords, legacy `set option off`, explicit-argument `getopts` with 64-bit OPTIND, and `eval --` space handling (#282).
- Session/trace/compat hardening (`.ctl` cleanup, usage overflow, monotonic write deadline, FIFO lstat, NUL path validation) and fork-time allocator rebasing for all managed containers (#274, #284).
- Interactive/vim/history/prompt/sanitize state and overflow fixes, plus portability cleanup (#285–#286).
- `time` reserved-word prefix: nested `time`, bare `time`/`time -p`, stderr timing reports (#296).
- Long `&&`/`||` chains no longer hit a 1024-depth traversal cap; AST clone/destroy and traversal are iterative (#287, #297).
- Performance/architecture cleanups: buffered feat stdin, zero-alloc PATH completion scan, StaticStringMap/stringToEnum tables, SIMD expansion scan, regex/crypto allocation fast paths, comptime seccomp BPF, and feat cleanups (#288–#295).

## pzish-v0.3.1

### fixed
- `${arr[@]/pat/rep}` no longer reads a freed replacement operand, and `${arr[@]}`/`${arr[*]}` no longer leaks its join buffer (#269).
- Lexer token buffers grow past the 16 KiB fast-path cap, fixing panics on long words followed by quotes/escapes and `$'...'` sentinel corruption (#270).
- `\w`/`\b` regex classes no longer panic on non-Latin-1 UTF-8 input (#271).
- Appending to an unset array with `a+=(...)` creates the array instead of panicking (#272).
- Bare `declare -i x`/`local -i x` no longer dereferences a stale variable-map pointer after arithmetic rehash (#273).
- Heredocs after quoted `((` are detected correctly again (#277).
- Password-mode history validation decodes the 40-byte wire `EntryHeader` via `EntryHeader.fromBytes`, uses `randomSecure` for keys/nonces/salts, wipes temporary secrets, and writes key/salt files atomically (#283).

## pzish-v0.3.0

### added
- `time` is now a reserved-word pipeline prefix: `time [[ ]]`, `time !`,
  compound commands, loops, functions and pipelines all time and return the
  wrapped status; `time -p` uses POSIX format and benchmark options
  (`-n/-w/-H/-q/-v`) stay on the builtin path (#267).
- CLI options `-s`, `-n` (syntax-check with diagnostics and a 16 MiB stdin
  cap), `-v`, `--rcfile`, `--noprofile` and bare `-` are honored (#249).
- `declare -g`, `set -E` / `errtrace`, full `BASH_REMATCH` group spans,
  nested brace expansion, extglob-aware pattern substitution, and
  `${@:0}` / array modifier fixes (#232, #235, #236, #237, #238, #243, #244).
- Pure-Zig UTF-8 ERE regex engine for `[[ =~ ]]`, independent of the OS
  locale, with leftmost-longest alternation, invalid-pattern status 2 and
  glibc word-boundary extensions (#237).

### changed
- **Breaking for trace harnesses:** session tracing is now opt-in via
  `ZISH_TRACE_FD`; an inherited fd 3 is left untouched, and `"ts"` is wall
  clock epoch ms rather than monotonic uptime (#250). `workdir` sandbox
  attestation is accurate (#251).
- Self-referencing aliases re-lex their text and arguments so quoted values
  survive; `mosh`-style `--server="env LANG=..."` aliases now work.
- Single ownership consolidated for positional parameters, array element
  expansion, child environment, heredoc preprocessing, feat binary
  resolution and feat stdin/JSON helpers (#255, #266).
- Debug log truncation, explicit diagnostics writer (pure `stderr()` getter),
  stat-based PATH cache, no per-command history fsync, stack pipeline
  buffers, and exact-sized stdin buffers (#256, #257, #261).

### fixed
- 65 reported issues (#204–#268) covering leaks, fd safety, signal/trap
  propagation, redirections, arithmetic, parameter expansion, globbing,
  completion, line editing, interactive error recovery, pty/job control,
  session feats, parser quote/case-aware scanners and feat security
  (hardened tar extraction, atomic key saves, bounded JSON/bus/web/budget
  state, argv bounds checks).
- Full CI green on Zig 0.16.0 and 0.17.1 across Linux, macOS and BSD.

## pzish-v0.2.2

### changed
- ReleaseSafe builds on Zig 0.17+ select `smp_allocator` instead of `SafeAllocator` via a comptime version/mode check, recovering 2-2.5x on allocation-heavy loops; 0.16 builds and Debug builds keep their previous allocator (#203). Bounds, overflow and alignment checks are unchanged, but ReleaseSafe on 0.17+ no longer reports shell-allocation leaks or canary/UAF/double-free errors.

## pzish-v0.2.1

### fixed
- Array assignment elements now run the full brace, variable, IFS and pathname expansion pipeline, honouring `nullglob`/`failglob`/`dotglob`/`nocaseglob`/`globstar` and keeping quoted glob characters literal; `declare`/`local` with a `name=(...)` RHS also creates an array (#201).
- Positional parameters above `$99` are cleared when the argument list shrinks via `set --`, function returns, or `source`, leaving no stale `${100}+` values (#202).

## pzish-v0.2.0

### added
- Multi-OS feat catalog: release tarballs and `index.jsonl` now cover Linux, macOS, FreeBSD, OpenBSD, NetBSD and DragonFly, each entry carrying `os` and `arch`. `gf` filters the index by both, so non-Linux hosts no longer match Linux ELF entries (#199).
- `shopt` options `login_shell` (reflects `-l`/`--login` or a leading-dash `argv[0]`), `promptvars` (expands `$var`, `$(cmd)` and `$(( ))` in `PS1`), and `histappend` (#198).

### fixed
- `return` works inside sourced scripts and exits with status 2 at top level, as in bash, so `/etc/bashrc` and `/etc/profile.d/*` guards no longer error out (#197).
- `[` / `test` expand unquoted `~`, globs, braces and process substitutions, and a missing `]` reports `[: missing ]` on stderr with status 2 (#196).
- Builtin output from `~/.pzishrc` is flushed before the first prompt (#195).
- Process substitution cleanup runs after every top-level command, and FIFO-mode `<(cmd)` / `>(cmd)` no longer leave a child blocked holding stdout (#200).
- `zig build test` no longer leaves orphaned `history.d` directories in the repo root (#194).

## pzish-v0.1.0

- First release of the independent pzish line: static-musl Linux, macOS, FreeBSD, OpenBSD, NetBSD and DragonFly binaries with checksums, `.deb` packages, and the `gf` feat catalog.
- macOS arm64 foreground job handover and `$(...)` job-control fixes (#190, #191, #193); `install.sh` smoke-test fix (#192).

## v0.26.4

### fixed
- `type FUNC` prints `<name> is a function` followed by the formatted function definition, matching bash (#32).
- `hash` with no arguments matches bash's `hits`/`command` table format (with per-command execution hit counts) and `hash: hash table empty` message (#33).
- Decoded `$'\x01'`..`$'\x05'` control bytes inside mixed words (`x$'\x01'y`, assignments, `echo`, `[[ == ]]`, alias rewrites) no longer collide with internal lexer sentinels (#34).

## v0.26.3

### added
- `gf screen <dir>` to run the jevx rubric screen on a source package directory, plus the `benchmark/screen` corpus and threshold harness.

### fixed
- Non-interactive `pzish -c` and scripts running under a controlling `/dev/tty` no longer touch terminal job control or stop children with `SIGTTOU` (`rc=150`) (#39).
- Comment-only `-c` strings, `eval` inputs, and sourced scripts are a valid no-op (status 0) instead of `error.EmptyInput` (#40).
- Leading or consecutive semicolons (`; echo hi`, `echo hi; ; echo bye`) are syntax errors instead of being silently skipped; `for`/`select` accept newlines after `;` before `do` (#41).
- `{` and `}` follow POSIX/bash reserved-word rules: `{ echo hi }` requires a separator before `}`, `echo {` / `echo }` / `echo }a` treat braces as literal arguments, and unmatched `{` inside a word no longer swallows whitespace (#42).

## v0.26.2

### fixed
- Unquoted expansions in command position (`$B`, `$(...)`, backticks) field-split and glob like any other word, matching bash.
- Unmatched closing tokens (`)`, `}`, `fi`, `done`, `esac`, `;;`, ...) at top level or inside a `case` arm are parse errors instead of silently executing the prefix and dropping the rest of the input (#36).
- An unquoted `(` after a command word (`echo(hi`, `echo() echo hi`) is a parse error instead of silently swallowing the parens; POSIX and `function` definitions accept newlines before the body and any compound command body (#37).
- Parse and syntax errors exit with status 2 instead of 1, matching bash (#38).

## v0.26.1

### changed
- Built with Zig 0.17 (was 0.16). Arch's `zig` package is 0.17, so the AUR package builds again.

### fixed
- Terminal attributes are read and set with the kernel ioctls instead of libc: under Zig 0.17, `std.c.termios` no longer matches glibc's `struct termios`, and the interactive shell crashed at startup.

## v0.26.0

### fixed
- `-c` is a flag and the command is the first operand, so `pzish -c -l CMD` and `pzish -lc CMD` work as in bash (#9). `--profile` directly after the command string is refused.
- Exec failures are reported by the command on its own stderr, after its redirections, with 126/127 as in bash (#10, #11).
- `hash NAME` is silent and fails on a miss (#12). `exec -a NAME` and `exec -l` (#13).
- Quoting inside a word: quoted parts of a mixed word are not split or globbed, and `${x+word}` operands keep their own quoting, so `${1+"$@"}` works (#14, #15).
- Heredocs inside `eval` and inside `"$(...)"`; `\$`, `` \` `` and `\\` in unquoted heredoc bodies (#16, #17, #18).
- Quoted words longer than 1 KiB are no longer cut short (#19).
- A `}` glued to a quote or expansion no longer drops the rest of the line (#20).
- Brace expansion skips quoted text and works after a quoted prefix (#21).
- `case` and `[[ == ]]` match quoted pattern characters literally (#22).
- Parse errors go to stderr (#23). Alias expansion keeps argument quoting (#24).
- `"$*"` joins with the first character of IFS (#25).
- `${x%"pat"}`, `${x#"pat"}`, `${x/"pat"/"rep"}`: quotes are removed and quoted parts match literally; `\/` is a literal slash in `${x//pat/rep}` (#26).
- Several process substitutions in one command each get their own command, and `< <(cmd)` / `> >(cmd)` work as redirect targets (#27).
- A quoted `(` or `)` inside `$(...)` no longer ends it (#28).
- `printf -v NAME` (#30).
- A quoted glob character next to an unquoted one (`"app/[id]"/*`) matches literally and the word still globs (#35).

### added
- `shopt` for the options pzish implements: `expand_aliases`, `nullglob`, and turning `extglob` off. Other names are an error, not a silent no-op (#29).

### changed
- Aliases expand only in interactive shells or after `shopt -s expand_aliases`, as in bash. Scripts and `pzish -c` that relied on aliases need that line (#31).

pzish now works as Claude Code's shell (`CLAUDE_CODE_SHELL` pointing at a symlink named `bash`).

## v0.25.5

### added
- `jevx -V` / `--version`.

### changed
- `jevx --help` says what `-v` does: with `-l`, print the failing lines instead.

## v0.25.4

### added
- `jevx --local` (`set local`, `JEVX_BACKEND=shingi`): ask a local Shingi over an owner-checked Unix socket, nothing sent elsewhere.

### changed
- `jevx` prints numbers to 3 decimals (`DECIMALS`); gates and `-j` keep full precision.

## v0.25.3

### added
- `.deb` for Debian, Ubuntu and Proxmox (amd64, arm64), built and install-tested
  in CI and attached to each release.
- `jevx` feat: typed decisions from a model, one line each.
- `gf` runs a jev screen before the agent review on install.

### changed
- Release binaries are static musl, so they run on any Linux distro.
- Feats are tiered: `core` (ships with the shell), `tooling`, `all`. Select with
  `-Dfeats=`.
- `pen` and `aur` moved to the rotko-feats repo and install through `gf`.
- README rewritten to be shorter.

## v0.25.2

### fixed
- Words after a redirection (`echo a 2>/dev/null b`) and redirect-only commands
  (`>file`) were parse errors.
- `printf -- fmt` strips the `--`.
- `echo $x` field-splits and globs the unquoted expansion.
- `$$` is the shell's pid, fixed at startup, so it is the same in subshells and
  command substitution.

## v0.25.0

### added
- `# zish-deps: web calc` in a script's header names the feats it needs. If one
  is missing, pzish refuses to run the script (status 127) and says which.
  `feat deps <file>` checks statically, and `feat need <name>` checks at runtime.

### fixed
- `$(( ))` evaluated `${x:-0}`, `${x}${x}`, `$(cmd)` and backticks to 0 without
  an error. The expression text is now expanded first, then evaluated, as in
  bash, so `x="1+2"; $(( $x * 2 ))` is 5.
- Arithmetic errors were silent. They now print bash's message, and they're
  fatal in a non-interactive shell, as in bash.
- `a=b; b=a; $(( a ))` segfaulted. It now stops at depth 1024 with bash's
  "expression recursion level exceeded".
- A literal wider than 64 bits panicked. It now wraps, as in bash.
- An array subscript is an arithmetic expression: `${a[i+1]}`,
  `${a[${#a[@]}-1]}` and `${a[-1]}` work.
- `x=$((1+2))$((3+4))` assigned 3 instead of 37.

## v0.24.0

### added
- A file without a shebang runs as a script (POSIX ENOEXEC behaviour).
- `set -f` / `set -o noglob`, and `$-`.
- Binary files are refused with 126 instead of being parsed.

### fixed
- Seven feats leaked their argv, and `cnt` leaked the file it counted.

### changed
- `build.zig` is the only place that compiles feats. The Makefile and test
  suites had their own lists, and those had drifted.
- Feat rubrics are compiled into the feat binary.
- The nix build uses `--release=safe` (it was `fast`).

## v0.23.1

### fixed
- A line continuation after a quoted word corrupted that word
  (`echo 'xaa' \` then `"A"` printed `Aaa A`).
- `feat list --json` had empty summaries.
- `feat` errors print the usage line.

### changed
- The AUR package ships the standard feats in `/usr/share/pzish/feats`.

## v0.23.0

### added
- `feats/lib/feat.zig`, a shared helper library for feats.
- `bus` feat: a durable message log between agents.
- `feat list --json`, `session list --json`, `pzish --version --json`.
- `agent --turns N`.

### fixed
- Commands with more than 256 arguments lost the extra arguments.
- The parser refused commands over 256 arguments and scripts over about 400 lines.
- An empty case arm (`a) ;;`) was a parse error.
- `printf '%*s'` ignored the `*` width.
- Feats exited 0 instead of 141 on SIGPIPE.
- `web fetch` hid curl failures.
- `budget tree` dropped long account ids.

## v0.22.0

### added
- Core feats ship with the shell; more install on demand.
- `gf`, the feat package manager, using a sha-pinned index.
- `agent edit`, a stdin-to-stdout filter for editors.

### fixed
- The first `gf install` on a fresh system failed.
- AUR publishing failed on ssh host-key verification.

## v0.20.1

### fixed
- Globs with a wildcard before the last `/` (`*/main.zig`) did not expand.
- `**/name` never matched.
- `cd -` printed garbage (use-after-free).

## v0.16.1

### fixed
- `$(($x * 2))` and `$(($1 * 2))` evaluated to 0.
- Feats could not be run by name (`calc 2+2`), only through `feat run`.
- A crash when probing a closed file descriptor.

### added
- `calc` feat for floating-point arithmetic.
- fd 3 trace: one JSON line per command.

## v0.16.0

### security
- Tab completion ran a shell to probe `--help`, so metacharacters in a typed
  word executed on TAB. It now uses argv with an allowlist.
- Lexer out-of-bounds write on long words followed by a backslash.
- Password buffers are wiped.

### fixed
- `( a; b )`, `cmd | { a; b; }` and `( a; b ) &` ran only the first command.
- Heap corruption in forked children (`( cd / )`).
- Here-strings over 64 KiB deadlocked.
- `$(( minInt / -1 ))` crashed.
- A job-control race crashed the shell.
- Job notices went to stdout in scripts.

### added
- Two-tone ghost text, `ctrl+o` to toggle it, `alt+e` to accept one character.
- `feat` builtin, `flake.nix`, `install.sh` with checksum checks.
- `tests/regress.sh`, `zig build fuzz`, `docs/security.md`, MIT `LICENSE`.

## v0.7.0

### changed
- Vim mode is always on, alongside emacs keys.
- `ctrl+left`/`ctrl+right` move by whitespace-separated word.

### added
- `ctrl+w` deletes the previous word.

### fixed
- Completion menu cursor and redraw.
- Bracketed-paste escapes no longer get captured by redirects.

## v0.6.4

- Completion display fixes, `ctrl+backspace`.

## v0.6.3

- Escape-sequence fixes, AUR package.

## v0.6.0

- First public release: vim editing, git prompt, completion, history.
