// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The Program Resume Protocol, OSC 7577: telling the terminal what command
//! would bring this program back, so that a terminal which restores its
//! windows after a restart can restore what was running in them too.
//!
//! A terminal that speaks it puts a random token in `OSC7577_TOKEN` for the
//! first process on each pty. A report names the owning pid, the wall-clock
//! time, the command as base64 elements, and optionally the directory, and is
//! signed with a SHA-256 over the report and the token:
//!
//!     ESC ] 7577 ; pid=P:time=T:argv=A,B,C:cwd=D:mac=HEX ESC \
//!
//! `clear=1` in place of `argv` withdraws it. There is no query and no reply:
//! the token being in the environment is the whole of the detection, and its
//! absence everywhere else -- over ssh, in a sandbox -- is what stops anything
//! but this user's own processes from registering a command.
//!
//! For `claude-wrap` the command is `claude --resume <session id>`. Only
//! Claude Code knows the session id, and it changes under `/clear` and
//! `/resume`, so a `SessionStart` hook reports it: the hook is this program
//! again, run as `claude-wrap --session-start-hook`, and it writes the id to a
//! FIFO the wrapper is polling. The token never reaches `claude` or the hook.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Where the terminal leaves the token.
pub const token_env = "OSC7577_TOKEN";

/// Where the wrapper tells the hook to write the session id.
pub const fifo_env = "CLAUDE_WRAP_RESUME_FIFO";

/// The first argument that makes `claude-wrap` the hook rather than the
/// wrapper.
pub const hook_flag = "--session-start-hook";

/// The command reported. A bare name, which the terminal looks up on the
/// PATH when it resumes: that finds the wrapper again, so the restored
/// session is bridged too, and it survives an upgrade that an absolute
/// store path would not.
pub const command = "claude";

/// The longest report every terminal must accept, counting the `ESC ]`, the
/// `7577;` and the terminator. A terminal may take more; nothing here needs
/// it to.
pub const max_report_len = 2048;

/// 22 to 64 characters of `[A-Za-z0-9_-]`. Anything else is not a token the
/// spec allows a terminal to issue, so it is treated as no token at all.
pub fn validToken(t: []const u8) bool {
    if (t.len < 22 or t.len > 64) return false;
    for (t) |c| if (!isTokenChar(c)) return false;
    return true;
}

/// Claude Code's session ids are UUIDs. This is laxer than that, but strict
/// enough that the id cannot carry a control character into the command the
/// terminal will one day run, or a flag in place of an argument.
pub fn validSessionId(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (s[0] == '-') return false;
    for (s) |c| if (!isTokenChar(c)) return false;
    return true;
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// What a report says.
pub const Action = union(enum) {
    /// Resume with this command, in this directory if one is given.
    run: struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
    },
    /// Forget the command for this pid.
    clear,
};

pub const Error = error{ InvalidArgument, TooLong } || Allocator.Error;

/// Append one complete, signed report to `out`.
///
/// A `cwd` that would push the report past `max_report_len` is dropped
/// rather than failing the report: without one the terminal falls back to the
/// owning process's own directory, which for the wrapper is the same place.
pub fn append(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    token: []const u8,
    pid: i64,
    time: i64,
    action: Action,
) Error!void {
    const mark = out.items.len;
    errdefer out.shrinkRetainingCapacity(mark);

    appendOnce(gpa, out, token, pid, time, action) catch |e| switch (e) {
        error.TooLong => switch (action) {
            .run => |r| if (r.cwd != null) {
                out.shrinkRetainingCapacity(mark);
                return appendOnce(gpa, out, token, pid, time, .{ .run = .{ .argv = r.argv } });
            } else return e,
            .clear => return e,
        },
        else => return e,
    };
}

