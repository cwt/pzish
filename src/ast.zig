// ast.zig - immutable AST with arena allocation

const std = @import("std");

// immutable node types
pub const NodeType = enum {
    command,
    pipeline,
    logical_and, // &&
    logical_or, // ||
    negate, // ! pipeline
    timed, // `time` pipeline prefix
    list,
    subshell,
    background, // &
    if_statement,
    while_loop,
    until_loop,
    for_loop,
    c_for_loop, // C-style: for ((init; cond; update)) — value = header, child[0] = body
    select_loop, // select name in words; do body; done — [variable, word1..wordN, body]
    arith_command, // (( expr )) — value = expression text
    case_statement,
    case_item, // pattern) body;;
    function_def,
    assignment,
    redirect, // >, >>, <, 2>, 2>>, 2>&1, >&2, &>, &>>
    test_expression, // [[ ... ]]
    word,
    double_quoted, // double-quoted string: expand vars/cmds but no word splitting or glob
    string,
};

// immutable ast node - no cleanup needed, arena handles lifetime
pub const AstNode = struct {
    node_type: NodeType,
    value: []const u8, // slice into arena memory
    children: []const *const AstNode, // const pointers to const data
    line: u32,
    column: u32,

    // const empty node for safe defaults
    pub const empty = AstNode{
        .node_type = .word,
        .value = "",
        .children = &[_]*const AstNode{},
        .line = 0,
        .column = 0,
    };

    // Deep clone AST node into a different allocator (for persistent storage).
    // Iterative so a deep &&/redirect chain cannot overflow the call stack (#287).
    pub fn clone(self: *const AstNode, allocator: std.mem.Allocator) !*AstNode {
        const Pair = struct { src: *const AstNode, dst: *AstNode };
        const root = try allocator.create(AstNode);
        const root_value = allocator.dupe(u8, self.value) catch |err| {
            allocator.destroy(root);
            return err;
        };
        const root_children = allocator.alloc(*const AstNode, self.children.len) catch |err| {
            allocator.free(root_value);
            allocator.destroy(root);
            return err;
        };
        root.* = .{
            .node_type = self.node_type,
            .value = root_value,
            .children = root_children,
            .line = self.line,
            .column = self.column,
        };

        var created: std.ArrayListUnmanaged(*AstNode) = .empty;
        defer created.deinit(allocator);
        var stack: std.ArrayListUnmanaged(Pair) = .empty;
        defer stack.deinit(allocator);
        created.append(allocator, root) catch {
            allocator.free(root_children);
            allocator.free(root_value);
            allocator.destroy(root);
            return error.OutOfMemory;
        };
        errdefer for (created.items) |n| {
            allocator.free(n.children);
            allocator.free(n.value);
            allocator.destroy(n);
        };
        stack.append(allocator, .{ .src = self, .dst = root }) catch return error.OutOfMemory;

        while (stack.pop()) |pair| {
            for (pair.src.children, 0..) |src_child, i| {
                const child = try allocator.create(AstNode);
                const val = try allocator.dupe(u8, src_child.value);
                const kids = allocator.alloc(*const AstNode, src_child.children.len) catch {
                    allocator.free(val);
                    allocator.destroy(child);
                    return error.OutOfMemory;
                };
                child.* = .{
                    .node_type = src_child.node_type,
                    .value = val,
                    .children = kids,
                    .line = src_child.line,
                    .column = src_child.column,
                };
                created.append(allocator, child) catch {
                    allocator.free(kids);
                    allocator.free(val);
                    allocator.destroy(child);
                    return error.OutOfMemory;
                };
                @constCast(pair.dst.children)[i] = child;
                stack.append(allocator, .{ .src = src_child, .dst = child }) catch return error.OutOfMemory;
            }
        }
        // Buffers are now owned by the shared `created` cleanup only on error;
        // success cancels all errdefers below.
        return root;
    }

    // Free a cloned AST node and all its children without recursion (#287).
    pub fn destroy(self: *const AstNode, allocator: std.mem.Allocator) void {
        var stack: std.ArrayListUnmanaged(*const AstNode) = .empty;
        defer stack.deinit(allocator);
        stack.append(allocator, self) catch {
            destroyRecursive(self, allocator);
            return;
        };
        while (stack.pop()) |n| {
            for (n.children) |child| stack.append(allocator, child) catch {
                destroyRecursive(child, allocator);
            };
            allocator.free(n.children);
            allocator.free(n.value);
            allocator.destroy(@constCast(n));
        }
    }

    fn destroyRecursive(self: *const AstNode, allocator: std.mem.Allocator) void {
        for (self.children) |child| destroyRecursive(child, allocator);
        allocator.free(self.children);
        allocator.free(self.value);
        allocator.destroy(@constCast(self));
    }
};

