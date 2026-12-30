const Shell = @This();

const std = @import("std");
const compat = @import("compat.zig");
const prompt_mod = @import("prompt.zig");
const arith = @import("arith.zig");
const unicode_case = @import("unicode_case.zig");
const posix = compat.posix;
const types = @import("types.zig");
const lexer = @import("lexer.zig");

// Re-exported escaped-literal sentinels (defined in the lexer) for use by eval.
pub const LIT_DOLLAR = lexer.LIT_DOLLAR;
pub const LIT_BACKTICK = lexer.LIT_BACKTICK;
pub const LIT_CTRL = lexer.LIT_CTRL;
const parser = @import("parser.zig");
const ast = @import("ast.zig");
const hist = @import("history.zig");
const input_mod = @import("input.zig");
const completion_mod = @import("completion.zig");
const eval = @import("eval.zig");
const jobs = @import("jobs.zig");
const editor = @import("editor.zig");
const builtins = @import("builtins.zig");
const vim = @import("vim.zig");
const dispatch = @import("dispatch.zig");
const trace = @import("trace.zig");
const heredoc = @import("heredoc.zig");
const expand = @import("expand.zig");
const line_editor = @import("line_editor.zig");
const session_mod = @import("session.zig");

/// One tracked process substitution child/pipe/FIFO (#224).
pub const ProcSubst = struct {
    pid: posix.pid_t = 0,
    fd: posix.fd_t = -1,
    path: ?[:0]u8 = null,
    is_input: bool = false,
};

// Re-export from input module (for compatibility)
const VimMode = input_mod.VimMode;
const WordBoundary = input_mod.WordBoundary;
const HistoryDirection = input_mod.HistoryDirection;
const SearchDirection = input_mod.SearchDirection;
const MoveCursorAction = input_mod.MoveCursorAction;
const DeleteAction = input_mod.DeleteAction;
const YankAction = input_mod.YankAction;
const PasteAction = input_mod.PasteAction;
const InsertAtPosition = input_mod.InsertAtPosition;
const VimModeAction = input_mod.VimModeAction;
const Action = input_mod.Action;
const CycleDirection = input_mod.CycleDirection;

pub const PathCacheEntry = struct {
    path: []const u8,
    hits: usize = 0,
};

// Control key constants
const CTRL_C = input_mod.CTRL_C;

const CTRL_R = input_mod.CTRL_R;

// global shell instance for signal handler - must use atomic access
// to avoid data races between main thread and signal handlers
var global_shell: @TypeOf(@as(?*Shell, null)) = null;

/// Signal number delivered to the shell, recorded by the async-signal-safe
/// handler and consumed at the next statement boundary.
// Bitmask of pending async signals so concurrent USR1/USR2 cannot overwrite
// each other (#161). All operations are async-signal-safe atomics.
var pending_trap_mask: [4]u32 = @splat(0);

fn trapSignalHandler(sig: posix.SIG) callconv(.c) void {
    const num = @intFromEnum(sig);
    if (num == 0 or num >= 128) return;
    _ = @atomicRmw(u32, &pending_trap_mask[num / 32], .Or, @as(u32, 1) << @intCast(num % 32), .monotonic);
}

/// Install/ignore/reset the OS disposition for a real signal. Pseudo-signals
/// (EXIT/ERR/RETURN/DEBUG) have no OS disposition.
pub fn installSignalDisposition(sig: TrapTable.Signal, cmd: ?[]const u8) void {
    const num: u8 = @intFromEnum(sig);
    if (num == 0 or num >= 250) return;
    // In an interactive job-control shell, resetting a trap must not restore
    // SIG_DFL for job-control signals (bash keeps them ignored so `trap - INT`
    // does not kill the interactive shell) (#161).
    const interactive_jc = if (@atomicLoad(?*Shell, &global_shell, .acquire)) |sh|
        sh.job_control
    else
        false;
    const keep_ignored = interactive_jc and
        (num == @intFromEnum(posix.SIG.INT) or num == @intFromEnum(posix.SIG.QUIT) or
            num == @intFromEnum(posix.SIG.TSTP) or num == @intFromEnum(posix.SIG.TTIN) or
            num == @intFromEnum(posix.SIG.TTOU));
    const handler_kind: @TypeOf(posix.SIG.IGN) = if (cmd) |c|
        (if (c.len == 0) posix.SIG.IGN else trapSignalHandler)
    else if (keep_ignored)
        posix.SIG.IGN
    else
        posix.SIG.DFL;
    const act = posix.Sigaction{
        .handler = .{ .handler = handler_kind },
        .mask = std.mem.zeroes(posix.sigset_t),
        .flags = 0,
    };
    if (std.enums.fromInt(posix.SIG, num)) |s| posix.sigaction(s, &act, null);
}

// Trap table for signal handlers
// Signals 1-31 are target-derived real signals; 0 is EXIT, and 250-252 are ERR/RETURN/DEBUG pseudo-signals
pub const TrapTable = struct {
    // trap commands indexed by signal number (0=EXIT, 1=HUP, 2=INT, etc.)
    // null = default behavior, empty string = ignore, other = command to run
    handlers: [256]?[]const u8 = @splat(null),
    allocator: ?std.mem.Allocator = null,

    // The tag names are portable, but signal numbers are not: BSD/macOS put
    // USR1 at 30 and CHLD at 20, while Linux has 10 and 17. Derive every value
    // from std.posix.SIG for the target being built.
    pub const Signal = enum(u8) {
        EXIT = 0,
        HUP = @intCast(@intFromEnum(posix.SIG.HUP)),
        INT = @intCast(@intFromEnum(posix.SIG.INT)),
        QUIT = @intCast(@intFromEnum(posix.SIG.QUIT)),
        ILL = @intCast(@intFromEnum(posix.SIG.ILL)),
        TRAP = @intCast(@intFromEnum(posix.SIG.TRAP)),
        ABRT = @intCast(@intFromEnum(posix.SIG.ABRT)),
        BUS = @intCast(@intFromEnum(posix.SIG.BUS)),
        FPE = @intCast(@intFromEnum(posix.SIG.FPE)),
        KILL = @intCast(@intFromEnum(posix.SIG.KILL)),
        USR1 = @intCast(@intFromEnum(posix.SIG.USR1)),
        SEGV = @intCast(@intFromEnum(posix.SIG.SEGV)),
        USR2 = @intCast(@intFromEnum(posix.SIG.USR2)),
        PIPE = @intCast(@intFromEnum(posix.SIG.PIPE)),
        ALRM = @intCast(@intFromEnum(posix.SIG.ALRM)),
        TERM = @intCast(@intFromEnum(posix.SIG.TERM)),
        CHLD = @intCast(@intFromEnum(posix.SIG.CHLD)),
        CONT = @intCast(@intFromEnum(posix.SIG.CONT)),
        STOP = @intCast(@intFromEnum(posix.SIG.STOP)),
        TSTP = @intCast(@intFromEnum(posix.SIG.TSTP)),
        TTIN = @intCast(@intFromEnum(posix.SIG.TTIN)),
        TTOU = @intCast(@intFromEnum(posix.SIG.TTOU)),
        URG = @intCast(@intFromEnum(posix.SIG.URG)),
        XCPU = @intCast(@intFromEnum(posix.SIG.XCPU)),
        XFSZ = @intCast(@intFromEnum(posix.SIG.XFSZ)),
        VTALRM = @intCast(@intFromEnum(posix.SIG.VTALRM)),
        PROF = @intCast(@intFromEnum(posix.SIG.PROF)),
        WINCH = @intCast(@intFromEnum(posix.SIG.WINCH)),
        IO = @intCast(@intFromEnum(posix.SIG.IO)),
        SYS = @intCast(@intFromEnum(posix.SIG.SYS)),
        // Bash pseudo-signals (values outside the real signal range).
        ERR = 250,
        RETURN = 251,
        DEBUG = 252,

        pub fn fromName(sig_str: []const u8) ?Signal {
            var buf: [16]u8 = undefined;
            const upper = blk: {
                if (sig_str.len > 16) break :blk sig_str;
                for (sig_str, 0..) |c, i| {
                    buf[i] = std.ascii.toUpper(c);
                }
                break :blk buf[0..sig_str.len];
            };
            // strip SIG prefix if present
            const sig_name = if (std.mem.startsWith(u8, upper, "SIG")) upper[3..] else upper;
            if (std.meta.stringToEnum(Signal, sig_name)) |s| return s;

            inline for (@import("compat.zig").enumFields(Signal)) |field| {
                if (std.mem.eql(u8, sig_name, field.name)) {
                    return std.enums.fromInt(Signal, field.value) orelse unreachable;
                }
            }
            // try parsing as number; map to a named signal when the target
            // has one so we never fabricate an out-of-range enum value
            const num = std.fmt.parseInt(u8, sig_str, 10) catch return null;
            inline for (@import("compat.zig").enumFields(Signal)) |field| {
                if (field.value == num) return std.enums.fromInt(Signal, field.value) orelse unreachable;
            }
            return null;
        }

        pub fn name(self: Signal) []const u8 {
            return @tagName(self);
        }
    };

    pub fn set(self: *TrapTable, allocator: std.mem.Allocator, sig: Signal, cmd: ?[]const u8) !void {
        self.allocator = allocator;
        const idx = @intFromEnum(sig);

        // Duplicate the new handler before releasing the old one: on OOM the
        // table must not retain a dangling pointer.
        const new_handler: ?[]u8 = if (cmd) |c| try allocator.dupe(u8, c) else null;
        if (self.handlers[idx]) |old| {
            allocator.free(old);
        }
        self.handlers[idx] = new_handler;
    }

    pub fn get(self: *const TrapTable, sig: Signal) ?[]const u8 {
        return self.handlers[@intFromEnum(sig)];
    }

    pub fn deinit(self: *TrapTable) void {
        if (self.allocator) |allocator| {
            for (&self.handlers) |*h| {
                if (h.*) |cmd| {
                    allocator.free(cmd);
                    h.* = null;
                }
            }
        }
    }
};

// One shadowed variable saved by `local` (see local_scopes field below).
pub const SavedLocal = struct {
    name: []u8,
    scalar: ?[]const u8 = null,
    array: ?Array = null,
    attrs: ?VarAttrs = null,
    exported: bool = false,
    readonly: bool = false,
    was_unset: bool = false,
};

pub const AliasOrigin = struct { seq: u32, line: u32 };

/// declare/local attributes attached to a variable.
pub const VarAttrs = struct {
    integer: bool = false,
    lower: bool = false,
    upper: bool = false,
};

pub const GhostState = struct {
    enabled: bool = true,
    buf: [512]u8 = undefined,
    len: usize = 0,
    candidates: [8][512]u8 = undefined,
    candidate_lens: [8]usize = @splat(0),
    candidate_count: u8 = 0,
    candidate_idx: u8 = 0,
};