fn appendOnce(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    token: []const u8,
    pid: i64,
    time: i64,
    action: Action,
) Error!void {
    if (!validToken(token) or pid <= 0 or time <= 0) return error.InvalidArgument;

    const start = out.items.len;
    try out.appendSlice(gpa, "\x1b]7577;");
    const body = out.items.len;
    try out.print(gpa, "pid={d}:time={d}", .{ pid, time });

    switch (action) {
        .clear => try out.appendSlice(gpa, ":clear=1"),
        .run => |r| {
            // The program is a bare name or an absolute path, never empty,
            // never something that would read as an option.
            if (r.argv.len == 0) return error.InvalidArgument;
            const prog = r.argv[0];
            if (prog.len == 0 or prog[0] == '-') return error.InvalidArgument;
            if (prog[0] != '/' and std.mem.findScalar(u8, prog, '/') != null)
                return error.InvalidArgument;

            try out.appendSlice(gpa, ":argv=");
            for (r.argv, 0..) |arg, i| {
                if (hasControl(arg)) return error.InvalidArgument;
                if (i > 0) try out.append(gpa, ',');
                try appendBase64(gpa, out, arg);
            }
            if (r.cwd) |cwd| {
                if (cwd.len == 0 or cwd[0] != '/' or hasControl(cwd))
                    return error.InvalidArgument;
                try out.appendSlice(gpa, ":cwd=");
                try appendBase64(gpa, out, cwd);
            }
        },
    }

    var digest: [Sha256.digest_length]u8 = undefined;
    mac(out.items[body..], token, &digest);
    try out.print(gpa, ":mac={x}\x1b\\", .{&digest});

    if (out.items.len - start > max_report_len) return error.TooLong;
}

/// A plain SHA-256 of the body, a colon, and the token -- not an HMAC. The
/// spec chose it so a shell script can compute one with `sha256sum` and keep
/// the token off its command line.
pub fn mac(body: []const u8, token: []const u8, out: *[Sha256.digest_length]u8) void {
    var h = Sha256.init(.{});
    h.update(body);
    h.update(":");
    h.update(token);
    h.final(out);
}

fn appendBase64(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    const enc = std.base64.standard.Encoder;
    const dest = try out.addManyAsSlice(gpa, enc.calcSize(s.len));
    _ = enc.encode(dest, s);
}

/// C0, DEL and C1, which the terminal rejects in decoded text. C1 is checked
/// as code points, so a UTF-8 continuation byte is not mistaken for one.
fn hasControl(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f) return true;
    var it = (std.unicode.Utf8View.init(s) catch return true).iterator();
    while (it.nextCodepoint()) |cp| if (cp >= 0x80 and cp <= 0x9f) return true;
    return false;
}

/// The session id out of the JSON a `SessionStart` hook is given on stdin,
/// or null if it has none or one that `validSessionId` refuses.
///
/// Caller owns the returned memory.
pub fn sessionIdFromHookInput(gpa: Allocator, input: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(
        struct { session_id: ?[]const u8 = null },
        gpa,
        input,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    defer parsed.deinit();
    const id = parsed.value.session_id orelse return null;
    if (!validSessionId(id)) return null;
    return try gpa.dupe(u8, id);
}

/// Newline-terminated lines out of a byte stream that arrives in arbitrary
/// pieces -- what the wrapper reads from the FIFO.
pub const Lines = struct {
    buf: std.ArrayList(u8) = .empty,
    /// How far `next` has consumed.
    pos: usize = 0,

    /// Anything longer than this without a newline is not a session id, and
    /// is thrown away rather than buffered without limit.
    pub const max_line = 256;

    pub fn deinit(l: *Lines, gpa: Allocator) void {
        l.buf.deinit(gpa);
    }

    pub fn push(l: *Lines, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        // Drop what has already been handed out before growing.
        if (l.pos > 0) {
            const rest = l.buf.items.len - l.pos;
            std.mem.copyForwards(u8, l.buf.items[0..rest], l.buf.items[l.pos..]);
            l.buf.shrinkRetainingCapacity(rest);
            l.pos = 0;
        }
        try l.buf.appendSlice(gpa, bytes);
        if (std.mem.findScalar(u8, l.buf.items, '\n') == null and l.buf.items.len > max_line)
            l.buf.clearRetainingCapacity();
    }

    /// The next whole line, without its newline. Valid until the next
    /// `push`.
    pub fn next(l: *Lines) ?[]const u8 {
        const rest = l.buf.items[l.pos..];
        const nl = std.mem.findScalar(u8, rest, '\n') orelse return null;
        l.pos += nl + 1;
        return rest[0..nl];
    }
};

// ------------------------------------------------------------------- tests

const testing = std.testing;

/// The spec's worked examples: every one uses this token and this time, and
/// its macs are the real hashes for its reports.
const spec_token = "dummy-token-replace-me";
const spec_time = 1795543200;

fn expectMac(report: []const u8, want: []const u8) !void {
    const at = std.mem.find(u8, report, ":mac=") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(want, report[at + 5 .. at + 5 + 64]);
}

test "the spec's clear report" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(testing.allocator, &out, spec_token, 74877, spec_time, .clear);
    try testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:clear=1:mac=" ++
            "c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        out.items,
    );
}