// typestate-based ast builder with security guarantees
pub const AstBuilder = struct {
    arena: std.heap.ArenaAllocator,
    node_count: u32, // prevent ast explosion
    /// Ceiling on nodes for one parse. Derived from the input length by the
    /// parser rather than fixed: the parse's own text is what bounds the work,
    /// and a constant here rejected ordinary programs (a 401-line script died
    /// with `TooManyCommands`, then `AstTooComplex`, long before any real
    /// adversarial input).
    max_nodes: usize,

    const Self = @This();

    pub fn init(parent_allocator: std.mem.Allocator, max_nodes: usize) Self {
        return Self{
            .arena = std.heap.ArenaAllocator.init(parent_allocator),
            .node_count = 0,
            .max_nodes = max_nodes,
        };
    }

    pub fn deinit(self: *Self) void {
        // arena cleanup handles everything - no double-free possible
        self.arena.deinit();
    }

    pub fn createnode(
        self: *Self,
        node_type: NodeType,
        value: []const u8,
        children: []const *const AstNode,
        line: u32,
        column: u32,
    ) !*const AstNode {
        // prevent ast explosion attacks
        if (self.node_count >= self.max_nodes) {
            return error.AstTooComplex;
        }

        const allocator = self.arena.allocator();

        const node = try allocator.create(AstNode);
        node.* = AstNode{
            .node_type = node_type,
            .value = try allocator.dupe(u8, value), // copy into arena
            .children = try allocator.dupe(*const AstNode, children), // copy array
            .line = line,
            .column = column,
        };

        self.node_count += 1;
        return node;
    }

    pub fn createword(self: *Self, value: []const u8, line: u32, column: u32) !*const AstNode {
        // TODO: add validation if needed
        return self.createnode(.word, value, &[_]*const AstNode{}, line, column);
    }

    pub fn createdoublequoted(self: *Self, value: []const u8, line: u32, column: u32) !*const AstNode {
        return self.createnode(.double_quoted, value, &[_]*const AstNode{}, line, column);
    }

    pub fn createstring(self: *Self, value: []const u8, line: u32, column: u32) !*const AstNode {
        return self.createnode(.string, value, &[_]*const AstNode{}, line, column);
    }

    pub fn createcommand(self: *Self, words: []const *const AstNode, line: u32, column: u32) !*const AstNode {
        if (words.len == 0) return error.EmptyCommand;
        return self.createnode(.command, "", words, line, column);
    }

    pub fn createassignment(self: *Self, name: []const u8, value: []const u8, line: u32, column: u32) !*const AstNode {
        // Create variable name and value nodes
        const name_node = try self.createword(name, line, column);
        const value_node = try self.createstring(value, line, column);

        const children = [_]*const AstNode{ name_node, value_node };
        return self.createnode(.assignment, "", &children, line, column);
    }

    pub fn createif(self: *Self, condition: *const AstNode, then_branch: *const AstNode, else_branch: ?*const AstNode, line: u32, column: u32) !*const AstNode {
        var children_buf: [3]*const AstNode = undefined;
        var child_count: usize = 2;

        children_buf[0] = condition;
        children_buf[1] = then_branch;

        if (else_branch) |else_node| {
            children_buf[2] = else_node;
            child_count = 3;
        }

        return self.createnode(.if_statement, "", children_buf[0..child_count], line, column);
    }

    pub fn createwhile(self: *Self, condition: *const AstNode, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{ condition, body };
        return self.createnode(.while_loop, "", &children, line, column);
    }

    pub fn createuntil(self: *Self, condition: *const AstNode, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{ condition, body };
        return self.createnode(.until_loop, "", &children, line, column);
    }

    pub fn createtimed(self: *Self, command: *const AstNode, posix: bool, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{command};
        return self.createnode(.timed, if (posix) "-p" else "", &children, line, column);
    }

    pub fn createnegate(self: *Self, command: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{command};
        return self.createnode(.negate, "!", &children, line, column);
    }

    pub fn createfor(self: *Self, variable: *const AstNode, values: []const *const AstNode, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const allocator = self.arena.allocator();

        // create children array: [variable, value1, value2, ..., body]
        var children = try allocator.alloc(*const AstNode, values.len + 2);
        children[0] = variable;
        @memcpy(children[1 .. values.len + 1], values);
        children[children.len - 1] = body;

        return self.createnode(.for_loop, "", children, line, column);
    }

    // select name in words; do body; done — same child layout as for_loop:
    // [variable, word1, ..., wordN, body]
    pub fn createselect(self: *Self, variable: *const AstNode, values: []const *const AstNode, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const allocator = self.arena.allocator();

        var children = try allocator.alloc(*const AstNode, values.len + 2);
        children[0] = variable;
        @memcpy(children[1 .. values.len + 1], values);
        children[children.len - 1] = body;

        return self.createnode(.select_loop, "", children, line, column);
    }

    // (( expr )) — value holds the arithmetic expression text.
    pub fn createarithcommand(self: *Self, expr: []const u8, line: u32, column: u32) !*const AstNode {
        return self.createnode(.arith_command, expr, &[_]*const AstNode{}, line, column);
    }

    // for ((init; cond; update)) — value holds the raw header, child[0] the body.
    pub fn createcfor(self: *Self, header: []const u8, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{body};
        return self.createnode(.c_for_loop, header, &children, line, column);
    }

    pub fn createpipeline(self: *Self, commands: []const *const AstNode, line: u32, column: u32) !*const AstNode {
        if (commands.len < 2) return error.InvalidPipeline;
        return self.createnode(.pipeline, "", commands, line, column);
    }

    pub fn createlogicaland(self: *Self, left: *const AstNode, right: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{ left, right };
        return self.createnode(.logical_and, "&&", &children, line, column);
    }

    pub fn createlogicalor(self: *Self, left: *const AstNode, right: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{ left, right };
        return self.createnode(.logical_or, "||", &children, line, column);
    }

    pub fn createbackground(self: *Self, command: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{command};
        return self.createnode(.background, "&", &children, line, column);
    }

    pub fn createredirect(self: *Self, command: *const AstNode, redirect_type: []const u8, target: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{ command, target };
        return self.createnode(.redirect, redirect_type, &children, line, column);
    }

    pub fn createlist(self: *Self, commands: []const *const AstNode, line: u32, column: u32) !*const AstNode {
        return self.createnode(.list, "", commands, line, column);
    }

    pub fn createfunctiondef(self: *Self, name: []const u8, body: *const AstNode, line: u32, column: u32) !*const AstNode {
        const children = [_]*const AstNode{body};
        return self.createnode(.function_def, name, &children, line, column);
    }

    // Iterative AST traversal with bounded stack: long `&&`/`||` and redirect
    // chains are ordinary scripts, not deep nesting (#241).
    pub fn traverse(root: *const AstNode, visitor: *const astvisitor, _: u8) !void {
        // Store one frame per *depth* level (with the next child index), so
        // wide nodes like a 20,000-command list do not exhaust the stack.
        // Grow onto the heap for long &&/|| chains instead of capping depth (#297).
        const Frame = struct { node: *const AstNode, next: usize = 0 };
        var stack_buf: [1024]Frame = undefined;
        var heap: ?[]Frame = null;
        defer if (heap) |h| std.heap.page_allocator.free(h);
        var stack: []Frame = stack_buf[0..];
        stack[0] = .{ .node = root };
        var len: usize = 1;
        while (len > 0) {
            const top = &stack[len - 1];
            if (top.next == 0) try visitor.visit(top.node);
            if (top.next < top.node.children.len) {
                const child = top.node.children[top.next];
                top.next += 1;
                if (len >= stack.len) {
                    const new_cap = stack.len * 2;
                    if (heap) |h| {
                        const grown = std.heap.page_allocator.realloc(h, new_cap) catch return error.OutOfMemory;
                        heap = grown;
                        stack = grown;
                    } else {
                        const grown = std.heap.page_allocator.alloc(Frame, new_cap) catch return error.OutOfMemory;
                        @memcpy(grown[0..len], stack[0..len]);
                        heap = grown;
                        stack = grown;
                    }
                }
                stack[len] = .{ .node = child };
                len += 1;
            } else {
                len -= 1;
            }
        }
    }
};