allocator: std.mem.Allocator,
running: bool,
/// Coalesce line-editor redraws while a burst of keystrokes is still queued
/// on stdin (DragonFly's pty input queue drops the tail if each byte triggers
/// a full terminal redraw before the next byte is read).
defer_redraw: bool = false,
/// Guards against recursive trap execution (a DEBUG trap that calls a function
/// or command would otherwise fire the DEBUG trap again forever).
in_trap: bool = false,
history: ?*hist.History,
vim_mode: VimMode,
history_index: i32,
history_search_prefix_len: usize,
original_termios: ?posix.termios = null,
aliases: std.StringHashMap([]const u8),
alias_lines: std.StringHashMap(AliasOrigin), // where each alias was defined
current_cmd_line: u32 = 0,
current_cmd_seq: u32 = 0,
command_skip: usize = 1, // how many leading args eval strips for `command`
// `command -p` executes with the default PATH without mutating shell PATH (#225).
command_path_override: ?[]const u8 = null,
/// Exit status of the most recent $(...)/`...` command substitution, consumed
/// by the enclosing assignment so `x=$(exit 5)` sets `$?` to 5 (#169).
last_cmdsubst_status: ?u8 = null,
/// Names removed with `unset` so they do not reappear from inherited environ.
unset_names: std.StringHashMap(void),
/// Guard against multi-alias expansion cycles (`alias a=b; alias b=a; a`).
alias_depth: u8 = 0,
variables: std.StringHashMap([]const u8),
// Names that are EXPORTED to child processes. A plain assignment (`x=1`) sets a
// shell-local variable that must NOT reach children; only `export`ed names and
// variables inherited from the environment at startup do. Without this every
// shell variable — including secrets — leaked into every child's environment.
exported: std.StringHashMap(void),
arrays: std.StringHashMap(Array), // array variables (nullable slots support unset holes)
functions: std.StringHashMap(*const ast.AstNode), // name -> body AST
traps: TrapTable = .{}, // signal handlers
readonly_names: std.StringHashMap(void), // names marked readonly (keys owned)
var_attrs: std.StringHashMap(VarAttrs), // declare attributes (keys owned)
last_exit_code: u8 = 0,
exit_code: u8 = 0, // status carried by error.ShellExit
return_code: u8 = 0, // status carried by error.FunctionReturn
function_depth: usize = 0, // active function calls (return outside them is an error)
source_depth: usize = 0, // active `source`/`.` scripts (allows `return` without affecting local/FUNCNEST/DEBUG)
exit_trap_ran: bool = false, // EXIT trap runs at most once (guards re-entrancy too)
opt_checkwinsize: bool = false, // shopt -s checkwinsize: sync COLUMNS/LINES after commands
opt_login_shell: bool = false, // shopt login_shell (read-only: -l/--login or argv[0][0] == '-')
opt_promptvars: bool = true, // shopt promptvars (default on in bash): expand $var/$(cmd)/$(( )) in PS1
opt_histappend: bool = true, // shopt histappend (pzish's encrypted history log is always append-only)
last_bg_pid: compat.posix.pid_t = 0, // PID of the most recent background command ($!)

// local-variable scoping. Each active function call pushes a frame; `local x`
// records x's prior state into the top frame, and callFunction restores every
// recorded var when the function returns. Managed by eval.pushLocalScope /
// popLocalScope / declareLocal.
local_scopes: std.ArrayList(std.ArrayList(SavedLocal)) = .empty,

// Heredoc temp files (/tmp/zish_heredoc_*) created while processing a command,
// deleted when that top-level executeCommand call returns so they don't leak.
heredoc_temps: std.ArrayList([]const u8) = .empty,
/// pushd/popd directory stack, owned by this Shell instance (#153)
dir_stack: std.ArrayList([]const u8) = .empty,

// shell options (set -e, -u, -x, -o pipefail, -f/noglob)
opt_errexit: bool = false, // -e: exit on error
opt_errtrace: bool = false, // -E: ERR trap inherited by functions/subshells
rcfile: ?[]const u8 = null, // --rcfile override for startup config
opt_verbose: bool = false, // -v: echo input lines as read
opt_failglob: bool = false, // shopt -s failglob
opt_globstar: bool = true, // shopt globstar (pzish enables recursive ** by default)
opt_dotglob: bool = false, // shopt -s dotglob
opt_nocaseglob: bool = false, // shopt -s nocaseglob
opt_noclobber: bool = false, // set -C: > refuses to overwrite existing files
opt_extglob: bool = true, // shopt extglob (on by default in bash 5)
errexit_suppressed: usize = 0, // >0 inside errexit-exempt contexts
errexit_exempt_last: bool = false, // last command status came from an exempt && LHS
opt_nounset: bool = false, // -u: error on undefined variable
opt_xtrace: bool = false, // -x: print commands before execution
opt_pipefail: bool = false, // pipefail: pipeline fails if any command fails
opt_noglob: bool = false, // -f / -o noglob: no pathname expansion
opt_nullglob: bool = false, // shopt nullglob: a glob with no match expands to nothing
// Aliases expand only in an interactive shell or after `shopt -s
// expand_aliases` (bash). main() sets it for the interactive prompt.
expand_aliases: bool = false,
// Nesting depth of executeCommand. Command substitution and PROMPT_COMMAND
// re-enter it, and the session trace records only depth 0.
exec_depth: u16 = 0,
// Arithmetic evaluation depth. A variable's value is re-evaluated as an
// expression, so `a=b; b=a; $(( a ))` recurses; without this counter it
// overflowed the stack (a segfault, not an error). bash calls the limit
// EXPR_NEST_MAX and reports "expression recursion level exceeded".
arith_depth: u16 = 0,
// True once Shell.run() has installed interactive job-control signal handlers
// (SIGTTOU/SIGTTIN/SIGTSTP ignored). Non-interactive invocations (`pzish -c`,
// scripts) leave this false so foreground.Session never touches /dev/tty or
// calls tcsetpgrp with SIGTTOU at SIG_DFL.
job_control: bool = false,
// True in a process that is already a forked child of the interactive shell
// (pipeline stage, subshell, background job). Drives two decisions: a subshell
// need not fork again, and a forked child must not take the terminal.
forked_child: bool = false,
// The one AST node this forked child exists to run in its entirety.
//
// When evaluateCommand is about to run an external command and the node it was
// handed IS this node, nothing follows it in this process, so it may exec in
// place and skip a redundant fork. Any other node must fork, because there is
// still more of the body left to run afterwards.
//
// This is deliberately a node identity and not a bool: a sticky "exec directly"
// flag is wrong by construction once the body is a compound, and silently
// dropped every command after the first in `( a; b )`, `x | { a; b; }` and
// `( a; b ) &`.
exec_in_place_node: ?*const ast.AstNode = null,
// loop control: number of enclosing loops to break/continue out of. 0 = none.
// set by the break/continue builtins, consumed by loop evaluators.
loop_break: u32 = 0,
loop_continue: u32 = 0,
loop_depth: usize = 0, // active enclosing loops (bounds break/continue counts)
// process substitution tracking (dynamic: no fixed 16-slot cap)
proc_substs: std.ArrayListUnmanaged(ProcSubst) = .empty,
// job control
job_table: jobs.JobTable,

// async session feats (agent armor) — serviced from readNextAction's poll
sessions: std.ArrayListUnmanaged(session_mod.Session) = .empty,
next_session_id: u32 = 1,

// new modular editor
edit_buf: editor.EditBuffer = .{},
term_view: editor.TermView,
vi: vim.Vim = .{},
keybindings: input_mod.KeyBindings = .{},

// search state
search_mode: bool = false,
in_prompt_command: bool = false, // re-entrancy guard for $PROMPT_COMMAND
in_prompt_expand: bool = false, // re-entrancy guard for PS1 promptvars expansion
search_buffer: []u8,
search_len: usize = 0,
drop_utf8_cont: u8 = 0, // trailing continuation bytes to drop after a rejected lead at buffer cap
// which match to show (0 = most recent); Ctrl+R steps to older matches
search_index: usize = 0,
// paste mode (bracketed paste)
paste_mode: bool = false,
// completion state (grouped sub-struct — see completion_mod for logic)
completion: completion_mod.CompletionState,
ctrl_d_pending: bool = false, // double ctrl+d to exit

// completion caches (grouped sub-struct)
cache: completion_mod.CacheState = .{},

// ghost text autosuggestion state (grouped sub-struct)
ghost: GhostState = .{},

// Legacy option storage for `set git_prompt` (currently unused; prompt.zig does not gate on it)
show_git_info: bool = false,

// track displayed command lines for proper clearing
displayed_cmd_lines: usize = 1,
// track terminal cursor row (within our displayed content)
// this may differ from logical cursor during paste
terminal_cursor_row: usize = 0,

// terminal resize handling
terminal_resized: bool = false,
terminal_width: usize = 80,
/// `$$`: the pid of the shell itself, fixed at startup. POSIX keeps it the
/// parent's pid inside subshells and forked children, so it must not be a
/// live getpid() (which would name the child).
shell_pid: posix.pid_t = 0,
start_time: i64 = 0,
special_buf: [32]u8 = undefined,
terminal_height: usize = 24,
last_resize_time: i64 = 0,

stdout_writer: std.Io.File.Writer,
stderr_writer: std.Io.File.Writer,
log_file: ?std.Io.File = null,

// PATH lookup cache - maps command name -> cached path + hit count
path_cache: std.StringHashMap(PathCacheEntry),
cached_path_env: ?[]u8 = null, // PATH value the cache was built from

pub fn init(allocator: std.mem.Allocator) !*Shell {
    return initWithOptions(allocator, true, false, null);
}

pub fn initNonInteractive(allocator: std.mem.Allocator) !*Shell {
    return initWithOptions(allocator, false, false, null);
}

pub fn initWithOptions(allocator: std.mem.Allocator, load_config: bool, is_login: bool, rcfile: ?[]const u8) !*Shell {
    const shell = try allocator.create(Shell);
    errdefer allocator.destroy(shell);

    // only load history for interactive mode
    const history = if (load_config)
        hist.History.init(allocator, null) catch null
    else
        null;
    errdefer if (history) |h| h.deinit();

    const search_buffer = try allocator.alloc(u8, 256); // search queries are usually short
    errdefer allocator.free(search_buffer);

    const writer_buffer = try allocator.alloc(u8, types.MAX_COMMAND_LENGTH + types.MAX_PROMPT_LENGTH);
    errdefer allocator.free(writer_buffer);

    shell.* = .{
        .allocator = allocator,
        .shell_pid = posix.getpid(),
        .start_time = compat.timestamp(),
        .running = false,
        .history = history,
        .vim_mode = .insert,
        .history_index = -1,
        .history_search_prefix_len = 0,
        .original_termios = null,
        .aliases = std.StringHashMap([]const u8).init(allocator),
        .alias_lines = std.StringHashMap(AliasOrigin).init(allocator),
        .variables = std.StringHashMap([]const u8).init(allocator),
        .unset_names = std.StringHashMap(void).init(allocator),
        .exported = std.StringHashMap(void).init(allocator),
        .arrays = std.StringHashMap(Array).init(allocator),
        .functions = std.StringHashMap(*const ast.AstNode).init(allocator),
        .readonly_names = std.StringHashMap(void).init(allocator),
        .var_attrs = std.StringHashMap(VarAttrs).init(allocator),
        // new modular editor
        .edit_buf = .{},
        .term_view = editor.TermView.init(posix.STDERR_FILENO),
        .vi = .{},
        .search_mode = false,
        .search_buffer = search_buffer,
        .search_len = 0,
        .completion = completion_mod.CompletionState.init(),
        // Streaming, not the default positional, mode. A shell's stdout is a
        // stream: it must append sequentially, never pwrite at a tracked
        // offset. Positional mode self-corrects to streaming only on an
        // unseekable target (terminal, pipe); command substitution redirects
        // stdout to a *seekable* capture file, where positional writes would
        // succeed at a stale offset and scatter the output. Streaming is also
        // correct now that the shell is single-threaded (the one reason to
        // prefer positional — seek-position thread-safety — no longer applies).
        .stdout_writer = std.Io.File.Writer.initStreaming(std.Io.File.stdout(), compat.io(), writer_buffer),
        // Unbuffered (empty buffer → every write drains straight to fd 2): builtin
        // diagnostics must reach the terminal immediately and must not sit in a
        // buffer that a redirect or `2>` never flushes.
        .stderr_writer = std.Io.File.Writer.initStreaming(std.Io.File.stderr(), compat.io(), &.{}),
        .path_cache = std.StringHashMap(PathCacheEntry).init(allocator),
        .job_table = jobs.JobTable.init(allocator),
        .opt_login_shell = is_login,
        .rcfile = rcfile,
    };

    // Every variable inherited from the environment is exported by definition —
    // record their names so that reassigning one (e.g. PATH=...) keeps it in the
    // child environment, while a brand-new `x=1` does not.
    {
        const env_ptr = compat.posix.environ();
        var ei: usize = 0;
        while (env_ptr[ei]) |entry| : (ei += 1) {
            const slice = std.mem.sliceTo(entry, 0);
            const eq = std.mem.indexOfScalar(u8, slice, '=') orelse continue;
            shell.markExported(slice[0..eq]) catch {};
        }
    }

    // Initialize PWD the way bash does: keep an inherited logical PWD when it
    // names the current directory (e.g. /tmp on macOS is a symlink to
    // /private/tmp but bash keeps PWD=/tmp), otherwise use physical getcwd.
    {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var pwd_slice: ?[]const u8 = null;
        if (posix.getenv("PWD")) |env_pwd| {
            if (env_pwd.len > 0 and env_pwd[0] == '/' and posix.pathIsCwd(env_pwd.ptr)) {
                pwd_slice = env_pwd;
            }
        }
        if (pwd_slice == null) {
            if (posix.getcwd(&cwd_buf)) |cwd| {
                pwd_slice = cwd;
            } else |_| {}
        }
        if (pwd_slice) |pwd| {
            const key = shell.allocator.dupe(u8, "PWD") catch null;
            const val = shell.allocator.dupe(u8, pwd) catch null;
            if (key != null and val != null) {
                shell.variables.put(key.?, val.?) catch {
                    shell.allocator.free(key.?);
                    shell.allocator.free(val.?);
                };
            } else {
                if (key) |k| shell.allocator.free(k);
                if (val) |v| shell.allocator.free(v);
            }
        }
        shell.markExported("PWD") catch {};
    }

    // Bash-initialized special parameters (so ${#IFS}, $LINENO, etc. work).
    {
        const init_var = struct {
            fn put(s: *Shell, k: []const u8, v: []const u8) void {
                if (s.variables.contains(k)) return;
                const kc = s.allocator.dupe(u8, k) catch return;
                const vc = s.allocator.dupe(u8, v) catch {
                    s.allocator.free(kc);
                    return;
                };
                s.variables.put(kc, vc) catch {
                    s.allocator.free(kc);
                    s.allocator.free(vc);
                };
            }
        }.put;
        init_var(shell, "IFS", " \t\n");
        init_var(shell, "OPTIND", "1");
    }

    // don't enable raw mode here - will be enabled by run() for interactive mode
    // this prevents issues with child processes in non-interactive mode

    // load config only for interactive mode
    if (load_config) {
        shell.loadConfig() catch {}; // don't fail if no config file
        shell.loadKeybindings();
    }

    return shell;
}

