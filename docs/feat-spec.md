# pzish feat — boundary contract

Status: v0.1 — core contract implemented; §6 completion hints are not yet
wired in the shell.
Scope: the **only** interface between pzish and a feat. Anything not specified here
does not exist. Any feat that relies on unspecified behavior is a bug in the feat.

## 0. Principle

A **feat is not a plugin**. It is a standalone, statically-linked binary that pzish
discovers in a directory and `exec`s. The boundary between pzish and a feat is:

    fork + exec + argv + stdio + exit status

There is **no dynamic loading, no in-process hook, no registration ABI, no IPC**.
If you find yourself designing one of those, stop: the tier already encodes the
trust decision, and the process boundary is the sandbox.

The three tiers exist to assign **trust and capability**, not to organize files.

## 1. Tiers

### 1.1 core
- Compiled into the pzish binary. Always present. Cannot be removed.
- In-process, privileged, and therefore **hand-reviewed**.
- Policy: pure Zig, zero external dependencies, essential shell operation only.
- Rule: **no feat (standard or extra) may ever run in-process.** The in-process
  surface is the shell, and only the shell.

### 1.2 standard
- Separate static Zig binary, shipped with pzish, installed by default into the
  registry under `standard/`.
- Present by default, selectable at build time via `-Dfeats=core|tooling|all|<names>`.
- Trusted-ish: authored and shipped by you, exec'd (so a bug is contained).
- This is where Python-replacement shell/harness tooling lives.

### 1.3 extra
- User/community-installed. Not shipped.
- **Explicitly untrusted.** A feat in this tier is treated as hostile input.
- Separate process, never auto-run, never auto-used by scripts, never run as
  root (execution as root is refused with status 126), executed with a stripped environment.
- Only invoked by an explicit `pzish -c 'feat run extra/<name> ...'`.

## 2. Registry layout

`$ZISH_FEAT_PATH`, defaulting to `~/.zish/feats`. A directory **is** the local
registry; there is no local index file to keep in sync (release tarballs are
catalogued separately in a published `index.jsonl` consumed by `gf`).

    $ZISH_FEAT_PATH/
      core/        (reserved; core is in-binary, this dir is unused today)
      standard/
        <name>/
          feat.toml        # manifest
          bin/             # the executable (name = "bin" field)
      extra/
        <name>/
          feat.toml
          bin/

Discovery is a **filename walk**: list `standard/*` and `extra/*`, read one
manifest per directory. No database, no glob cache.

## 3. Manifest (`feat.toml`)

The manifest is **data from a possibly-hostile source**. pzish reads **only**:

    name        (string, required)  must match the parent directory name
    tier        (string, required)  one of "core"|"standard"|"extra"
    version     (string, required)  semver, pinned
    help        (string, required)  one-line description
    kind        (string, optional)  "oneshot" (default) | "session", see [frames.md](frames.md) §0
    usage       (string, optional)  one invocation line, for `help` and catalogs
    summary     (string, optional)  a few words; the prose-free form of `help`
    bin         (string, optional)  executable name; default = <name>
    completion  (array, optional)   CLI hints, see §6 (not yet consumed by the shell)

Every other field is **ignored, unconditionally**. Do not parse more. Malformed or over-large manifests fail closed (unreadable manifest fields are never trusted).

## 4. The `feat` builtin

Wired into `builtins.zig` via `isBuiltin`/`dispatch` under the name `feat`.

    pzish -c 'feat list' [-n] [--json[=brief|full]]
                          list installed feats, ordered by tier then name so a
                          program can diff or cache the result. `-n` prints
                          names only; `--json` prints one JSON object per line
                          with no prose (name, tier, kind, summary), which is
                          the cheapest structured form; `--json=full` adds
                          version, bin, usage, and help. A harness renders its
                          own tool schema from the JSONL form, so a newly
                          installed feat is callable with no harness change.
    pzish -c 'feat help' <name> print the feat's `help` line
    pzish -c 'feat run' <name> [args...]
                          resolve <name> in the registry, exec its bin with args
    pzish -c 'feat deps' <file|->    print what a script declares it needs
                          (`tier\tname\tpath` per dep, `-\tname\tmissing` when
                          unresolved), exit 0 only if all resolve — see §12
    pzish -c 'feat need' <name>...   resolve now, exit non-zero if any is missing
                          (prints nothing when all resolve). The runtime half
                          of §12: a dependency that depends on a mode has no
                          declaration to read
    (Installation and removal are handled by the `gf` feat, not subcommands of
    the `feat` builtin; `feat` implements `list`, `help`, `run`, `deps`, and `need`.)

