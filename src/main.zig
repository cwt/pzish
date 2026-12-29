// main.zig - pzish shell implementation

const std = @import("std");
const builtin = @import("builtin");
const build = @import("build.zig.zon");
const cli = @import("cli.zig");
const sandbox = @import("sandbox.zig");
const Shell = @import("Shell.zig");
const arith = @import("arith.zig");
const compat = @import("compat.zig");
const trace = @import("trace.zig");
const session = @import("session.zig");
const unicode = @import("unicode.zig");
const eval_mod = @import("eval.zig");

pub fn main(init: std.process.Init) void {
    compat.setIo(init.io);
    if (init.environ_map.get("ZISH_CODEPOINT_WIDTHS")) |spec| unicode.setWidthOverrides(spec);
    trace.init();
    // Zig 0.17+ enables SafeAllocator in ReleaseSafe even with link_libc,
    // costing 2-3x on allocation-heavy loops; 0.16 already uses c_allocator
    // here. An ordered comparison keeps this working when Zig reaches 1.0,
    // and the mode check keeps Debug builds on the checked allocator.
    const use_smp = builtin.zig_version.order(.{ .major = 0, .minor = 17, .patch = 0 }) != .lt and
        std.mem.eql(u8, @tagName(builtin.mode), "safe");
    const allocator = if (use_smp) std.heap.smp_allocator else init.gpa;

    const argv = init.minimal.args.toSlice(allocator) catch {
        std.debug.print("pzish: cannot read arguments\n", .{});
        std.process.exit(1);
    };
    // Free argv on every return path (--help, --version). 0.16.0 and 0.17.x
    // Debug reach the checked allocator's exit leak report; 0.17.x ReleaseSafe
    // uses smp_allocator and has no leak check.
    defer allocator.free(argv);

    var bad_arg: ?[]const u8 = null;
    const res = cli.parse(&params, argv, &bad_arg) catch |err| {
        var eb: [256]u8 = undefined;
        const arg = bad_arg orelse firstOptionLikeArg(argv);
        const msg = switch (err) {
            error.MissingValue => std.fmt.bufPrint(&eb, "pzish: option requires an argument: {s}\n", .{arg}) catch "pzish: bad arguments\n",
            else => std.fmt.bufPrint(&eb, "pzish: unrecognized option: {s}\n", .{arg}) catch "pzish: bad arguments\n",
        };
        compat.writeAll(.stderr(), msg) catch {};
        std.process.exit(2);
    };

    if (res.isSet("help")) {
        var hbuf: [1024]u8 = undefined;
        const text = cli.renderHelp(&params, "usage: pzish [options] [script [args...]]", &hbuf);
        compat.writeAll(.stdout(), text) catch {};
        return;
    }

    // Capability restriction, applied before anything runs.
    //
    // Session-scoped rather than per-command, because platform sandboxes are
    // inherited across exec and cannot be relaxed: restricting the shell
    // restricts everything it will ever spawn, with no way for a child to opt
    // out. That
    // is the property an agent actually wants — "this whole session may not
    // write outside here" — and it is stronger than anything a per-command
    // flag could offer.
    //
    // Fail closed. If restriction was requested and the kernel cannot enforce
    // it, refuse to run rather than running unrestricted: a caller that asked
    // for a sandbox and silently did not get one is worse off than one that
    // never asked.
    if (res.value("profile")) |pname| {
        const profile = sandbox.Profile.fromString(pname) orelse {
            var eb: [128]u8 = undefined;
            const m = std.fmt.bufPrint(&eb, "pzish: unknown profile '{s}' (none|readonly|workdir)\n", .{pname}) catch "pzish: unknown profile\n";
            compat.writeAll(.stderr(), m) catch {};
            std.process.exit(2);
        };

        // Write roots: the working directory for `workdir`, plus anything
        // `--allow-write` named. Wrapping an agent harness is the motivating
        // case — the harness needs its own state directory writable (`~/.claude`,
        // `$HERMES_HOME`, a cache dir) or it breaks in ways that look like bugs
        // in the harness rather than the sandbox.
        var root_bufs: [max_write_roots][std.fs.max_path_bytes]u8 = undefined;
        var roots: [max_write_roots][*:0]const u8 = undefined;
        var n: usize = 0;

        if (profile == .workdir) {
            const cwd = compat.posix.getcwd(&root_bufs[0]) catch |err| {
                var eb: [96]u8 = undefined;
                const m = std.fmt.bufPrint(&eb, "pzish: cannot read working directory: {s}\n", .{@errorName(err)}) catch "pzish: cannot read working directory\n";
                compat.writeAll(.stderr(), m) catch {};
                std.process.exit(1);
            };
            root_bufs[0][cwd.len] = 0;
            roots[0] = @ptrCast(&root_bufs[0]);
            n = 1;
        }

        var explicit_roots: usize = 0;
        if (res.value("allow-write")) |list| {
            // Only meaningful when something is being restricted. Silently
            // accepting it under `none` would tell a caller their write roots
            // were honoured when nothing was ever enforced.
            if (profile == .unrestricted) {
                compat.writeAll(.stderr(), "pzish: --allow-write needs a restrictive --profile (readonly|workdir)\n") catch {};
                std.process.exit(2);
            }
            var it = std.mem.splitScalar(u8, list, ':');
            while (it.next()) |seg| {
                if (seg.len == 0) continue; // trailing or doubled ':'
                if (n == max_write_roots) {
                    compat.writeAll(.stderr(), "pzish: too many --allow-write paths (max 8)\n") catch {};
                    std.process.exit(2);
                }
                if (seg.len >= std.fs.max_path_bytes) {
                    compat.writeAll(.stderr(), "pzish: --allow-write path too long\n") catch {};
                    std.process.exit(2);
                }
                @memcpy(root_bufs[n][0..seg.len], seg);
                root_bufs[n][seg.len] = 0;
                const pathz: [*:0]const u8 = @ptrCast(&root_bufs[n]);
                // A path that cannot be granted is fatal, not skipped. The
                // caller asked for it by name; quietly narrowing the sandbox
                // hands them a session that fails later, somewhere else.
                if (compat.posix.statPath(pathz, true) == null) {
                    var eb: [256]u8 = undefined;
                    const m = std.fmt.bufPrint(&eb, "pzish: --allow-write path does not exist: {s}\n", .{seg}) catch "pzish: --allow-write path does not exist\n";
                    compat.writeAll(.stderr(), m) catch {};
                    std.process.exit(2);
                }
                roots[n] = pathz;
                n += 1;
                explicit_roots += 1;
            }
        }

        // One entry point: each platform backend applies both halves of the
        // restriction it can enforce (Linux Landlock + seccomp, macOS Seatbelt,
        // OpenBSD unveil + pledge) and fails closed with Unsupported where no
        // faithful backend exists.
        sandbox.apply(profile, roots[0..n]) catch |err| {
            var eb: [160]u8 = undefined;
            const m = std.fmt.bufPrint(&eb, "pzish: cannot enforce --profile {s}: {s}\n", .{ pname, @errorName(err) }) catch "pzish: cannot enforce profile\n";
            compat.writeAll(.stderr(), m) catch {};
            std.process.exit(1);
        };

        // Stamp the canonical enforced profile into the trace only after
        // apply() returned, so the label attests what the kernel accepted, not
        // merely the requested spelling (`read-only` -> `readonly`) and never
        // claims plain `readonly` when --allow-write granted extra roots.
        trace.setSandbox(if (explicit_roots > 0) "readonly+allow-write" else switch (profile) {
            .unrestricted => "none",
            .read_only => "readonly",
            .workdir => "workdir",
        });
    } else if (res.isSet("allow-write")) {
        compat.writeAll(.stderr(), "pzish: --allow-write needs a restrictive --profile (readonly|workdir)\n") catch {};
        std.process.exit(2);
    }

    if (res.isSet("version")) {
        // `--json` is the capability probe a harness runs before depending on
        // anything: the version string alone cannot tell it whether this binary
        // understands `session list --json`, reports `usage`, or can sandbox.
        // Without that, a stale binary looks exactly like a broken feature.
        if (res.isSet("json")) {
            var jbuf: [256]u8 = undefined;
            // Advertise sandbox only when this target has an enforceable backend
            // (Linux Landlock+seccomp, macOS Seatbelt, OpenBSD unveil+pledge). On
            // targets without a native backend (FreeBSD, NetBSD, etc.) the profile
            // fails closed, so claiming the feature here would make the probe lie.
            const json = if (sandbox.available())
                std.fmt.bufPrint(
                    &jbuf,
                    "{{\"version\":\"{s}\",\"build\":\"{s}\",\"protocol\":{d}," ++
                        "\"features\":[\"feats\",\"sessions\",\"usage\",\"sandbox\",\"trace\"]}}\n",
                    .{ build.version, compat.optimize_mode_name, session.PROTO },
                ) catch "{\"version\":\"unknown\"}\n"
            else
                std.fmt.bufPrint(
                    &jbuf,
                    "{{\"version\":\"{s}\",\"build\":\"{s}\",\"protocol\":{d}," ++
                        "\"features\":[\"feats\",\"sessions\",\"usage\",\"trace\"]}}\n",
                    .{ build.version, compat.optimize_mode_name, session.PROTO },
                ) catch "{\"version\":\"unknown\"}\n";
            compat.writeAll(.stdout(), json) catch {};
            return;
        }
        // The build mode is part of the version because it changes the
        // security properties, not just the speed: ReleaseFast removes the
        // bounds, overflow and alignment checks that turn a memory bug into a
        // clean abort. Anyone filing a bug — or deciding whether to let an
        // agent drive this — needs to know which one they are running.
        var vbuf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&vbuf, "pzish {s} ({s})\n", .{ build.version, compat.optimize_mode_name }) catch "pzish\n";
        compat.writeAll(.stdout(), line) catch {};
        return;
    }

    // determine if interactive mode
    const command_mode = res.isSet("c");
    if (command_mode and res.positionals.len == 0) {
        compat.writeAll(.stderr(), "pzish: -c: option requires an argument\n") catch {};
        std.process.exit(2);
    }
    // Fail closed on a misplaced sandbox flag. With a boolean -c, options
    // after the command string are operands ($0, $1, ...), as in bash. Before
    // this, `pzish -c CMD --profile readonly` was sandboxed; silently running it
    // unsandboxed now would be the worst way to change the meaning.
    // Only the operand right after the command string: that is where the old
    // parser kept reading options. Later operands are ordinary arguments
    // (`pzish -c '"$@"' _ aws --profile prod` must pass through).
    if (command_mode and res.positionals.len > 1) {
        const p = res.positionals[1];
        const is_sandbox_flag = std.mem.eql(u8, p, "--profile") or
            std.mem.eql(u8, p, "--allow-write") or
            std.mem.startsWith(u8, p, "--profile=") or
            std.mem.startsWith(u8, p, "--allow-write=");
        if (is_sandbox_flag) {
            var eb: [160]u8 = undefined;
            const m = std.fmt.bufPrint(&eb, "pzish: {s} after the -c command would be an operand, not an option; put it before -c\n", .{p}) catch "pzish: sandbox flag after the -c command\n";
            compat.writeAll(.stderr(), m) catch {};
            std.process.exit(2);
        }
    }
    // Bash only enters interactive mode when stdin (and stderr) are terminals,
    // unless `-i` forces it. Piped stdin must run as a non-interactive script
    // instead of feeding raw keystrokes into the line editor and spinning on
    // EOF (#160).
    const stdin_is_tty = compat.posix.isatty(compat.posix.STDIN_FILENO);
    const stderr_is_tty = compat.posix.isatty(compat.posix.STDERR_FILENO);
    const is_interactive = res.isSet("i") or
        (!command_mode and res.positionals.len == 0 and stdin_is_tty and stderr_is_tty);
    const is_login = res.isSet("login") or (argv.len > 0 and argv[0].len > 0 and argv[0][0] == '-');
    const load_config = (is_interactive or is_login) and !res.isSet("norc") and !res.isSet("noprofile");

    // initialize shell (load config for interactive or login mode)
    const shell_instance = Shell.initWithOptions(allocator, load_config, is_login, res.value("rcfile")) catch |err| {
        std.debug.print("pzish: failed to initialize shell: {}\n", .{err});
        std.process.exit(1);
    };
    defer shell_instance.deinit();

    if (res.value("debug-log-file")) |log_path| {
        shell_instance.log_file = if (std.fs.path.isAbsolute(log_path))
            std.Io.Dir.createFileAbsolute(compat.io(), log_path, .{}) catch |err| {
                std.debug.print("pzish: failed to create log file: {}\n", .{err});
                std.process.exit(1);
            }
        else
            std.Io.Dir.cwd().createFile(compat.io(), log_path, .{}) catch |err| {
                std.debug.print("pzish: failed to create log file: {}\n", .{err});
                std.process.exit(1);
            };
    }

    // Standard bash startup options (#183).
    if (res.isSet("v")) shell_instance.opt_verbose = true;
    if (res.isSet("e")) shell_instance.opt_errexit = true;
    if (res.isSet("E")) shell_instance.opt_errtrace = true;
    if (res.isSet("u")) shell_instance.opt_nounset = true;
    if (res.isSet("x")) shell_instance.opt_xtrace = true;
    if (res.isSet("f")) shell_instance.opt_noglob = true;
    if (res.isSet("C")) {
        shell_instance.opt_noclobber = true;
        eval_mod.setNoclobber(true);
    }
    if (res.value("o")) |name| {
        if (!eval_mod.setOption(shell_instance, name, true)) {
            compat.writeAll(.stderr(), "pzish: invalid option name\n") catch {};
            std.process.exit(2);
        }
    }

    if (res.isSet("n")) {
        // Syntax-check only: parse command string, script operand or stdin
        // without executing, and report syntax errors (#249).
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        if (command_mode) {
            buf.appendSlice(allocator, res.positionals[0]) catch std.process.exit(1);
        } else if (res.positionals.len > 0 and !std.mem.eql(u8, res.positionals[0], "-")) {
            const content = std.Io.Dir.cwd().readFileAlloc(compat.io(), res.positionals[0], allocator, .limited(16 * 1024 * 1024)) catch |err| {
                std.debug.print("pzish: cannot read script '{s}': {}\n", .{ res.positionals[0], err });
                std.process.exit(2);
            };
            defer allocator.free(content);
            buf.appendSlice(allocator, content) catch std.process.exit(1);
        } else {
            var tmp: [4096]u8 = undefined;
            while (true) {
                const n = compat.readAll(std.Io.File.stdin(), &tmp) catch std.process.exit(1);
                if (n == 0) break;
                if (buf.items.len + n > 16 * 1024 * 1024) {
                    std.debug.print("pzish: stdin script too large\n", .{});
                    std.process.exit(1);
                }
                buf.appendSlice(allocator, tmp[0..n]) catch std.process.exit(1);
            }
        }
        var p = @import("parser.zig").Parser.init(buf.items, allocator) catch |err| {
            std.debug.print("pzish: syntax error: {}\n", .{err});
            std.process.exit(2);
        };
        defer p.deinit();
        _ = p.parse() catch |err| {
            std.debug.print("pzish: syntax error: {}\n", .{err});
            std.process.exit(2);
        };
        std.process.exit(0);
    }

    // `-s` reads from stdin with remaining operands as $0/$1.. (#249).
    if (res.isSet("s")) {
        // bash: `-s a b` sets $0 to the shell name and $1=a, $2=b.
        shell_instance.setPositionals(argv[0], res.positionals);
        shell_instance.runStdinScript();
    }

    if (command_mode) {
        // The first operand is the command; $0 is the next one when present,
        // $1.. are the rest.
        const command = res.positionals[0];
        const rest = res.positionals[1..];
        const name: ?[]const u8 = if (rest.len > 0) rest[0] else argv[0];
        const args: []const []const u8 = if (rest.len > 0) rest[1..] else &.{};
        shell_instance.setPositionals(name, args);
        if (shell_instance.opt_verbose) {
            compat.writeAll(.stderr(), command) catch {};
            if (command.len == 0 or command[command.len - 1] != '\n') compat.writeAll(.stderr(), "\n") catch {};
        }
        const exit_code = shell_instance.executeCommand(command) catch |err| {
            // Unbound-variable / ${x:?} errors were already reported by expansion.
            if (err == error.ParameterNotSet or err == error.UnboundVariable) shell_instance.exitWithTrap(127);
            // Already reported, with the expression named (arith.report).
            if (!arith.reported(err)) std.debug.print("pzish: error executing command: {}\n", .{err});
            shell_instance.exitWithTrap(1);
        };

        // Run any EXIT trap, then flush before exit.
        shell_instance.exitWithTrap(exit_code);
    } else if (res.positionals.len > 0 and std.mem.eql(u8, res.positionals[0], "-")) {
        // Bare `-` reads stdin, with remaining operands as $0/$1.. (#249).
        const name: ?[]const u8 = if (res.positionals.len > 1) res.positionals[1] else argv[0];
        const args: []const []const u8 = if (res.positionals.len > 1) res.positionals[2..] else &.{};
        shell_instance.setPositionals(name orelse "pzish", args);
        shell_instance.runStdinScript();
    } else if (res.positionals.len > 0) {
        // script file mode
        shell_instance.runScriptFile(res.positionals[0], res.positionals[1..]);
    } else if (is_interactive) {
        // interactive mode
        shell_instance.expand_aliases = true;
        shell_instance.run() catch |err| {
            std.debug.print("pzish: error in interactive mode: {}\n", .{err});
            shell_instance.exitWithTrap(1);
        };
        shell_instance.exitWithTrap(shell_instance.exit_code);
    } else {
        shell_instance.runStdinScript();
    }
}