pub fn deinit(self: *Shell) void {
    // kill + reap live agent sessions first: an exiting shell leaves no
    // orphaned agent running unattended (fail-closed)
    session_mod.shutdownAll(self);
    self.sessions.deinit(self.allocator);

    // restore terminal mode before cleanup
    self.disableRawMode();

    // restore default cursor style
    self.setCursorStyle(.default) catch {};

    // cleanup aliases
    var it = self.aliases.iterator();
    while (it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    self.aliases.deinit();
    var al_it = self.alias_lines.keyIterator();
    while (al_it.next()) |k| self.allocator.free(k.*);
    self.alias_lines.deinit();

    // cleanup exported-name set (owns its keys)
    var ex_it = self.exported.keyIterator();
    while (ex_it.next()) |k| self.allocator.free(k.*);
    self.exported.deinit();

    // cleanup variables
    var var_it = self.variables.iterator();
    while (var_it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.*);
    }
    var unset_it = self.unset_names.keyIterator();
    while (unset_it.next()) |k| self.allocator.free(k.*);
    self.unset_names.deinit();
    self.variables.deinit();

    // cleanup arrays
    var arr_it = self.arrays.iterator();
    while (arr_it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        entry.value_ptr.deinit();
    }
    self.arrays.deinit();

    // cleanup functions
    var fn_it = self.functions.iterator();
    while (fn_it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        entry.value_ptr.*.destroy(self.allocator); // free AST
    }
    self.functions.deinit();

    if (self.history) |h| h.deinit();

    // cleanup completion state
    self.completion.deinit(self.allocator);

    // cleanup path cache
    if (self.cached_path_env) |p| self.allocator.free(p);
    var path_it = self.path_cache.iterator();
    while (path_it.next()) |entry| {
        self.allocator.free(entry.key_ptr.*);
        self.allocator.free(entry.value_ptr.path);
    }
    self.path_cache.deinit();

    // cleanup job table
    self.job_table.deinit();

    // cleanup traps
    self.traps.deinit();

    // cleanup readonly names and declare attributes
    var ro_it = self.readonly_names.keyIterator();
    while (ro_it.next()) |k| self.allocator.free(k.*);
    self.readonly_names.deinit();
    var attr_it = self.var_attrs.keyIterator();
    while (attr_it.next()) |k| self.allocator.free(k.*);
    self.var_attrs.deinit();

    // cleanup local variable scopes, heredoc temp paths, process substitutions
    for (self.local_scopes.items) |*scope| {
        for (scope.items) |*saved| {
            self.allocator.free(saved.name);
            if (saved.scalar) |v| self.allocator.free(v);
            if (saved.array) |*arr| arr.deinit();
        }
        scope.deinit(self.allocator);
    }
    self.local_scopes.deinit(self.allocator);
    for (self.heredoc_temps.items) |p| self.allocator.free(p);
    self.heredoc_temps.deinit(self.allocator);
    for (self.dir_stack.items) |p| self.allocator.free(p);
    self.dir_stack.deinit(self.allocator);
    eval.cleanupProcessSubst(self);
    self.proc_substs.deinit(self.allocator);
    if (self.log_file) |file| file.close(compat.io());

    // Null out global pointer BEFORE freeing — prevents signal handler
    // from dereferencing freed memory if SIGWINCH arrives during shutdown.
    @atomicStore(?*Shell, &global_shell, null, .release);

    self.allocator.free(self.search_buffer);
    self.allocator.free(self.stdout().buffer);
    self.allocator.destroy(self);
}
/// Get command slice (prefers edit_buf)
fn getCommand(self: *Shell) []const u8 {
    return self.edit_buf.slice();
}

pub fn clearCommand(self: *Shell) void {
    self.edit_buf.clear();
}

/// Render using TermView
pub fn renderLine(self: *Shell) !void {
    if (self.defer_redraw) return;
    // update ghost text suggestion before rendering
    completion_mod.updateGhostText(self);
    self.term_view.ghost_text = self.ghost.buf[0..self.ghost.len];
    var prompt_buf: [prompt_mod.PROMPT_BUF_SIZE]u8 = undefined;
    const prompt = prompt_mod.buildPrompt(self, &prompt_buf);
    try self.term_view.render(&self.edit_buf, prompt.slice, prompt.visible_len);
}

/// Show live search results as user types
pub fn showSearchMatch(self: *Shell) !void {
    const writer = self.stdout();
    const search_term = self.search_buffer[0..self.search_len];

    // clear line and everything below (search result may wrap)
    try writer.writeAll("\r\x1b[J(reverse-i-search): ");
    try writer.writeAll(search_term);

    // find and show best match
    if (self.search_len > 0 and self.history != null) {
        const matches = self.history.?.substringSearch(search_term, self.allocator) catch return;
        defer self.allocator.free(matches);

        if (matches.len > 0) {
            // clamp the cycle index to the available matches (stops at oldest)
            if (self.search_index >= matches.len) self.search_index = matches.len - 1;
            const entry_idx = matches[self.search_index].entry_index;
            const entry = self.history.?.entries.items[entry_idx];
            const cmd = self.history.?.getCommand(entry);

            // show match after separator
            try writer.writeAll(" → ");
            try writer.writeAll(cmd);

            // store match in edit buffer for when user presses enter
            self.edit_buf.set(cmd);
        }
    }
    try writer.flush(); // flush erase before any stderr redraw
}

/// Look up a command in PATH, using cache when possible
pub fn lookupCommand(self: *Shell, cmd_name: []const u8) ?[]const u8 {
    // don't cache absolute/relative paths
    if (cmd_name.len > 0 and (cmd_name[0] == '/' or cmd_name[0] == '.')) {
        return null;
    }

    // Check cache first only when using the shell's regular PATH; `command -p`
    // must resolve with its override rather than a cached PATH hit (#225).
    if (self.command_path_override == null) {
        self.syncPathCache();
        if (self.path_cache.get(cmd_name)) |cached| {
            const cached_path = cached.path;
            // One stat syscall per hit instead of open+fstat+close (#257);
            // also honour the execute bit and reject directories/symlinks.
            var pz: [std.fs.max_path_bytes:0]u8 = undefined;
            const pathz = std.fmt.bufPrintSentinel(&pz, "{s}", .{cached_path}, 0) catch return null;
            if (compat.posix.statPath(pathz, true)) |st| {
                if (st.mode & 0o170000 == 0o100000 and st.mode & 0o111 != 0) return cached_path;
            }
            {
                // file no longer exists, remove from cache
                if (self.path_cache.fetchRemove(cmd_name)) |kv| {
                    self.allocator.free(kv.key);
                    self.allocator.free(kv.value.path);
                }
                return self.searchPath(cmd_name);
            }
        }
    }

    return self.searchPath(cmd_name);
}

/// Clear cached command paths whenever PATH changes so a stale directory
/// cannot shadow a later PATH entry.
fn syncPathCache(self: *Shell) void {
    const cur = self.variables.get("PATH") orelse (posix.getenv("PATH") orelse "");
    if (self.cached_path_env) |old| {
        if (std.mem.eql(u8, old, cur)) return;
        self.allocator.free(old);
        self.cached_path_env = null;
        var it = self.path_cache.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.path);
        }
        self.path_cache.clearRetainingCapacity();
    }
    self.cached_path_env = self.allocator.dupe(u8, cur) catch null;
}

/// Increment the execution hit count for a cached command (for `hash`).
pub fn recordCommandHit(self: *Shell, cmd_name: []const u8) void {
    if (self.path_cache.getPtr(cmd_name)) |entry| {
        entry.hits += 1;
    }
}

/// Reset hit count to 0 for `hash NAME` (bash resets hits on explicit hash).
pub fn resetCommandHit(self: *Shell, cmd_name: []const u8) void {
    if (self.path_cache.getPtr(cmd_name)) |entry| {
        entry.hits = 0;
    }
}

fn searchPath(self: *Shell, cmd_name: []const u8) ?[]const u8 {
    // Check shell variables first (for exported PATH), then fall back to system env
    const path_env = self.command_path_override orelse
        self.variables.get("PATH") orelse (posix.getenv("PATH") orelse return null);

    var path_iter = std.mem.splitScalar(u8, path_env, ':');
    while (path_iter.next()) |dir| {
        // POSIX: an empty PATH component means the current directory (#225).
        const search_dir = if (dir.len == 0) "." else dir;

        // build full path on the stack: no allocation on a PATH lookup miss
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ search_dir, cmd_name }) catch continue;

        // check if file exists, is a regular file and is executable
        var pathz: [std.fs.max_path_bytes:0]u8 = undefined;
        const fullz = std.fmt.bufPrintSentinel(&pathz, "{s}", .{full_path}, 0) catch continue;
        const st = compat.posix.statPath(fullz, true) orelse continue;
        if (st.mode & 0o170000 != 0o100000 or st.mode & 0o111 == 0) continue;

        // found it - cache and return
        const key_copy = self.allocator.dupe(u8, cmd_name) catch return null;
        const path_copy = self.allocator.dupe(u8, full_path) catch {
            self.allocator.free(key_copy);
            return null;
        };
        self.path_cache.put(key_copy, .{ .path = path_copy, .hits = 0 }) catch {
            self.allocator.free(key_copy);
            self.allocator.free(path_copy);
            return null;
        };

        return path_copy;
    }

    return null;
}