Resolution order: `standard` before `extra` on name collision; an explicit
`standard/name` or `extra/name` qualified path always wins.

`feat run` sets the exit status to the feat's exit status. Signals pass through.

## 5. Invocation/runtime contract

- **argv[0]**  = the feat's `bin` (not `pzish`).
- **stdin/stdout/stderr** are inherited. A feat must be a normal Unix program:
  read stdin, write stdout, exit 0 on success non-zero on failure. It must be
  directly executable on PATH and stand alone in a pipeline — `pzish -c 'feat run'
  standard/jsonlstats | jq '.total'` must work.
- **environment** for standard: inherited. For **extra**: stripped: `HOME` plus a shortened `PATH`, with locale and all other
  variables removed.
- **resources**: no promises. Do not depend on timing.
- **exit codes**: 0 success; non-zero failure. Feats should follow the regular
  convention (1 general error, 2 usage error) but pzish does not interpret them.

### 5.1 Platform portability

The invocation contract above is the same on every supported POSIX target
(Linux x86_64/aarch64, macOS arm64/x86_64, DragonFly BSD x86_64, FreeBSD x86_64,
OpenBSD x86_64/aarch64, NetBSD x86_64). Feats are standalone binaries built from the
same source tree; they must not depend on Linux-only `/proc` or raw syscalls.
The shell/feat process boundary, stripped extra-tier environment, session
protocol, and fd-3 tracing are portable.
The **kernel sandbox/profile** depends on the target backend: Linux enforces
`readonly`/`workdir`/`--allow-write` via Landlock + seccomp; macOS via Seatbelt;
OpenBSD enforces `readonly` via unveil + pledge (workdir/`--allow-write` fail
closed because unveil resets on exec); DragonFly BSD, FreeBSD/NetBSD fail closed with
`Unsupported`. A profile the backend cannot enforce refuses to start rather
than running unrestricted. See [portable-plan.md](portable-plan.md).

## 6. Completion protocol (planned, not yet implemented)

No code in `src/` reads the manifest's `completion` field yet (a few manifests
carry it); `completion.zig` does not offer per-feat hints from it. The intended
shape is:

The `completion` array in `feat.toml` would supply per-feat Tab-completion to
`completion.zig`.
Each entry is a literal token the shell should offer. Tokens beginning with `-`
are offered when the user types `-`; any other token is offered at position 0.

    completion = ["-k|--key", "-p|--prefix", "-o|--output"]

`|` separates aliases of the same option (all offered). The shell offers the
hints verbatim; it does no parsing of their meaning. Feats that need richer
completion (dynamic values) do it themselves: they may read stdin on a special
request, but that is out of this contract and must not be relied upon.

## 7. Security notes (minimal, non-negotiable)

1. **extra is untrusted.** Exec it in a stripped environment, refused outright when running as root (exit 126), and only via explicit `feat run`.
2. **Manifest is hostile input** for extra; read only the documented manifest fields (§3), ignore unknown fields.
3. **Never elevate.** pzish does not grant a feat privileges beyond the user; a
   feat gets exactly the user's ambient permissions.
4. **Version pinning only** — no auto-update. Updating is an explicit
   `gf install` again.

## 8. Out of scope (and why)

- **ML / numeric.** numpy/scipy/torch are not replaceable in Zig. Model training
  and inference are out of scope for the shell and live in external programs.
  Feats replace Python for shell and harness scripting; they do not replace it.
  This carve-out is part of this spec.
