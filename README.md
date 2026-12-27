# pzish

Portable Zig Shell — a fast, UTF-8 native, bash-compatible shell for POSIX systems (Linux, macOS, DragonFly BSD, FreeBSD, OpenBSD, NetBSD).

> [!NOTE]
> **Important Note — Credits & Scope**
>
> `pzish` is a portable fork of [**rotkonetworks/zish**](https://github.com/rotkonetworks/zish). All original architecture, implementation, and credit belong to **Rotko Networks and the `zish` contributors**.
>
> **`pzish` is not intended to compete with upstream `zish`.** Upstream `zish` intentionally focuses on being a lean, Linux-only shell built around zero-libc Linux syscalls and Linux kernel sandboxing (`Landlock` + `seccomp`). `pzish` exists specifically to invest in **cross-POSIX portability** (Linux, macOS, DragonFly BSD, FreeBSD, OpenBSD, NetBSD) and full native UTF-8 support while keeping bash compatibility and the feat ecosystem.
>
> **Independent versioning:** `pzish` forked at upstream `zish 0.26.4` but uses its own `pzish-v<semver>` release line starting at `pzish-v0.1.0`. Version numbers are not shared with upstream and do not imply feature parity with the same `zish` version.

## Portability & UTF-8

A target is listed as **Supported** only after its runtime CI suite is green;
compile-only targets remain in development or planned (see
[docs/portable-plan.md](docs/portable-plan.md)).

| Platform | Status | Milestone / notes |
| --- | --- | --- |
| Linux (`x86_64`, `aarch64`) | Supported | Full suite (`zig build test -Dfeats=all`, `regress.sh`, `pty_test.py`, `bench.sh`) on Zig 0.16.0 and 0.17.x; Landlock + seccomp sandbox |
| macOS (`aarch64`, `x86_64`) | Supported | Native `macos-15-intel` CI green and `aarch64-macos` cross-built with all feats; prebuilt binaries for both arches ship on releases (arm64 cross-compiled with Zig, ad-hoc signed — no Apple Silicon runner quota needed); optional native arm64 job gated on repo variable `MACOS_ARM64_RUNNER`; Seatbelt sandbox backend (arm64 PTY verified manually) |
| DragonFly BSD (`x86_64`) | Supported | Native DragonFly 6.4.2 VM CI green (`zig build --release=safe -Dlto=false -Dfeats=all`, `zig build test -Dfeats=all`, smoke, `regress.sh`) with Zig 0.16.0 via `pkg` (not in CI cross-build: Zig provides no DragonFly libc); PTY suite verified manually; restrictive profiles fail closed (`Unsupported`, no path-write backend); login-shell `/etc/profile` fortune and strict invalid-UTF-8 handling differ from bash |
| FreeBSD (`x86_64`) | Supported | Native FreeBSD 15.2 VM CI green (`zig build test -Dfeats=all`, smoke, `regress.sh`); restrictive profiles fail closed (Capsicum cannot express path-write roots for arbitrary children); PTY suite not yet in VM CI |
| OpenBSD (`x86_64`, `aarch64` cross-build) | Supported | Native OpenBSD 7.8 VM CI green (`zig build test -Dfeats=all`, smoke, `regress.sh`); `unveil`+`pledge` `readonly` backend implemented, `workdir`/`--allow-write` fail closed (unveil resets on exec); PTY suite not yet in VM CI |
| NetBSD (`x86_64`) | Supported | Native NetBSD 10.0 VM CI green (`zig build test -Dfeats=all`, smoke, `regress.sh`); restrictive profiles fail closed (`Unsupported`, no native path-write backend); PTY suite not yet in VM CI |

CI runs native macOS build/unit/smoke/regress jobs on the Intel runner, an
optional self-hosted Apple Silicon job, FreeBSD/OpenBSD/NetBSD/DragonFly VM jobs,
and a six-target cross-build matrix (all green); interactive PTY tests in CI
run on Linux only, while prebuilt checksummed release binaries cover Linux,
macOS (both arches), FreeBSD, OpenBSD, NetBSD and DragonFly BSD, plus static-musl
`.deb` packages and the `gf` feat catalog. Kernel `--profile` sandboxing uses Landlock+seccomp on Linux,
Seatbelt on macOS, and unveil+pledge (read-only) on OpenBSD; DragonFly BSD, FreeBSD/NetBSD and
unsupported profiles fail closed rather than running unrestricted.

Native UTF-8 highlights (built on the UTF-8 PR stack submitted to `rotkonetworks/zish`):

- Codepoint- and cluster-aware line editing and display width (Thai, CJK, combining marks, emoji sequences, multi-line prompts)
- `\uXXXX` and `\UXXXXXXXX` escapes
- Character-aware `${#var}`, `${var:off:len}`, `read -n`/`read -N`, and `printf "'c"`
- UTF-8 globbing, POSIX character classes (`[[:alpha:]]`, etc.), regex, and IFS handling

## Install Prebuilt Binaries

```sh
sh install.sh                    # latest release (verifies SHA256SUMS-<target>)
sh install.sh pzish-v0.1.0       # a specific release tag (v0.1.0 / 0.1.0 also accepted)
```

Releases attach checksummed standalone binaries for `x86_64-linux` and
`aarch64-linux` (static musl), `x86_64-macos` and `aarch64-macos`,
`x86_64-freebsd`, `x86_64-openbsd`, `x86_64-netbsd`, `x86_64-dragonfly`,
Debian/Ubuntu `.deb` packages for `amd64`/`arm64`, and the `gf` feat catalog
(`index.jsonl` + per-arch static-musl tarballs).

## Build from Source

Requires **Zig 0.16.0 or 0.17.x** (dual-toolchain support; see
[docs/dual-zig-plan.md](docs/dual-zig-plan.md) and
[docs/portable-plan.md](docs/portable-plan.md)). Format with Zig 0.16.0 only.

```sh
zig build --release=safe                 # shell + core feats
zig build --release=safe -Dfeats=all     # shell + all feats
make install                             # install binary and man page (PREFIX=/usr/local)
```

## Use

```sh
pzish                # start it
pzish -c 'echo hi'   # run one command
man pzish            # everything else
```

Startup configuration is loaded from `~/.pzishrc`, falling back to `~/.zishrc` if `~/.pzishrc` does not exist.

Bash syntax works: pipes, `$(…)`, `$((…))`, `[[ ]]`, arrays, functions, job control.

Interactive extras:

- vim and emacs keys together (`Esc` for vim)
- syntax highlighting and a git prompt
- grey suggestions from history (`Right` to accept)

Missing: associative arrays, zsh-only syntax.

## Feats & Compatibility

Small built-in tools, so you don't reach for Python:

```sh
calc '2^0.5'                 # 1.4142135623730951
cnt file.txt                 # line count
pk -t 5 build.log            # last 5 lines
ls *.log | para grep ERROR {}   # run in parallel
```

`feat list` shows what you have. `gf install <name>` resolves against the default `cwt/pzish` release index once the first release publishes feat tarballs and `index.jsonl` (until then, set `ZISH_FEAT_INDEX` to a custom index). A feat never replaces a real command with the same name.

`pzish` installs its binary as `pzish` and system feats under `<prefix>/share/pzish/feats` so it coexists cleanly side-by-side with `zish`, while preserving compatibility with `ZISH_*` environment variables, `~/.zish/`, and `# zish-deps:` script directives.

## Sandbox

```sh
pzish --profile readonly -c 'make test'   # can't write anything
pzish --profile workdir  -c 'make build'  # can only write in this directory
```

`--profile` is enforced by a native backend where one exists: Landlock + seccomp on Linux, Seatbelt on macOS, and unveil + pledge (`readonly` only) on OpenBSD. FreeBSD/NetBSD and profiles a backend cannot enforce (OpenBSD `workdir`/`--allow-write`) and DragonFly BSD fail closed with `Unsupported` instead of running unrestricted. The shell and feats are portable and cross-build for macOS, FreeBSD, OpenBSD, and NetBSD. See [docs/security.md](docs/security.md) and [docs/agents.md](docs/agents.md).

## Testing & Contributing

```sh
./tests/regress.sh         # bash-differential regression suite
zig build test -Dfeats=all # unit tests for shell and feats
python3 tests/pty_test.py  # interactive PTY suite
```

Add a test for whatever you fix. Both Zig 0.16.0 and 0.17.x are supported;
format with Zig 0.16.0 only. Coverage-guided `zig build fuzz --fuzz` is
currently available on Zig 0.17.x only; Zig 0.16.0 runs the PRNG fuzz sweeps
as part of `zig build test`.

## Credits & License

Originally created by [Rotko Networks](https://github.com/rotkonetworks/zish) and the `zish` contributors. Portable fork maintained by Chaiwat Suttipongsakul.

Licensed under the [MIT License](LICENSE).