pub fn run(self: *Shell) !void {
    self.running = true;

    // enable raw mode for interactive input handling
    try self.enableRawMode();

    // setup signal handler for terminal resize
    self.setupResizeHandler();

    // setup job control signal handlers (ignore SIGTTIN/SIGTTOU)
    setupJobControlSignals();
    self.job_control = true;

    // initialize terminal dimensions
    const initial_size = self.getTerminalSize();
    self.terminal_width = initial_size.width;
    self.terminal_height = initial_size.height;

    // set initial cursor style based on vim mode
    const initial_cursor = if (self.vim_mode == .normal) CursorStyle.block else CursorStyle.bar;
    try self.setCursorStyle(initial_cursor);

    self.notifyBackgroundJobs();
    self.runPromptCommand();
    self.stdout().flush() catch {};
    try self.renderLine();

    var last_action: Action = .none;

    while (self.running) {
        // handle terminal resize (atomic access - signal handler may set this)
        if (@atomicLoad(bool, &self.terminal_resized, .acquire)) {
            @atomicStore(bool, &self.terminal_resized, false, .release);
            try self.handleResize();
        }

        self.log(last_action);

        last_action = try self.readNextAction();
        // Drain queued keystrokes before repainting: coalescing redraws keeps
        // the raw-mode input queue from overflowing on fast paste/typing.
        var stdin_pfd = [_]posix.pollfd{.{
            .fd = posix.STDIN_FILENO,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const queued_input = posix.pollRaw(&stdin_pfd, 0) > 0;
        self.defer_redraw = queued_input and last_action != .execute_command;
        try line_editor.handleAction(self, last_action);
        self.defer_redraw = false;
        try self.stdout().flush();
    }

    // restore terminal and exit immediately (std.process.exit skips deinit,
    // so live agent sessions must be killed + reaped here — fail-closed)
    session_mod.shutdownAll(self);
    self.disableRawMode();
    self.setCursorStyle(.default) catch {};
    self.stdout().flush() catch {};
    if (self.history) |h| h.sync();
    self.exitWithTrap(self.last_exit_code);
}

pub inline fn stdout(self: *Shell) *std.Io.Writer {
    return &self.stdout_writer.interface;
}

/// Unbuffered stderr writer (fd 2). A pure getter with no side effects (#256).
/// Builtins send every error here, matching bash — so `cmd 2>/dev/null`
/// silences them and `x=$(cmd)` does not capture them.
pub inline fn stderr(self: *Shell) *std.Io.Writer {
    return &self.stderr_writer.interface;
}

/// Diagnostics writer: flushes buffered stdout first so a preceding line of
/// normal output still appears before the error. Callers that print diagnostics
/// use this explicit name rather than relying on a getter side effect (#256).
pub inline fn diagnostics(self: *Shell) *std.Io.Writer {
    self.stdout_writer.interface.flush() catch {};
    return &self.stderr_writer.interface;
}

/// Mark `name` as exported to child processes (idempotent; owns a copy of the
/// name). Called by `export` and for every variable inherited from the env.
pub fn markExported(self: *Shell, name: []const u8) !void {
    if (self.exported.contains(name)) return;
    const owned = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(owned);
    try self.exported.put(owned, {});
}

/// Whether `name` should be placed in a child process's environment.
pub fn isExported(self: *Shell, name: []const u8) bool {
    return self.exported.contains(name);
}

/// `$-`: the single-letter shell options currently set, one letter each, in
/// bash's order: `e`, `f`, `h`, `u`, `x`, `B`, `C`, `c` (h/B/c are bash's
/// always-on hashall/braceexpand/command flags).
pub fn optionFlags(self: *Shell, buf: *[16]u8) []const u8 {
    var n: usize = 0;
    if (self.opt_errexit) {
        buf[n] = 'e';
        n += 1;
    }
    if (self.opt_noglob) {
        buf[n] = 'f';
        n += 1;
    }
    buf[n] = 'h';
    n += 1;
    if (self.opt_nounset) {
        buf[n] = 'u';
        n += 1;
    }
    if (self.opt_xtrace) {
        buf[n] = 'x';
        n += 1;
    }
    buf[n] = 'B';
    n += 1;
    if (self.opt_errtrace) {
        buf[n] = 'E';
        n += 1;
    }
    if (self.opt_noclobber) {
        buf[n] = 'C';
        n += 1;
    }
    buf[n] = 'c';
    n += 1;
    return buf[0..n];
}

/// Bind the positional parameters of one shell invocation: $0 is `name` (when
/// the invocation has one), $1..$n are `args`, and $# is their count, $0
/// excluded. `-c`, a script file and the POSIX ENOEXEC fallback all bind
/// through here, so no form can drift on what $0 or $# means.
pub fn setPositionals(self: *Shell, name: ?[]const u8, args: []const []const u8) void {
    // Delegate to eval's single positional owner: clears stale higher $N and
    // frees replaced values (#152, #202, #255).
    eval.clearPositionals(self);
    if (name) |n| eval.setShellVar(self, "0", n) catch {};
    eval.setPositionals(self, args) catch {};
}

/// Run a script file the way `pzish <script> <args>` does: bind $0/$1.., read
/// the file, execute it, run the EXIT trap and exit with its status. Returns
/// nothing — both callers (main's script mode and the POSIX ENOEXEC fallback
/// in eval) are finished with this process once the script has run, and
/// sharing the owner is what makes the fallback behave like a script
/// invocation rather than merely resemble one.
/// Run the EXIT trap on every non-interactive exit path and exit with its
/// resulting status (`exit N` inside the trap can override the status, #245).
pub fn exitWithTrap(self: *Shell, code: u8) noreturn {
    self.exit_code = code;
    self.runExitTrap();
    self.stdout().flush() catch {};
    if (self.log_file) |file| {
        file.close(compat.io());
        self.log_file = null;
    }
    std.process.exit(self.exit_code);
}

pub fn runScriptFile(self: *Shell, script_path: []const u8, args: []const []const u8) noreturn {
    self.setPositionals(script_path, args);

    const content = std.Io.Dir.cwd().readFileAlloc(compat.io(), script_path, self.allocator, .limited(1024 * 1024)) catch |err| {
        std.debug.print("pzish: cannot read script '{s}': {}\n", .{ script_path, err });
        // bash: missing script -> 127, unreadable/directory -> 126 (#183).
        const code: u8 = switch (err) {
            error.FileNotFound, error.NameTooLong => 127,
            error.AccessDenied, error.IsDir, error.NotDir => 126,
            else => 1,
        };
        self.exitWithTrap(code);
    };
    defer self.allocator.free(content);

    // A file that is not text is not a shell script: walking a binary's bytes
    // into the parser reports a syntax error for something that was never
    // shell syntax at all. bash refuses these with 126 after sampling the
    // first 80 bytes — the same sample size, so the same files are refused.
    const sample_end = std.mem.indexOfScalar(u8, content[0..@min(content.len, 80)], '\n') orelse @min(content.len, 80);
    if (std.mem.indexOfScalar(u8, content[0..sample_end], 0) != null) {
        std.debug.print("pzish: {s}: cannot execute binary file\n", .{script_path});
        self.exitWithTrap(126);
    }

    // `# zish-deps:` in the leading comment block: a script that declares its
    // feat dependencies does not get to run when they do not resolve. 127,
    // because what is missing is a command the script needs, and nothing of
    // the script has run yet.
    const deps = eval.checkScriptDeps(self, content);
    if (!deps.ok()) {
        eval.scriptDepsDiagnose(self, script_path, &deps);
        self.stdout().flush() catch {};
        self.exitWithTrap(127);
    }

    if (self.opt_verbose) echoInput(content);
    const exit_code = self.executeCommand(content) catch |err| {
        // An arithmetic failure has already named itself and the expression;
        // bash makes it fatal to a non-interactive shell, and so do we.
        if (!arith.reported(err)) std.debug.print("pzish: error executing script: {}\n", .{err});
        self.stdout().flush() catch {};
        self.exitWithTrap(1);
    };
    self.exitWithTrap(exit_code);
}

fn echoInput(content: []const u8) void {
    // Bash `-v` echoes each input line to stderr before executing it.
    var i: usize = 0;
    while (i < content.len) {
        const nl = std.mem.indexOfScalarPos(u8, content, i, '\n') orelse content.len;
        compat.writeAll(.stderr(), content[i..@min(nl + 1, content.len)]) catch {};
        i = nl + 1;
    }
}

/// Non-interactive execution of commands from stdin until EOF (#160).
pub fn runStdinScript(self: *Shell) noreturn {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(self.allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = compat.readAll(std.Io.File.stdin(), &chunk) catch |err| {
            std.debug.print("pzish: error reading stdin: {}\n", .{err});
            self.exitWithTrap(1);
        };
        if (n == 0) break;
        buf.appendSlice(self.allocator, chunk[0..n]) catch {
            std.debug.print("pzish: stdin script too large\n", .{});
            self.exitWithTrap(1);
        };
        if (buf.items.len > 16 * 1024 * 1024) {
            std.debug.print("pzish: stdin script too large\n", .{});
            self.exitWithTrap(1);
        }
    }
    if (self.opt_verbose) echoInput(buf.items);
    const exit_code = self.executeCommand(buf.items) catch |err| {
        if (!arith.reported(err)) std.debug.print("pzish: error executing stdin: {}\n", .{err});
        self.stdout().flush() catch {};
        self.exitWithTrap(1);
    };
    self.exitWithTrap(exit_code);
}

// cursor styles for vim modes
pub const CursorStyle = enum {
    block, // normal mode
    bar, // insert mode
    default, // restore terminal default

    fn escapeCode(self: CursorStyle) []const u8 {
        return switch (self) {
            .block => "\x1b[2 q", // steady block cursor
            .bar => "\x1b[6 q", // steady bar cursor
            .default => "\x1b[0 q", // reset to default
        };
    }
};

pub fn setCursorStyle(_: *Shell, style: CursorStyle) !void {
    // Write to stderr so it doesn't interfere with pipelines.
    //
    // Only when stderr is a terminal: cursor-shape control is meaningless to a
    // file or a pipe, and emitting it there corrupts whatever is reading. The
    // fuzz test binary hit exactly that — Shell.deinit reset the cursor into
    // the build runner's protocol stream and failed the step.
    if (!posix.isatty(posix.STDERR_FILENO)) return;
    _ = posix.write(posix.STDERR_FILENO, style.escapeCode()) catch {};
}

const TerminalSize = struct {
    width: usize,
    height: usize,
};

/// bash's `shopt -s checkwinsize` refreshes COLUMNS/LINES after each command
/// from the terminal's current size. pzish's editor already tracks TIOCGWINSZ
/// directly, so this only syncs the shell variables when the option is on.
fn syncWinsizeVars(self: *Shell) void {
    if (!self.opt_checkwinsize) return;
    const ws = posix.ioctlWinsize(posix.STDOUT_FILENO) orelse return;
    if (ws.col == 0 or ws.row == 0) return;
    var buf: [16]u8 = undefined;
    if (std.fmt.bufPrint(&buf, "{d}", .{ws.col})) |s| {
        eval.setShellVar(self, "COLUMNS", s) catch {};
    } else |_| {}
    if (std.fmt.bufPrint(&buf, "{d}", .{ws.row})) |s| {
        eval.setShellVar(self, "LINES", s) catch {};
    } else |_| {}
}

fn getTerminalSize(_: *Shell) TerminalSize {
    const ws = posix.ioctlWinsize(posix.STDOUT_FILENO) orelse
        return .{ .width = 80, .height = 24 };
    if (ws.col > 0 and ws.row > 0) {
        return .{ .width = ws.col, .height = ws.row };
    }
    return .{ .width = 80, .height = 24 }; // fallback if ioctl fails
}

fn handleSigwinch(_: posix.SIG) callconv(.c) void {
    // atomic load to safely access from signal handler context
    const shell = @atomicLoad(?*Shell, &global_shell, .acquire);
    if (shell) |s| {
        @atomicStore(bool, &s.terminal_resized, true, .release);
    }
}

fn setupResizeHandler(self: *Shell) void {
    // atomic store to safely publish to signal handler
    @atomicStore(?*Shell, &global_shell, self, .release);

    const SIGWINCH: posix.SIG = if (@hasField(posix.SIG, "WINCH")) .WINCH else (std.enums.fromInt(posix.SIG, 28) orelse .INT);

    const empty_mask: posix.sigset_t = std.mem.zeroes(posix.sigset_t);

    var act = posix.Sigaction{
        .handler = .{ .handler = handleSigwinch },
        .mask = empty_mask,
        .flags = 0,
    };

    posix.sigaction(SIGWINCH, &act, null);
}

/// Set up signal handlers for job control
/// Interactive shells must ignore SIGTTIN/SIGTTOU to avoid being stopped
/// when terminal control is temporarily given to a child process group,
/// and SIGINT/SIGQUIT/SIGTSTP so that Ctrl+C/Ctrl+Z with the terminal in
/// cooked mode (while a foreground child runs, or in any race window at the
/// prompt) cannot kill or stop the shell itself. This is only called from
/// run(), so scripts keep default dispositions. Forked children reset all of
/// these to SIG_DFL before exec (jobs.resetChildSignals), so foreground
/// programs still receive Ctrl+C/Ctrl+Z normally. The `suspend_shell` action
/// and foreground child spawning (foreground.Session.setupChild / jobs.resetChildSignals)
/// temporarily restore defaults around their specific needs.
fn setupJobControlSignals() void {
    const ignore_action = posix.Sigaction{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = std.mem.zeroes(posix.sigset_t),
        .flags = 0,
    };

    // Ignore SIGTTIN - sent when bg process reads from terminal
    posix.sigaction(posix.SIG.TTIN, &ignore_action, null);

    // Ignore SIGTTOU - sent when bg process writes to terminal
    posix.sigaction(posix.SIG.TTOU, &ignore_action, null);

    // Ignore keyboard signals for the shell itself (bash does the same).
    posix.sigaction(posix.SIG.INT, &ignore_action, null);
    posix.sigaction(posix.SIG.QUIT, &ignore_action, null);
    posix.sigaction(posix.SIG.TSTP, &ignore_action, null);
}

fn handleResize(self: *Shell) !void {
    // get current terminal size
    const new_size = self.getTerminalSize();

    // check if dimensions actually changed
    if (new_size.width == self.terminal_width and new_size.height == self.terminal_height) {
        return; // spurious SIGWINCH, nothing changed
    }

    // Debounce rapid resizes to avoid redraw storms during a window drag.
    //
    // A WIDTH change must NOT be debounced into a "do nothing" return:
    // TermView.render() runs its own updateSize() on the very next keystroke and
    // adopts the new width regardless. If we have not reset the row/col tracking
    // by then, that render moves the cursor up by a now-stale term.row and erases
    // content it then fails to repaint — the screen blanks until the next key
    // (the resize-related blank). So a width change always runs the
    // geometry-coherent redraw below (cheap, a single render); the debounce only
    // throttles height-only changes, where no reflow happens.
    const now = compat.monotonicMs();
    const debounce_ms = 50; // wait 50ms between redraws
    const width_changed = new_size.width != self.terminal_width;
    if (!width_changed and now - self.last_resize_time < debounce_ms) {
        // schedule another check by keeping the flag set
        @atomicStore(bool, &self.terminal_resized, true, .release);
        return;
    }
    self.last_resize_time = now;

    // update stored dimensions
    self.terminal_width = new_size.width;
    self.terminal_height = new_size.height;

    // update term_view dimensions
    self.term_view.term.width = @intCast(new_size.width);
    self.term_view.term.height = @intCast(new_size.height);
    self.term_view.last_width = @intCast(new_size.width); // keep render()'s own size check in sync

    // Move to the top of our region. term.row is still the valid pre-reflow
    // offset (no render has run at the new width yet). We do NOT erase here: the
    // erase is left to render(), which emits \x1b[J atomically with the content
    // in a single stderr write. Erasing on stdout and flushing it separately
    // opens a cross-FD window where the screen is blank between the stdout-erase
    // flush and the stderr redraw. Repositioning only (no erase) is safe to
    // flush across FDs because it leaves the screen contents intact.
    if (self.term_view.term.row > 0) {
        try self.stdout().print("\x1b[{d}A", .{self.term_view.term.row});
    }
    try self.stdout().writeAll("\r");
    try self.stdout().flush(); // sync cursor move before the stderr redraw
    self.term_view.term.row = 0;
    self.term_view.term.col = 0;
    self.term_view.last_hash = 0;

    try self.renderLine();
    if (self.completion.mode and self.completion.displayed) {
        try completion_mod.displayCompletions(self);
    }
}

fn log(self: *Shell, last_action: Action) void {
    if (self.log_file) |file| {
        var buff: [4096]u8 = undefined;
        // Bound command/search text so a long line can never overflow buff and
        // abort interactive mode when --debug-log-file is active (#256).
        const cmd = self.edit_buf.slice();
        const cmd_end = cmd.len -| (cmd.len -% @min(cmd.len, 512));
        const search = self.search_buffer[0..self.search_len];
        const search_end = search.len -| (search.len -% @min(search.len, 256));
        const slice = std.fmt.bufPrint(
            buff[0..],
            "\x1b[H\x1b[J" ++
                "State:\n" ++
                "\tcursor: {}\n" ++
                "\tvim_mode: {s}\n" ++
                "\thistory_index: {}\n" ++
                "\tbuf_len: {}\n" ++
                "\tsearch_mode: {}\n" ++
                "\tsearch_len: {}\n" ++
                "\tcommand: '{s}'\n" ++
                "\tsearch_buffer: '{s}'\n" ++
                "\tlast_action: '{}'\n",
            .{
                self.edit_buf.cursor, @tagName(self.vim_mode),
                self.history_index,   self.edit_buf.len,
                self.search_mode,     self.search_len,
                cmd[0..cmd_end],      search[0..search_end],
                last_action,
            },
        ) catch return;
        compat.writeAll(file, slice) catch {};
    }
}

fn readNextAction(self: *Shell) !Action {
    // Wait for input with poll() before reading, and let EINTR surface: a
    // SIGWINCH must return control to run()'s loop so it reflows the line at the
    // new width immediately (zsh-parity), not sit blocked until the next
    // keystroke. std.posix.poll and readStreaming both retry EINTR internally,
    // so use the libc poll directly — it returns -1/EINTR, and run() then sees
    // the terminal_resized flag on the next loop turn.
    // Multiplex {stdin} ∪ {session-feat fds}: an agent session's frames are
    // serviced between keystrokes, so the prompt stays live while a session
    // feat runs (the agent-armor async substrate). Sessions are polled and
    // serviced first; stdin readiness then falls through to the key read.
    // one slot for stdin, then per session: its pipe fd, its control FIFO
    // (cross-process `session answer`/`kill`), and (if a tool run is in
    // flight) the tool child's pidfd
    var pfds: [1 + 3 * session_mod.MAX_SESSIONS]posix.pollfd = undefined;
    pfds[0] = .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 };
    var nfds: usize = 1;
    for (self.sessions.items) |*s| {
        if (nfds >= pfds.len) break;
        pfds[nfds] = .{ .fd = s.r, .events = posix.POLL.IN, .revents = 0 };
        nfds += 1;
        if (s.ctl_fd >= 0 and nfds < pfds.len) {
            pfds[nfds] = .{ .fd = s.ctl_fd, .events = posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (s.tool) |t| {
            if (t.pidfd >= 0 and nfds < pfds.len) {
                pfds[nfds] = .{ .fd = t.pidfd, .events = posix.POLL.IN, .revents = 0 };
                nfds += 1;
            }
        }
    }
    const prc = posix.pollRaw(pfds[0..nfds], -1);
    if (prc < 0) return .none; // EINTR (SIGWINCH) — loop again
    if (prc == 0) return .none;
    if ((pfds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0 and
        (pfds[0].revents & posix.POLL.IN) == 0)
    {
        // PTY hangup: no more input will ever arrive; exit the event loop
        // instead of spinning forever (#160).
        self.running = false;
        return .none;
    }

    if (nfds > 1) {
        // Collect ready fds first: servicing can remove sessions (done/EOF),
        // which mutates the table the pfds were built from.
        var ready: [3 * session_mod.MAX_SESSIONS]posix.fd_t = undefined;
        var nready: usize = 0;
        for (pfds[1..nfds]) |p| {
            if (p.revents != 0) { // IN, HUP or ERR all mean "go read it"
                ready[nready] = p.fd;
                nready += 1;
            }
        }
        for (ready[0..nready]) |fd| session_mod.serviceFd(self, fd);
    }
    if ((pfds[0].revents & posix.POLL.IN) == 0) return .none;

    var temp_buf: [1]u8 = undefined;
    const count = try compat.readAll(std.Io.File.stdin(), temp_buf[0..]);
    if (count == 0) {
        self.running = false; // stdin EOF: exit cleanly (#160)
        return .none;
    }
    const char = temp_buf[0];

    // Always check for escape sequences (arrow keys, Ctrl+arrows, paste end, etc.)
    if (char == '\x1b') {
        return dispatch.escapeSequenceAction(self);
    }

    // In paste mode (and insert mode), buffer content for editing
    // In normal mode, don't capture chars as input even if paste_mode is stuck
    if (self.paste_mode and self.vim_mode == .insert) {
        if (char == CTRL_C) {
            self.paste_mode = false;
            return .cancel;
        }
        // Store newlines and tabs for multiline/indented pasted editing
        if (char == '\n' or char == '\r') {
            return .{ .input_char = '\n' };
        }
        if (char == '\t') {
            return .{ .input_char = '\t' };
        }
        // Printable ASCII or any UTF-8 byte (>= 0x80). Dropping non-ASCII here
        // is why pasted commands with accents / CJK / a stray non-breaking space
        // or em-dash from a web page get silently corrupted.
        if ((char >= 32 and char <= 126) or char >= 0x80) {
            return .{ .input_char = char };
        }
        return .none;
    }

    if (self.search_mode) {
        return self.getSearchModeAction(char);
    }

    // dispatch based on vim mode (mode-aware key routing lives in dispatch.zig)
    return switch (self.vim_mode) {
        .normal => dispatch.normalModeDispatch(self, char),
        .insert => dispatch.resolveInsertAction(self, char),
    };
}

// In vim normal mode the cursor rests ON a character, never past the end of
// its line. After a delete at end-of-line it can land on the newline/end, so
// pull it back onto the last character (no-op in insert mode or at line start).
pub fn clampCursorNormal(self: *Shell) void {
    if (self.vim_mode != .normal) return;
    const b = &self.edit_buf;
    const at_line_end = b.cursor >= b.len or b.text[b.cursor] == '\n';
    if (at_line_end and b.cursor > 0 and b.text[b.cursor - 1] != '\n') {
        _ = b.moveLeft();
    }
}

fn getSearchModeAction(self: *Shell, char: u8) Action {
    return switch (char) {
        '\n' => .{ .exit_search_mode = true },
        '\x1b', CTRL_C, 0x07 => .{ .exit_search_mode = false }, // Esc, Ctrl-C, Ctrl-G
        CTRL_R => blk: {
            // Ctrl+R again: advance to the next (older) match
            self.search_index += 1;
            break :blk .search_next_match;
        },
        8, 127 => blk: {
            if (self.search_len > 0) {
                break :blk .backspace;
            }
            break :blk .none;
        },
        32...126, 0x80...0xFF => .{ .input_char = char },
        else => .none,
    };
}

/// Single owner of the line editor's raw termios transformation.
pub fn rawTermios(base: posix.termios) posix.termios {
    var t = base;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.iflag.ICRNL = false;
    t.iflag.IXON = false;
    t.cc[compat.posix.VMIN] = 1;
    t.cc[compat.posix.VTIME] = 0;
    return t;
}

pub fn enableRawMode(self: *Shell) !void {
    const stdin_fd = posix.STDIN_FILENO;

    // use saved original if available (prevents child processes from
    // corrupting our terminal state), otherwise read current state
    const orig = if (self.original_termios) |o|
        o
    else blk: {
        const current = posix.tcgetattr(stdin_fd) catch return;
        self.original_termios = current;
        break :blk current;
    };
    const termios = rawTermios(orig);

    // apply the changes
    posix.tcsetattr(stdin_fd, .NOW, termios) catch return;

    // enable bracketed paste mode (write to stderr to avoid capture by redirects,
    // and only when stderr is a terminal — see disableRawMode)
    if (posix.isatty(posix.STDERR_FILENO)) {
        _ = posix.write(posix.STDERR_FILENO, "\x1b[?2004h") catch {};
    }
}

/// Preserve a partial last line of command output before a fresh prompt.
/// render() starts with `\r\x1b[J`, so output that didn't end in a newline
/// (e.g. a JSON error body from curl) was drawn and then erased by the prompt.
/// zsh's PROMPT_SP trick: print a reverse-video `%` then width-1 spaces. From
/// column 0 that exactly fills the row (deferred wrap, no scroll) and `\r\x1b[K`
/// erases it; from column c>0 it wraps onto a new row, so `\r\x1b[K` clears only
/// that row and the partial line survives, marked with `%`. Written to stderr,
/// the fd render() uses, after the caller has flushed command output.
pub fn preservePartialLine(self: *Shell) void {
    if (!posix.isatty(posix.STDERR_FILENO)) return;
    const w: usize = self.terminal_width;
    if (w < 2) return;
    const fd = posix.STDERR_FILENO;
    _ = posix.write(fd, "\x1b[7m%\x1b[27m") catch return;
    const spaces = &@as([256]u8, @splat(' '));
    var left = w - 1; // must fill the row exactly, whatever the width
    while (left > 0) {
        const n = posix.write(fd, spaces[0..@min(left, spaces.len)]) catch return;
        if (n == 0) return;
        left -= n;
    }
    _ = posix.write(fd, "\r\x1b[K") catch {};
}

/// Re-assert raw mode — termios only, no escape sequences (unlike
/// enableRawMode, which also toggles bracketed paste). A backstop: called after
/// every command so the line editor is guaranteed to read a raw terminal, even
/// if a command left it cooked or otherwise altered its modes. Without this the
/// prompt could get stuck echoing "^C" and line-buffering input — the shell
/// must own its input mode by construction, not trust every child to restore
/// it. Cheap enough to run per command; no per-keystroke cost.
pub fn ensureRawMode(self: *Shell) void {
    const orig = self.original_termios orelse return;
    posix.tcsetattr(posix.STDIN_FILENO, .NOW, rawTermios(orig)) catch {};
}

pub fn disableRawMode(self: *Shell) void {
    // Disable bracketed paste mode. Written to stderr to avoid capture by
    // redirects, and only when stderr is a terminal: sending mode-switch
    // escapes to a pipe or file is noise at best and corrupts a structured
    // consumer at worst (this fired into the test runner's protocol stream).
    if (posix.isatty(posix.STDERR_FILENO)) {
        _ = posix.write(posix.STDERR_FILENO, "\x1b[?2004l") catch {};
    }

    if (self.original_termios) |original| {
        const stdin_fd = posix.STDIN_FILENO;
        posix.tcsetattr(stdin_fd, .NOW, original) catch {};
    }
}

pub fn handleHistoryNavigation(self: *Shell, direction: HistoryDirection) !void {
    const h = self.history orelse return;

    switch (direction) {
        .up => {
            // Save current command if we're starting history navigation
            if (self.history_index == -1) {
                self.history_index = @intCast(h.entries.items.len);
                // Save prefix for prefix-based search
                self.history_search_prefix_len = self.edit_buf.len;
            }

            // Move up in history with optional prefix filtering
            if (self.history_index > 0) {
                if (self.history_search_prefix_len > 0) {
                    // Prefix search - find previous matching entry
                    const prefix = self.edit_buf.text[0..self.history_search_prefix_len];
                    var idx = self.history_index - 1;
                    while (idx >= 0) : (idx -= 1) {
                        const entry = h.entries.items[@intCast(idx)];
                        const cmd = h.getCommand(entry);
                        if (cmd.len >= prefix.len and std.mem.eql(u8, cmd[0..prefix.len], prefix)) {
                            self.history_index = idx;
                            try self.loadHistoryEntry(h);
                            break;
                        }
                        if (idx == 0) break;
                    }
                } else {
                    // No prefix - simple navigation
                    self.history_index -= 1;
                    try self.loadHistoryEntry(h);
                }
            }
        },
        .down => {
            // Can't go down if not in history navigation
            if (self.history_index == -1) return;

            if (self.history_search_prefix_len > 0) {
                // Prefix search - find next matching entry
                const prefix = self.edit_buf.text[0..self.history_search_prefix_len];
                var idx = self.history_index + 1;
                const max_idx: i32 = @intCast(h.entries.items.len);
                while (idx < max_idx) : (idx += 1) {
                    const entry = h.entries.items[@intCast(idx)];
                    const cmd = h.getCommand(entry);
                    if (cmd.len >= prefix.len and std.mem.eql(u8, cmd[0..prefix.len], prefix)) {
                        self.history_index = idx;
                        try self.loadHistoryEntry(h);
                        break;
                    }
                } else {
                    // No more matches - restore prefix
                    self.history_index = -1;
                    self.edit_buf.len = @intCast(self.history_search_prefix_len);
                    self.edit_buf.cursor = @intCast(self.history_search_prefix_len);
                    self.history_search_prefix_len = 0;
                }
            } else {
                self.history_index += 1;

                // Reached the end - clear command (back to empty current line)
                if (self.history_index >= @as(i32, @intCast(h.entries.items.len))) {
                    self.history_index = -1;
                    self.clearCommand();
                } else {
                    try self.loadHistoryEntry(h);
                }
            }
        },
    }

    // Redraw the line with new content
    try self.renderLine();
}

fn loadHistoryEntry(self: *Shell, h: *hist.History) !void {
    const entry = h.entries.items[@intCast(self.history_index)];
    const history_cmd = h.getCommand(entry);

    // Force clear all owned rows before setting new content
    // This prevents stale wrapped lines when switching from long → short command
    if (self.term_view.term.rows_owned > 1) {
        const writer = self.stdout();
        // Move to start of our region
        if (self.term_view.term.row > 0) {
            writer.print("\x1b[{d}A", .{self.term_view.term.row}) catch {};
        }
        writer.writeAll("\r\x1b[J") catch {}; // clear from here to end of screen
        writer.flush() catch {}; // flush erase before stderr redraw
        self.term_view.term.row = 0;
        self.term_view.term.col = 0;
        self.term_view.last_hash = 0; // force full redraw
    }

    self.edit_buf.set(history_cmd);
}

fn loadKeybindings(self: *Shell) void {
    var path_buf: [512]u8 = undefined;
    const home = compat.getEnvVarOwned(self.allocator, "HOME") catch return;
    defer self.allocator.free(home);
    const path = std.fmt.bufPrint(&path_buf, "{s}/.zish/keybindings.json", .{home}) catch return;
    self.keybindings = input_mod.KeyBindings.loadFromFile(path);
}

fn loadConfig(self: *Shell) !void {
    if (self.rcfile) |explicit| {
        self.exec_depth += 1;
        defer self.exec_depth -= 1;
        _ = builtins.sourceFile(self, explicit) catch {};
        eval.cleanupProcessSubst(self);
        self.stdout().flush() catch {};
        return;
    }
    // get home directory
    const home = compat.getEnvVarOwned(self.allocator, "HOME") catch return;
    defer self.allocator.free(home);

    // construct ~/.pzishrc path, falling back to ~/.zishrc for compatibility
    const pzishrc_path = try std.fmt.allocPrint(self.allocator, "{s}/.pzishrc", .{home});
    defer self.allocator.free(pzishrc_path);
    const zishrc_path = try std.fmt.allocPrint(self.allocator, "{s}/.zishrc", .{home});
    defer self.allocator.free(zishrc_path);

    const config_path = if (std.Io.Dir.cwd().access(compat.io(), pzishrc_path, .{}))
        pzishrc_path
    else |_| blk: {
        std.Io.Dir.cwd().access(compat.io(), zishrc_path, .{}) catch return;
        break :blk zishrc_path;
    };

    // Sourcing the rc file is startup, not a command anyone ran. Load the file
    // by literal path (never interpolate $HOME into a command string — that
    // allowed command injection via metacharacters in HOME, #142). Depth 1
    // keeps it out of the session trace.
    self.exec_depth += 1;
    defer self.exec_depth -= 1;

    _ = builtins.sourceFile(self, config_path) catch {};
    eval.cleanupProcessSubst(self);
    // Flush buffered builtin output (e.g. echo/printf in ~/.pzishrc) while
    // the terminal is still in cooked mode, before run() enables raw mode
    // and draws the first prompt to stderr.
    self.stdout().flush() catch {};
}

pub fn executeCommand(self: *Shell, command: []const u8) !u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    if (trimmed.len == 0) return 0;

    // Session trace. Only the outermost call is recorded: this function
    // recurses for command substitution and PROMPT_COMMAND, and a harness
    // wants the command that was run, not its internals.
    const outermost = self.exec_depth == 0;
    const tracing = trace.enabled() and outermost;
    const trace_start: i64 = if (tracing) compat.milliTimestamp() else 0;
    const trace_mono: i64 = if (tracing) compat.monotonicMs() else 0;
    self.exec_depth += 1;
    defer self.exec_depth -= 1;

    // Delete any heredoc temp files this call materialises once it returns. The
    // mark makes nested executeCommand calls (command substitution,
    // PROMPT_COMMAND) clean up only their own files, not an outer call's.
    const hd_mark = self.heredoc_temps.items.len;
    defer heredoc.cleanupTemps(self.allocator, &self.heredoc_temps, hd_mark);
    // Process substitutions live until the OUTERMOST command finishes; closing
    // them in nested function-body evaluateCommand calls broke `f <(cmd)` (#172).
    defer if (outermost) eval.cleanupProcessSubst(self);

    // Preprocess heredoc: convert << DELIM ... DELIM to file redirect
    // Even an unterminated heredoc must feed its body to the redirect instead
    // of letting the parser execute body lines as shell commands (#219).
    // Use the untrimmed input so an unterminated heredoc keeps its final
    // body newline (bash), then let the parser handle the rewritten command.
    const processed = if (try heredoc.findHeader(self.allocator, command)) |hdr|
        heredoc.preprocess(self.allocator, &self.heredoc_temps, command, hdr) catch trimmed
    else
        trimmed;
    defer if (processed.ptr != trimmed.ptr) self.allocator.free(processed);

    const exit_code = try self.executeCommandInternal(processed);
    self.last_exit_code = exit_code;
    self.syncWinsizeVars();

    if (tracing) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = compat.posix.getcwd(&cwd_buf) catch "";
        trace.record(self.allocator, trimmed, cwd, exit_code, trace_start, compat.monotonicMs() - trace_mono);
    }

    return exit_code;
}

/// Reap finished background jobs and print their "[N]+ Done ..." notices,
/// matching bash's behavior of checking job status right before a fresh
/// prompt. There is no SIGCHLD handler — the core is single-threaded and a
/// handler would add reentrancy hazards — so this synchronous poll at prompt
/// time is the only place background children get reaped and their
/// completion reported; without it they stay unreaped until `jobs`/`wait`
/// happens to run. Only called from the interactive prompt loop in run() and
/// right after a command finishes, never mid-line-edit, and never from
/// `pzish -c` (which never reaches run()).
pub fn notifyBackgroundJobs(self: *Shell) void {
    self.job_table.updateJobStatuses();

    const pending = self.job_table.getPendingNotifications() catch return;
    defer self.allocator.free(pending);

    for (pending) |notif| {
        defer self.allocator.free(notif.command);

        const marker: u8 = if (self.job_table.current_job == notif.job_id)
            '+'
        else if (self.job_table.previous_job == notif.job_id)
            '-'
        else
            ' ';

        const line = switch (notif.state) {
            .done => if (notif.signaled)
                std.fmt.allocPrint(self.allocator, "[{d}]{c}  {s}              {s}\n", .{
                    notif.job_id,                                           marker,
                    if (notif.term_signal == 9) "Killed" else "Terminated", notif.command,
                }) catch continue
            else if (notif.exit_status == 0)
                std.fmt.allocPrint(self.allocator, "[{d}]{c}  Done                    {s}\n", .{
                    notif.job_id, marker, notif.command,
                }) catch continue
            else
                std.fmt.allocPrint(self.allocator, "[{d}]{c}  Exit {d}                  {s}\n", .{
                    notif.job_id, marker, notif.exit_status, notif.command,
                }) catch continue,
            .stopped => std.fmt.allocPrint(self.allocator, "[{d}]{c}  Stopped                 {s}\n", .{
                notif.job_id, marker, notif.command,
            }) catch continue,
            .running => continue,
        };
        defer self.allocator.free(line);
        // Through the shell's stderr writer (flushes pending stdout first) so the
        // notice lands cleanly before the next prompt, consistent with builtin
        // diagnostics.
        self.diagnostics().writeAll(line) catch {};
    }

    self.job_table.cleanupDoneJobs();
}

/// Run $PROMPT_COMMAND (if set) just before displaying an interactive prompt,
/// matching bash. $? is preserved across its execution.
pub fn runPromptCommand(self: *Shell) void {
    const pc = self.variables.get("PROMPT_COMMAND") orelse (posix.getenv("PROMPT_COMMAND") orelse return);
    if (pc.len == 0) return;
    // guard against re-entrancy (a PROMPT_COMMAND that itself triggers a prompt)
    if (self.in_prompt_command) return;
    self.in_prompt_command = true;
    defer self.in_prompt_command = false;
    // dupe: executing the command can mutate `variables` and reallocate the
    // hashmap, invalidating the pc slice.
    const cmd = self.allocator.dupe(u8, pc) catch return;
    const saved = self.last_exit_code;
    _ = self.executeCommand(cmd) catch {};
    self.allocator.free(cmd);
    self.last_exit_code = saved;
    // Flush its output so it lands before the prompt (drawn to stderr), matching
    // bash where PROMPT_COMMAND output precedes the prompt line.
    self.stdout().flush() catch {};
}

/// Execute a trap handler for a signal
pub fn executeTrap(self: *Shell, sig: TrapTable.Signal) void {
    if (self.in_trap) return; // bash does not nest traps
    if (self.traps.get(sig)) |cmd| {
        if (cmd.len == 0) return; // empty string = ignore
        // Own the handler: executing it can run `trap` and free the old one.
        const owned = self.allocator.dupe(u8, cmd) catch return;
        defer self.allocator.free(owned);
        self.in_trap = true;
        defer self.in_trap = false;
        _ = self.executeCommand(owned) catch {};
    }
}

/// Deliver any signal recorded by the async-signal-safe handler at a safe point.
pub fn consumePendingTrap(self: *Shell) void {
    for (&pending_trap_mask, 0..) |*word, wi| {
        const bits = @atomicRmw(u32, word, .Xchg, 0, .monotonic);
        if (bits == 0) continue;
        for (0..32) |bit| {
            if ((bits & (@as(u32, 1) << @intCast(bit))) != 0) {
                const num = wi * 32 + bit;
                if (std.enums.fromInt(TrapTable.Signal, num)) |sig| self.executeTrap(sig);
            }
        }
    }
}

/// Run EXIT trap (call before shell exits)
pub fn runExitTrap(self: *Shell) void {
    if (self.exit_trap_ran) return;
    self.exit_trap_ran = true;
    // An EXIT trap sees the shell's exit status in `$?` (#172).
    if (self.exit_code != 0) self.last_exit_code = self.exit_code;
    self.executeTrap(TrapTable.Signal.EXIT);
}

/// Remove every piece of shell state for `name` (scalar, array and all
/// attributes). Used by `local` to isolate a shadowed variable (#232).
pub fn clearVarState(self: *Shell, name: []const u8) void {
    if (self.variables.fetchRemove(name)) |kv| {
        self.allocator.free(kv.key);
        self.allocator.free(kv.value);
    }
    if (self.arrays.fetchRemove(name)) |kv| {
        self.allocator.free(kv.key);
        var arr = kv.value;
        arr.deinit();
    }
    if (self.var_attrs.fetchRemove(name)) |kv| self.allocator.free(kv.key);
    if (self.exported.fetchRemove(name)) |kv| self.allocator.free(kv.key);
    if (self.readonly_names.fetchRemove(name)) |kv| self.allocator.free(kv.key);
    if (self.unset_names.fetchRemove(name)) |kv| self.allocator.free(kv.key);
}

/// Record that `name` was explicitly unset so inherited environ cannot resurrect it.
pub fn markUnset(self: *Shell, name: []const u8) !void {
    if (self.unset_names.contains(name)) return;
    const key = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(key);
    try self.unset_names.put(key, {});
}

/// Forget an unset mark once the variable is assigned again.
pub fn clearUnset(self: *Shell, name: []const u8) void {
    if (self.unset_names.fetchRemove(name)) |kv| self.allocator.free(kv.key);
}

/// Point every managed container at `allocator` after a fork (the child must
/// allocate/free through its arena, never the parent's allocator) (#274).
pub fn rebaseAllocators(self: *Shell, allocator: std.mem.Allocator) void {
    self.allocator = allocator;
    self.aliases.allocator = allocator;
    self.alias_lines.allocator = allocator;
    self.unset_names.allocator = allocator;
    self.variables.allocator = allocator;
    self.exported.allocator = allocator;
    self.arrays.allocator = allocator;
    self.functions.allocator = allocator;
    self.readonly_names.allocator = allocator;
    self.var_attrs.allocator = allocator;
    self.path_cache.allocator = allocator;
    var arr_it = self.arrays.iterator();
    while (arr_it.next()) |entry| entry.value_ptr.alloc = allocator;
    if (self.traps.allocator != null) self.traps.allocator = allocator;
    self.job_table.allocator = allocator;
}

/// Reset every inherited trap in a forked child (subshells do not inherit
/// parent trap handlers, apart from ignored signals) (#172).
pub fn clearTraps(self: *Shell) void {
    // Forked child: inherited handler strings belong to the parent's heap copy;
    // drop the pointers without freeing them through the child's arena (#274).
    @memset(&self.traps.handlers, null);
    self.traps.allocator = self.allocator;
}

/// Apply declare attributes (-i integer, -l lower, -u upper) to a value,
/// returning an owned buffer.
pub fn applyVarAttrs(self: *Shell, name: []const u8, value: []const u8) ![]u8 {
    const attrs = self.var_attrs.get(name) orelse return self.allocator.dupe(u8, value);
    if (attrs.integer) {
        const n = arith.evaluateArithSource(self, value) catch 0;
        var buf: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch return self.allocator.dupe(u8, "0");
        return self.allocator.dupe(u8, s);
    }
    if (attrs.lower or attrs.upper) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try unicode_case.appendMapped(self.allocator, &out, value, if (attrs.upper) .upper else .lower);
        return out.toOwnedSlice(self.allocator);
    }
    return self.allocator.dupe(u8, value);
}

/// Record declare attributes for `name`.
pub fn setVarAttrs(self: *Shell, name: []const u8, attrs: VarAttrs) !void {
    if (self.var_attrs.getPtr(name)) |ptr| {
        ptr.* = attrs;
        return;
    }
    const key = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(key);
    try self.var_attrs.put(key, attrs);
}

/// Request break/continue through at most `n` enclosing loops. Outside any
/// loop, bash prints a diagnostic and continues with status 0.
/// Signal break/continue as dedicated errors rather than exit statuses 254/253,
/// so `(exit 254)` inside a loop cannot be mistaken for loop control (#170).
pub fn requestLoopControl(self: *Shell, comptime kind: enum { break_loop, continue_loop }, n: u32) anyerror!u8 {
    if (self.loop_depth == 0) {
        const word = if (kind == .break_loop) "break" else "continue";
        self.diagnostics().print("pzish: {s}: only meaningful in a `for', `while', or `until' loop\n", .{word}) catch {};
        return 0;
    }
    const depth: u32 = @intCast(@min(self.loop_depth, std.math.maxInt(u32)));
    const level: u32 = @min(if (n == 0) 1 else n, depth);
    if (kind == .break_loop) {
        self.loop_break = level;
        return error.LoopBreak;
    }
    self.loop_continue = level;
    return error.LoopContinue;
}

/// Record the source line where an alias was defined (for parse-time visibility).
pub fn recordAliasLine(self: *Shell, name: []const u8, line: u32) void {
    const origin = AliasOrigin{ .seq = self.current_cmd_seq, .line = line };
    if (self.alias_lines.getPtr(name)) |ptr| {
        ptr.* = origin;
        return;
    }
    const key = self.allocator.dupe(u8, name) catch return;
    self.alias_lines.put(key, origin) catch self.allocator.free(key);
}

pub fn removeAliasLine(self: *Shell, name: []const u8) void {
    if (self.alias_lines.fetchRemove(name)) |kv| self.allocator.free(kv.key);
}

/// Enter/leave an errexit-exempt context (condition of &&/||/if/while/!/negate).
pub fn suppressErrexit(self: *Shell) void {
    self.errexit_suppressed += 1;
}
pub fn unsuppressErrexit(self: *Shell) void {
    if (self.errexit_suppressed > 0) self.errexit_suppressed -= 1;
}

/// True when `name` was marked readonly by `readonly`.
pub fn isReadonly(self: *const Shell, name: []const u8) bool {
    return self.readonly_names.contains(name);
}

/// Mark a variable readonly; returns false if it was already marked.
pub fn markReadonly(self: *Shell, name: []const u8) !bool {
    if (self.readonly_names.contains(name)) return false;
    const key = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(key);
    try self.readonly_names.put(key, {});
    return true;
}

// ============ Array operations ============

/// Sparse array storage. A null slot marks an unset element (holes), so
/// `${#a[@]}` / `${a[@]}` skip it while later indices stay addressable.
pub const Array = struct {
    alloc: std.mem.Allocator,
    slots: std.ArrayListUnmanaged(?[]const u8) = .empty,
    cache: std.ArrayListUnmanaged([]const u8) = .empty,
    dirty: bool = true,

    pub fn deinit(self: *Array) void {
        for (self.slots.items) |slot| if (slot) |v| self.alloc.free(v);
        self.slots.deinit(self.alloc);
        self.cache.deinit(self.alloc);
    }

    pub fn count(self: *const Array) usize {
        var n: usize = 0;
        for (self.slots.items) |slot| {
            if (slot != null) n += 1;
        }
        return n;
    }

    pub fn rebuildCache(self: *Array) !void {
        if (!self.dirty) return;
        self.cache.clearRetainingCapacity();
        for (self.slots.items) |slot| {
            if (slot) |v| try self.cache.append(self.alloc, v);
        }
        self.dirty = false;
    }

    pub fn put(self: *Array, index: usize, value: []const u8) !void {
        const copy = try self.alloc.dupe(u8, value);
        errdefer self.alloc.free(copy);
        while (self.slots.items.len <= index) {
            try self.slots.append(self.alloc, null);
        }
        if (self.slots.items[index]) |old| self.alloc.free(old);
        self.slots.items[index] = copy;
        self.dirty = true;
    }

    pub fn remove(self: *Array, index: usize) void {
        if (index >= self.slots.items.len) return;
        if (self.slots.items[index]) |old| {
            self.alloc.free(old);
            self.slots.items[index] = null;
            self.dirty = true;
        }
    }
};

/// Set array variable (replaces existing)
pub fn setArray(self: *Shell, name: []const u8, values: []const []const u8) !void {
    // remove existing array if present
    if (self.arrays.fetchRemove(name)) |old| {
        self.allocator.free(old.key);
        var arr_copy = old.value;
        arr_copy.deinit();
    }

    // also remove from scalar variables (array shadows scalar)
    if (self.variables.fetchRemove(name)) |old| {
        self.allocator.free(old.key);
        self.allocator.free(old.value);
    }

    const name_copy = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(name_copy);

    var arr = Array{ .alloc = self.allocator };
    errdefer arr.deinit();
    for (values) |val| try arr.put(arr.slots.items.len, val);

    try self.arrays.put(name_copy, arr);
}

/// Get array element by index
pub fn getArrayElement(self: *Shell, name: []const u8, index: usize) ?[]const u8 {
    if (self.arrays.get(name)) |arr| {
        if (index < arr.slots.items.len) return arr.slots.items[index];
    }
    return null;
}

/// Get all set array elements (for ${arr[@]} or ${arr[*]})
pub fn getArrayAll(self: *Shell, name: []const u8) ?[]const []const u8 {
    const arr = self.arrays.getPtr(name) orelse return null;
    arr.rebuildCache() catch return null;
    return arr.cache.items;
}

/// Get array length (number of set elements, for ${#arr[@]})
pub fn getArrayLen(self: *Shell, name: []const u8) ?usize {
    if (self.arrays.get(name)) |arr| return arr.count();
    return null;
}

/// Highest set subscript + 1 (for negative subscript resolution).
pub fn arrayHighIndex(self: *const Shell, name: []const u8) ?usize {
    return if (self.arrays.get(name)) |arr| arr.slots.items.len else null;
}

/// Indices of set elements in ascending order (for `${!arr[@]}`).
pub fn arrayIndices(self: *const Shell, name: []const u8, out: *std.ArrayListUnmanaged(usize)) !void {
    const arr = self.arrays.get(name) orelse return;
    for (arr.slots.items, 0..) |slot, idx| {
        if (slot != null) try out.append(self.allocator, idx);
    }
}

/// Upper bound on dense array materialization; larger subscripts are rejected
/// rather than hanging/OOMing on a sparse index like `a[1000000000000]=x`.
pub const MAX_ARRAY_INDEX: usize = 1_000_000;

/// Resolve a possibly-negative array subscript against the current array
/// bounds, returning null for an out-of-range/invalid index (#281).
pub fn resolveArraySubscript(self: *const Shell, name: []const u8, idx: i64) ?usize {
    if (idx < 0) {
        const len = self.arrayHighIndex(name) orelse return null;
        const mag: u128 = @intCast(-@as(i128, idx));
        if (mag > len) return null;
        return len - @as(usize, @intCast(mag));
    }
    const pos = std.math.cast(usize, idx) orelse return null;
    if (pos > MAX_ARRAY_INDEX) return null;
    return pos;
}

/// Set single array element
pub fn setArrayElement(self: *Shell, name: []const u8, index: usize, value: []const u8) !void {
    if (index > MAX_ARRAY_INDEX) {
        self.diagnostics().print("pzish: {s}: bad array subscript\n", .{name}) catch {};
        return;
    }
    if (self.arrays.getPtr(name)) |arr| {
        try arr.put(index, value);
        return;
    }
    const name_copy = try self.allocator.dupe(u8, name);
    errdefer self.allocator.free(name_copy);
    // A scalar becomes element 0 when promoted to an array (#238).
    var scalar_value: ?[]const u8 = null;
    if (self.variables.fetchRemove(name)) |kv| {
        self.allocator.free(kv.key);
        scalar_value = kv.value;
    }
    errdefer if (scalar_value) |v| self.allocator.free(v);
    var arr = Array{ .alloc = self.allocator };
    errdefer arr.deinit();
    if (scalar_value) |v| {
        if (index != 0) try arr.put(0, v);
        self.allocator.free(v);
        scalar_value = null;
    }
    try arr.put(index, value);
    try self.arrays.put(name_copy, arr);
}

/// Remove a single array element (hole), matching `unset 'a[i]'`.
pub fn unsetArrayElement(self: *Shell, name: []const u8, index: usize) void {
    if (self.arrays.getPtr(name)) |arr| arr.remove(index);
}

/// Append to array (for arr+=(values))
pub fn appendArray(self: *Shell, name: []const u8, values: []const []const u8) !void {
    if (self.arrays.getPtr(name) == null) {
        // A scalar is element 0 when promoted by `a+=(...)` (#238).
        if (self.variables.get(name)) |scalar| {
            const copy = try self.allocator.dupe(u8, scalar);
            defer self.allocator.free(copy);
            try self.setArrayElement(name, 0, copy);
        } else {
            // Unset variable: `a+=(...)` creates the array (#272).
            try self.setArray(name, values);
            return;
        }
    }
    const arr_ptr = self.arrays.getPtr(name).?;
    for (values) |val| {
        try arr_ptr.put(arr_ptr.slots.items.len, val);
    }
}

/// Result of variable expansion - either borrowed (no alloc) or owned (needs free)
pub const ExpandResult = struct {
    slice: []const u8,
    owned: bool,

    pub fn deinit(self: ExpandResult, allocator: std.mem.Allocator) void {
        if (self.owned) {
            allocator.free(self.slice);
        }
    }
};

// Expansion character lookup table
const expansion_char_table: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    table['$'] = true;
    table['`'] = true;
    // Escaped-literal sentinels (from the lexer) must not take the no-op fast path;
    // they need converting back to '$' / '`' during expansion.
    table[lexer.LIT_DOLLAR] = true;
    table[lexer.LIT_BACKTICK] = true;
    table[lexer.QUOTE_BEGIN] = true;
    table[lexer.QUOTE_END] = true;
    table[lexer.LIT_CTRL] = true;
    break :blk table;
};