- **Dynamic loading**, **IPC**, **in-process hooks**: deliberately absent, §0.
- **A general-purpose scripting language inside pzish**: absent. The "language"
  is the shell pipeline; feats are the leaf atoms.

---

## 9. Token economy (design principle)

pzish is a shell for **agents**. The token budget is what the shell echoes and
emits, not what it does internally. Therefore, as a first-class property:

- **Terse by default.** Feats emit only the useful bytes. No banners, version
  lines, decorative headers, or progress. One record per line. Machine-parseable
  delimiters (tab, `\0`, single space). A `-v` flag is the *only* way to get
  verbosity, and `-v` is never the default.
- **One feat, one question.** A feat answers a single question in a single call
  and stops. No modes-that-do-things commands. If you need two behaviors, two
  feats (or two named subcommands with terse output).
- **Short names, right defaults.** Names are short so the invocation line is
  short; defaults are chosen so flags are rarely needed. Paying tokens to pass
  flags is a spec bug, not a user error.
- **Deterministic, greppable.** Same input → same bytes. Output is stable across
  runs so an agent can regex it without re-reading it.
- **No reflected noise.** When pzish itself runs feats in a script/agent context
  it does not echo commands or add framing. The pipeline's stdout is the only
  token cost.

## 10. Core standard set

Chosen by the heuristic: **"the operations an agent habitually does in Python
to read stuff, but made terse."** These are the `core_feats` shipped by default
in `build.zig`; `tooling` and `all` add more.

| feat | replaces (Python idiom) | behavior (terse) |
|------|--------------------------|--------------------|
| `pk`  | `open(f).read().splitlines()[:N]` | peek first/last N lines or a line range; `path:N:line` when multiple files |
| `cnt` | `len(..)` / `wc -l` / `wc -c` / `wc -w` | single integer: count of lines, bytes (`-b`), or words (`-w`) |
| `frq` | Python `Counter` over fields | `count<TAB>value`, sorted desc, top-K default |
| `jls` | `json.loads` per `.jsonl` line | stream JSONL: count records or extract a key per line |
| `jget` | `json.loads` + dotted key walk | one value out of a JSON document by dotted path |
| `snf` | `getsize`+header+magic (multi-call) | one line per file: `path<TAB>size<TAB>lines<TAB>ext<TAB>magic` |
| `calc` | `eval` / `math` one-liners | float arithmetic the `$(( ))` evaluator cannot do |
| `rand` | `random.randint` / `random.random` | uniform integer draw, size jitter, or probability gate |
| `para` | `concurrent.futures` over argv | run a command over many inputs in parallel, N at a time |
| `gf` | `pip install` + manifest bookkeeping | feat package manager (`gf setup`, `install`, `remove`, `status`) |

Two originally drafted seed feats — `fq` (file find) and `rg` (recursive regex
scan) — were never implemented; use shell `find`/`grep` for those.

## 11. Build/host contract for seed feats

- Feats live under `feats/<name>/` in the repo: `main.zig`, its `feat.toml`, and
  any data it owns under `rubrics/`.
- **`build.zig` is the only thing that compiles a feat.** One list decides which
  feats exist and where they install (all feats compile with `link_libc = false`) —
  `-Dfeats` takes `core` (default), `tooling`, `all`, or an explicit comma-separated
  list, and `-Dfeat-layout` selects the install shape. There is no Makefile loop and no
  per-suite `zig build-exe`: a second build site is a second answer to "what is
  a feat", and those answers had already drifted apart.
- The registry tree the shell reads is
  `<prefix>/share/pzish/feats/standard/<name>/{bin/<name>,feat.toml}`, and
  `-Dfeat-layout=registry` writes the same thing rooted at the prefix instead —
  so `feat list`/`run` reflect the shipped set either way.

### 11.1 Shared code — `feats/lib/feat.zig`