const params = [_]cli.Flag{
    .{ .short = 'h', .long = "help", .help = "Display this help and exit." },
    .{ .long = "version", .help = "Print version and exit." },
    .{ .short = 'v', .help = "Verbose input echo (accepted for bash compatibility)." },
    .{ .long = "json", .help = "Machine-readable output (with --version)." },
    .{ .short = 'l', .long = "login", .help = "Start as a login shell." },
    .{ .short = 'i', .long = "interactive", .help = "Force interactive mode even without a terminal." },
    .{ .short = 'e', .long = "errexit", .help = "Exit on simple command failure." },
    .{ .short = 'E', .long = "errtrace", .help = "Inherit the ERR trap into functions and subshells." },
    .{ .short = 'u', .long = "nounset", .help = "Treat unset parameters as an error." },
    .{ .short = 'x', .long = "xtrace", .help = "Print commands as they execute." },
    .{ .short = 'f', .long = "noglob", .help = "Disable pathname expansion." },
    .{ .short = 'C', .long = "noclobber", .help = "Do not overwrite existing files via >." },
    .{ .short = 'o', .help = "Enable shell option NAME.", .takes_value = true, .value_name = "NAME" },
    .{ .short = 's', .help = "Read commands from standard input." },
    .{ .short = 'n', .help = "Parse commands without executing them." },
    .{ .long = "norc", .help = "Do not load ~/.pzishrc or ~/.zishrc." },
    .{ .long = "noprofile", .help = "Do not load profile files." },
    .{ .long = "rcfile", .help = "Load FILE instead of the default rc file.", .takes_value = true, .value_name = "FILE" },
    .{ .short = 'd', .long = "debug-log-file", .help = "File to write debug info to.", .takes_value = true, .value_name = "FILE" },
    // Boolean, as POSIX and bash define it: `-c` switches on command mode and
    // the command string is the first *operand*, so options may follow it.
    // `bash -c -l 'cmd'` is how Claude Code (and others) invoke a shell; a
    // value-taking `-c` would run `-l` as the command.
    .{ .short = 'c', .help = "Run the first operand as a command string (next operand is $0)." },
    .{ .long = "profile", .help = "Restrict what commands may touch: none|readonly|workdir.", .takes_value = true, .value_name = "NAME" },
    .{ .long = "allow-write", .help = "Extra writable paths for --profile, ':'-separated.", .takes_value = true, .value_name = "PATHS" },
};

/// Write roots the sandbox will accept. One for the working directory plus
/// room for the handful a wrapped program needs; past that the command line
/// is describing a policy that wants a file, not a flag.
const max_write_roots = 8;

/// Best-effort "which argument was bad" for the error message: cli.parse
/// only returns an error tag without the offending argv element, so scan
/// for the first option-like argument.
fn firstOptionLikeArg(argv: []const []const u8) []const u8 {
    for (argv[1..]) |a| {
        if (a.len >= 2 and a[0] == '-' and !std.mem.eql(u8, a, "--")) return a;
    }
    return "";
}

test {
    std.testing.refAllDecls(@This());
}