/// Any byte that requires expansion: '$', '`', or a lexer sentinel (0x01..0x05).
/// Scanned 16 bytes at a time with portable @Vector lowering to SSE2/NEON (#290).
fn hasExpansionByte(input: []const u8) bool {
    const V = @Vector(16, u8);
    const one: V = @splat(lexer.LIT_DOLLAR);
    const span: V = @splat(5);
    const dollar: V = @splat('$');
    const backtick: V = @splat('`');
    var i: usize = 0;
    while (i + 16 <= input.len) : (i += 16) {
        const chunk: V = input[i..][0..16].*;
        const sentinel = (chunk -% one) < span;
        const hit = sentinel | (chunk == dollar) | (chunk == backtick);
        if (@reduce(.Or, hit)) return true;
    }
    while (i < input.len) : (i += 1) {
        if (expansion_char_table[input[i]]) return true;
    }
    return false;
}

/// Expand variables without allocation when possible
fn expandVars(self: *Shell, input: []const u8, tilde: bool, quoted: bool) !ExpandResult {
    if (tilde and input.len > 0 and input[0] == '~') {
        // Tilde needs expansion.
    } else {
        if (!hasExpansionByte(input)) return .{ .slice = input, .owned = false };
    }
    const expanded = try expand.allocOpt(self, input, tilde, quoted);
    return .{ .slice = expanded, .owned = true };
}