test "the spec's lazygit report, with a directory" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(testing.allocator, &out, spec_token, 74877, spec_time, .{ .run = .{
        .argv = &.{"lazygit"},
        .cwd = "/home/user/src/project",
    } });
    try testing.expect(std.mem.find(u8, out.items, ":argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:") != null);
    try expectMac(out.items, "35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1");
}

test "the spec's neovim report, with several arguments" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(testing.allocator, &out, spec_token, 74877, spec_time, .{ .run = .{
        .argv = &.{ "nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim" },
    } });
    try testing.expect(std.mem.find(u8, out.items, ":argv=bnZpbQ==,LVM=,L2hvbWUv") != null);
    try expectMac(out.items, "9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b");
}

test "a report that cannot be sent is not half-sent" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "before");
    const bad = [_]Action{
        .{ .run = .{ .argv = &.{} } },
        .{ .run = .{ .argv = &.{""} } },
        .{ .run = .{ .argv = &.{"-x"} } },
        .{ .run = .{ .argv = &.{"./run.sh"} } },
        .{ .run = .{ .argv = &.{ "claude", "a\nb" } } },
        .{ .run = .{ .argv = &.{ "claude", "a\u{85}b" } } },
        .{ .run = .{ .argv = &.{"claude"}, .cwd = "project" } },
    };
    for (bad) |a| {
        try testing.expectError(error.InvalidArgument, append(testing.allocator, &out, spec_token, 1, spec_time, a));
        try testing.expectEqualStrings("before", out.items);
    }
    try testing.expectError(error.InvalidArgument, append(testing.allocator, &out, "short", 1, spec_time, .clear));
    try testing.expectEqualStrings("before", out.items);
}

test "non-ASCII text is not mistaken for a C1 control" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try append(testing.allocator, &out, spec_token, 1, spec_time, .{ .run = .{
        .argv = &.{"claude"},
        .cwd = "/home/user/Café/日本",
    } });
}

test "a directory too long to fit is left out rather than failing the report" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    const long = "/" ++ @as([1800]u8, @splat('d'));
    try append(testing.allocator, &out, spec_token, 1, spec_time, .{ .run = .{
        .argv = &.{ command, "--resume", "abc" },
        .cwd = long,
    } });
    try testing.expect(std.mem.find(u8, out.items, ":cwd=") == null);
    try testing.expect(out.items.len <= max_report_len);
}

test "tokens and session ids" {
    try testing.expect(validToken("abcdefghijklmnopqrstuv"));
    try testing.expect(!validToken("abcdefghijklmnopqrstu"));
    try testing.expect(!validToken("abcdefghijklmnopqrstu!"));
    try testing.expect(!validToken(&@as([65]u8, @splat('a'))));
    try testing.expect(validSessionId("6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f"));
    try testing.expect(!validSessionId(""));
    try testing.expect(!validSessionId("--help"));
    try testing.expect(!validSessionId("a b"));
    try testing.expect(!validSessionId("a\n"));
}

test "the session id comes out of the hook's JSON" {
    const gpa = testing.allocator;
    const id = (try sessionIdFromHookInput(gpa,
        \\{"session_id":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","transcript_path":"/x","cwd":"/y","hook_event_name":"SessionStart","source":"startup"}
    )).?;
    defer gpa.free(id);
    try testing.expectEqualStrings("6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f", id);

    try testing.expect(try sessionIdFromHookInput(gpa, "{}") == null);
    try testing.expect(try sessionIdFromHookInput(gpa, "not json") == null);
    try testing.expect(try sessionIdFromHookInput(gpa, "{\"session_id\":\"--evil\"}") == null);
    try testing.expect(try sessionIdFromHookInput(gpa, "{\"session_id\":5}") == null);
}

test "lines are reassembled across reads and overlong ones discarded" {
    const gpa = testing.allocator;
    var l: Lines = .{};
    defer l.deinit(gpa);

    try l.push(gpa, "abc");
    try testing.expect(l.next() == null);
    try l.push(gpa, "def\nghi\nj");
    try testing.expectEqualStrings("abcdef", l.next().?);
    try testing.expectEqualStrings("ghi", l.next().?);
    try testing.expect(l.next() == null);
    try l.push(gpa, "k\n");
    try testing.expectEqualStrings("jk", l.next().?);

    try l.push(gpa, &@as([Lines.max_line + 1]u8, @splat('x')));
    try testing.expect(l.next() == null);
    try l.push(gpa, "ok\n");
    try testing.expectEqualStrings("ok", l.next().?);
}
