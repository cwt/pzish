PREFIX ?= /usr/local
BINDIR = $(PREFIX)/bin
MANDIR = $(PREFIX)/share/man/man1
SHELL_PATH = $(BINDIR)/pzish

.PHONY: all build install uninstall add-shell remove-shell clean test test-verbose

all: build

build:
	zig build --release=safe

# Every feat built and installed into zig-out. What the suites exec, so they
# test the binaries this build system produced rather than compiling their own:
# they each used to pass their own `-lc`, which is how they came to validate a
# differently linked binary than any install ships.
build-all:
	zig build --release=safe -Dfeats=all

install: build feats
	install -d $(DESTDIR)$(BINDIR)
	install -d $(DESTDIR)$(MANDIR)
	install -m 755 zig-out/bin/pzish $(DESTDIR)$(SHELL_PATH)
	install -m 644 pzish.1 $(DESTDIR)$(MANDIR)/pzish.1
	@echo "installed pzish to $(SHELL_PATH)"
	@echo "installed man page to $(MANDIR)/pzish.1"
	@echo "run 'sudo make add-shell' to add to /etc/shells"

add-shell:
	@if ! grep -q "^$(SHELL_PATH)$$" /etc/shells; then \
		echo "$(SHELL_PATH)" >> /etc/shells; \
		echo "added $(SHELL_PATH) to /etc/shells"; \
	else \
		echo "$(SHELL_PATH) already in /etc/shells"; \
	fi

remove-shell:
	@if grep -q "^$(SHELL_PATH)$$" /etc/shells; then \
		sed -i "\|^$(SHELL_PATH)$$|d" /etc/shells; \
		echo "removed $(SHELL_PATH) from /etc/shells"; \
	else \
		echo "$(SHELL_PATH) not in /etc/shells"; \
	fi

uninstall: remove-shell
	rm -f $(DESTDIR)$(SHELL_PATH)
	rm -f $(DESTDIR)$(MANDIR)/pzish.1
	@echo "uninstalled pzish"

clean:
	rm -rf zig-out .zig-cache

# The regression suite (differential against bash) + unit tests are the
# canonical test surface, and the same thing CI runs. The interactive pty
# suite needs a tty and python, so it is opt-in via `make test-pty`.
#
# `make test` builds every feat first (`build-all`) and the suites exec those
# artefacts; the feats' own unit tests run inside `zig build test`, so there is
# no per-suite compile and no per-suite link decision to drift.
test: build-all
	./tests/regress.sh
	zig build test -Dfeats=all
	./tests/agent_test.sh
	./tests/gf_test.sh
	./tests/budget_test.sh
	./tests/verify_test.sh
	./tests/ask_test.sh
	./tests/cnt_test.sh
	./tests/team_test.sh
	./tests/bus_test.sh
	./tests/web_test.sh
	./tests/jevx_test.sh
	./tests/feat_leaks_test.sh
	./benchmark/run.sh --selftest

test-pty: build
	python3 tests/pty_test.py

# ---- standard feats (python-replacement tier) ----
# Staging into the local registry is now build.zig's job, because build.zig owns
# which feats exist, which of them link libc, and where they install. This
# target only names the local-dev placement: the registry layout a feat resolver
# reads is <root>/standard/<name>/{bin,feat.toml}, and
# `-Dfeat-layout=registry --prefix <root>` produces exactly that.
#
# The shell loop that used to live here compiled feats itself with its own
# copies of FEAT_NAMES and FEAT_LIBC, and both had drifted from build.zig: this
# one shipped `bus` that build.zig omitted, and it said only `para` needs libc
# while build.zig still linked nine.
ZISH_FEAT_ROOT ?= $(HOME)/.zish/feats

.PHONY: feats
feats:
	zig build install-feats --release=safe -Dfeats=all -Dfeat-layout=registry --prefix $(ZISH_FEAT_ROOT)

# ---- feat distribution ----
# Pack one feat as the tarball gf installs (feat.toml + bin/<name> at top
# level). This is how the agent ships while its source stays in this repo:
# the artifact is attached to releases; users run `gf <url>`.
#
# The compile is a build.zig step with that one feat named, so the packaging
# step builds exactly what it packs instead of the whole set.
.PHONY: dist-agent
dist-agent:
	@rm -rf dist/.pkg-agent
	@zig build install-feats --release=safe -Dfeats=agent -Dfeat-layout=registry --prefix dist/.pkg-agent
	@v=$$(sed -n 's/^version = "\(.*\)"/\1/p' feats/agent/feat.toml); \
		tar -czf dist/agent-$${v:-0.0.0}.tar.gz -C dist/.pkg-agent/standard/agent feat.toml bin; \
		rm -rf dist/.pkg-agent; \
		echo "dist/agent-$${v:-0.0.0}.tar.gz"