/// Dynamic bash special variables, evaluated on lookup (#183).
/// Returns a slice into `self.special_buf`, valid until the next lookup.
pub fn dynamicSpecial(self: *Shell, key: []const u8) ?[]const u8 {
    const Special = enum {
        RANDOM,
        SECONDS,
        LINENO,
        BASHPID,
        PPID,
        UID,
        EUID,
        SHLVL,
        EPOCHSECONDS,
    };
    const special = std.meta.stringToEnum(Special, key) orelse return null;
    return switch (special) {
        .RANDOM => blk: {
            var rnd: [2]u8 = undefined;
            compat.posix.randomBytes(&rnd);
            break :blk std.fmt.bufPrint(&self.special_buf, "{d}", .{@as(u16, @bitCast(rnd)) % 32768}) catch null;
        },
        .SECONDS => blk: {
            const elapsed = @max(0, compat.timestamp() - self.start_time);
            break :blk std.fmt.bufPrint(&self.special_buf, "{d}", .{elapsed}) catch null;
        },
        .LINENO => std.fmt.bufPrint(&self.special_buf, "{d}", .{@max(1, self.current_cmd_line)}) catch null,
        .BASHPID => std.fmt.bufPrint(&self.special_buf, "{d}", .{posix.getpid()}) catch null,
        .PPID => std.fmt.bufPrint(&self.special_buf, "{d}", .{posix.getppid()}) catch null,
        .UID => std.fmt.bufPrint(&self.special_buf, "{d}", .{posix.getuid()}) catch null,
        .EUID => std.fmt.bufPrint(&self.special_buf, "{d}", .{posix.geteuid()}) catch null,
        .SHLVL => blk: {
            const parent = std.fmt.parseInt(u32, posix.getenv("SHLVL") orelse "0", 10) catch 0;
            break :blk std.fmt.bufPrint(&self.special_buf, "{d}", .{parent + 1}) catch null;
        },
        .EPOCHSECONDS => std.fmt.bufPrint(&self.special_buf, "{d}", .{@max(0, compat.timestamp())}) catch null,
    };
}