// visitor pattern for safe ast traversal
pub const astvisitor = struct {
    visit_fn: *const fn (node: *const AstNode) anyerror!void,

    pub fn visit(self: *const astvisitor, node: *const AstNode) !void {
        return self.visit_fn(node);
    }
};

// security-focused ast validation
pub fn validateast(root: *const AstNode) !void {
    const validator = astvisitor{
        .visit_fn = validatenode,
    };

    try AstBuilder.traverse(root, &validator, 0);
}

fn validatenode(node: *const AstNode) !void {
    // validate node structure
    switch (node.node_type) {
        .command => {
            if (node.children.len == 0) return error.EmptyCommand;
            // parse prefix assignment count from value field
            const n_prefix: usize = if (node.value.len > 0)
                std.fmt.parseInt(usize, node.value, 10) catch 0
            else
                0;
            // first non-prefix child must be a word (command name)
            if (n_prefix < node.children.len) {
                const cmd_child = node.children[n_prefix];
                if (cmd_child.node_type != .word and cmd_child.node_type != .double_quoted and cmd_child.node_type != .string) {
                    return error.InvalidCommandName;
                }
            }
        },
        .if_statement => {
            if (node.children.len < 2) return error.InvalidIf;
        },
        .while_loop, .until_loop => {
            if (node.children.len != 2) return error.InvalidLoop;
        },
        .for_loop => {
            // [variable, word0..wordN, body] — an EMPTY word list is valid
            // (`for x in; do ...; done` runs zero iterations in bash).
            if (node.children.len < 2) return error.InvalidFor;
        },
        .pipeline => {
            if (node.children.len < 2) return error.InvalidPipeline;
        },
        else => {},
    }

    // validate value content for security
    // TODO: add validation if needed
}

// compile-time security checks
comptime {
    if (@sizeOf(AstNode) > 64) {
        @compileError("ast node too large - potential memory exhaustion");
    }
}