# ---- the whole feat catalog: `make dist-all` ------------------------------
# feats/index-extra.jsonl holds feats built and released in other repos (the
# domain feats in rotko-feats). Each line is a pin produced by that repo's
# `make dist` — immutable release URL + sha256 — reviewed like code, checked by
# scripts/check-index-extra.sh, and appended to the index this target writes.
# Cross-compiles EVERY feat to static musl for each DIST_ARCH and packs it as
# the tarball `gf install` fetches (feat.toml + bin/<name> at top level), then
# emits dist/index.jsonl — the crates.io-for-feats index gf resolves by name.
#
# URL discipline (matters for smoothness): the index is published at the ROLLING
# releases/latest/download/index.jsonl, but every ENTRY pins an IMMUTABLE
# releases/download/<tag>/<file> tarball URL + sha256, so a release cut between a
# user's index fetch and tarball fetch can never 404 a pinned artifact.
# Static musl means no host-glibc symbol pinning and no "Exec format error" on
# another arch — the `arch` field + gf's host-arch filter hand out the right one.
# Entries are tier "standard": both `make dist-all` and gf's built-in
# DEFAULT_FEAT_INDEX publish to and resolve from cwt/pzish releases.
REL_REPO ?= cwt/pzish
# pzish uses its own `pzish-v<semver>` tag line, independent of upstream zish.
REL_TAG  ?= pzish-v$(shell sed -n 's/^ *\.version *= *"\([^"]*\)",/\1/p' build.zig.zon)
REL_BASE  = https://github.com/$(REL_REPO)/releases/download/$(REL_TAG)
# Every Zig-cross-compilable release target (mirrors .github/workflows/release.yaml).
# DragonFly BSD has no Zig cross-libc target; its native VM job packs its own
# tarballs and passes its index fragment via EXTRA_INDEX_FRAGMENTS.
DIST_TARGETS ?= \
	x86_64-linux-musl \
	aarch64-linux-musl \
	x86_64-macos \
	aarch64-macos \
	x86_64-freebsd \
	x86_64-openbsd \
	x86_64-netbsd
EXTRA_INDEX_FRAGMENTS ?=

# ---- the jevx mirror ---------------------------------------------------------
# Publish feats/jevx (at HEAD) to the standalone mirror checkout, ../jevex by
# default: resolved symlinks, built and tested on its own, one commit per sync.
# Never pushes. See scripts/mirror-jevx.sh.
.PHONY: mirror-jevx
mirror-jevx:
	scripts/mirror-jevx.sh $(if $(JEVX_MIRROR),$(JEVX_MIRROR))

.PHONY: dist-all
dist-all:
	@rm -rf dist && mkdir -p dist
	@: > dist/index.jsonl
	@for t in $(DIST_TARGETS); do \
		arch=$${t%%-*}; rest=$${t#*-}; os=$${rest%%-*}; \
		stage=dist/.stage-$$t; \
		echo "dist: building all feats for $$t (os=$$os arch=$$arch)"; \
		zig build install-feats --release=safe -Dstrip=true -Dlto=false \
			-Dfeats=all -Dfeat-layout=registry \
			-Dtarget=$$t --prefix $$stage || exit 1; \
		sh scripts/pack-feats.sh "$$stage" dist dist/index.jsonl "$$os" "$$arch" "$$t" "$(REL_BASE)"; \
		rm -rf "$$stage"; \
	done
	@for frag in $(EXTRA_INDEX_FRAGMENTS); do \
		[ -f "$$frag" ] || { echo "dist: missing index fragment $$frag" >&2; exit 1; }; \
		sh scripts/check-index-extra.sh --allow-shadow "$$frag"; \
		grep -v '^$$' "$$frag" >> dist/index.jsonl || true; \
	done
	@# Feats from other repos (rotko-feats …): validated pins, appended as-is.
	@# Checked against what this build produced, so an outside feat can never
	@# shadow one of ours.
	@sh scripts/check-index-extra.sh feats/index-extra.jsonl $$(sed -n 's/.*"name":"\([^"]*\)".*/\1/p' dist/index.jsonl | sort -u)
	@grep -v '^$$' feats/index-extra.jsonl >> dist/index.jsonl || true
	@sh scripts/check-index-extra.sh --allow-shadow dist/index.jsonl
	@echo "wrote dist/index.jsonl ($$(grep -c . dist/index.jsonl) entries, $$(grep -c . feats/index-extra.jsonl) from index-extra) → publish with:"
	@echo "  gh release create $(REL_TAG) dist/*.tar.gz dist/index.jsonl --repo $(REL_REPO)"