pub fn expandVariablesZ(self: *Shell, input: []const u8) !ExpandResult {
    return self.expandVars(input, true, false);
}

/// Like expandVariablesZ but never performs tilde expansion and treats single
/// quotes literally (for content inside double quotes, where bash leaves '~'
/// and `'` literal).
pub fn expandVariablesNoTildeZ(self: *Shell, input: []const u8) !ExpandResult {
    return self.expandVars(input, false, true);
}

pub fn expandVariables(self: *Shell, input: []const u8) ![]const u8 {
    const r = try self.expandVars(input, true, false);
    if (r.owned) return r.slice;
    return try self.allocator.dupe(u8, r.slice);
}

pub fn evaluateArithmetic(self: *Shell, expr: []const u8) arith.SourceError!i64 {
    return arith.evaluateArithmetic(self, expr);
}

pub fn executeCommandInternal(self: *Shell, command: []const u8) !u8 {
    // Diagnostics go to stderr: `x=$(eval 'bad(')` must not capture them.
    // Bash exits 2 on syntax/parse errors (including inside eval).
    var cmd_parser = parser.Parser.init(command, self.allocator) catch |err| {
        try self.diagnostics().print("pzish: parse error: {}\n", .{err});
        return 2;
    };
    defer cmd_parser.deinit();

    const ast_root = cmd_parser.parse() catch |err| {
        try self.diagnostics().print("pzish: parse error: {}\n", .{err});
        return 2;
    };
    self.current_cmd_seq +%= 1;
    self.current_cmd_line = 0; // aliases from prior invocations are visible

    return eval.evaluateAst(self, ast_root) catch |err| {
        // Flush pending stdout before a fatal error exits the shell (#234).
        self.stdout().flush() catch {};
        return switch (err) {
            error.GlobNoMatch, error.ReadonlyVariable => 1,
            error.InvalidLoopCount, error.LoopBreak, error.LoopContinue => 1,
            error.InvalidLoopArg => 2,
            error.InvalidSubscript => 1,
            error.ErrExit => self.exit_code,
            error.ShellExit => self.exit_code,
            else => err,
        };
    };
}