Feats do not share a process, but they may share *source*: `feats/lib/feat.zig`
is a primitives-only library (env, slurp stdin, terse output, JSON escaping,
atomic publish, exit-code constants). Sharing it does not touch the
`fork + exec + argv + stdio` boundary — the coupling the tier system forbids is
*in-process plugin* coupling, not a statically-linked module.

Primitives only, and no policy: a helper that makes a decision on the caller's
behalf belongs in the caller.

**Importing it.** Zig confines an import to the root file's own directory tree,
so `@import("../lib/feat.zig")` does not compile — no `..` form does, in any mode
(local, `-lc`, `-target x86_64-linux-musl`) or under `zig test`. So each feat
carries a relative symlink and imports through it:

    feats/<name>/lib/feat.zig -> ../../lib/feat.zig
    const feat = @import("lib/feat.zig");

Keep the name exactly `lib/feat.zig`. The module form (`-Mroot` / `--dep`) is
also viable now that `build.zig` is the only build site — it would delete the
per-feat symlinks (currently 13 across 19 feats) — but it is a migration to make deliberately, not a
prerequisite for anything here.

**Zero libc.** Zig 0.16 removed `std.posix.getenv` and
`std.process.getEnvVarOwned`, which is why feats used to link libc for one
lookup; `feat.env` instead reads the startup `std.process.Init.environ_map`
passed in by the feat's `main` (no `/proc` and no libc). No feat links libc:
`build.zig` sets `.link_libc = false` unconditionally for every feat (including
`para`, which uses `std.process.spawn`). A feat that newly needs libc would be
a deliberate change to `build.zig` with justification — not a quiet `-lc`.

## 12. Script feat dependencies (`zish-deps`)

A script declares the feats it needs in its **leading comment block**:

    #!/usr/local/bin/pzish
    # zish-deps: web jget calc

- The declaration is a **comment**, so the file stays a valid shell script:
  bash — and any pzish older than this — ignores it and runs the file as before.
  Opting in costs nothing and breaks nothing.
- pzish parses it when it runs the script. Script mode (`pzish file`), a `#!`
  line pointing at pzish, and the POSIX ENOEXEC fallback all bind through
  `Shell.runScriptFile`, so no entry point can miss it — and a dependency that
  does not resolve **refuses the run** (status 127, nothing executed). The
  message names the missing feats and prints the roots that were searched,
  because a missing feat is nearly always a registry that is not the one the
  caller assumed.
- `feat run <name>` checks the target's **own** header before exec'ing it, so a
  script feat gates on what it needs even when its bin is not itself pzish.
- Only the **leading** block is read: an optional `#!` line, then comment and
  blank lines. A `zish-deps:` line in the body — or inside a heredoc — is data,
  never a claim.
- Names are whitespace- or comma-separated, may be tier-qualified
  (`standard/web`), and `#` starts a trailing comment.
- **`extra` is refused, not resolved.** §1.3: an untrusted extra feat is never
  auto-used by a script. Declaring one fails the run, and `feat deps`.
- `pzish -c 'feat deps' <file|->` is the static half of the same contract: one
  `tier\tname\tpath` line per declared feat (`-\tname\tmissing` when it does
  not resolve), exit 0 only if every one resolves. A deploy proves the image it
  just built can run a script without running it.
- `source`/`.` is **not** gated. The declaration belongs to a *run* of a
  script; a sourced file executes in the current shell, where the caller owns
  what is on PATH and what has already resolved.

Two rules complete it:

- **The runtime half is a call.** `feat need web jget || exit 1` resolves now,
  answers with the exit status, and never execs what it resolved — for the
  dependency that depends on a mode, which has no declaration to read. The
  checker is part of the TCB: `feat` is a builtin, so the thing answering "is it
  here?" cannot itself be a feat that is missing from the registry.
- **The `zish-` namespace is reserved inside the leading block.** A comment
  shaped like a directive that pzish does not know — `# zish-dep: web`, or a lost
  colon in `# zish-deps web` — is an **error**, not a comment, because the one
  silent failure a declaration has is a typo reading as "no dependencies".
  `feat deps` reports it as `!\tline\tunknown` and exits non-zero.
