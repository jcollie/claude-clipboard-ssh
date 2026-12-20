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
//!
//! A session starts before it exists: Claude Code writes no transcript until
//! the first prompt, and `claude --resume` of a session that has none answers
//! "No conversation found". So the hook passes the transcript's path along
//! with the id, and the wrapper reports nothing until that file is there.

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

/// What the wrapper needs from a `SessionStart` hook's input.
pub const HookInput = struct {
    id: []u8,
    /// Where the session's transcript will be, once there is anything in
    /// it. Null if the hook was not told, or was told something that is not
    /// an absolute path fit to put on one line.
    transcript: ?[]u8,

    pub fn deinit(h: HookInput, gpa: Allocator) void {
        gpa.free(h.id);
        if (h.transcript) |t| gpa.free(t);
    }
};

/// The session id and transcript path out of the JSON a `SessionStart` hook
/// is given on stdin, or null if it has no id or one that `validSessionId`
/// refuses.
///
/// Caller owns the returned memory.
pub fn parseHookInput(gpa: Allocator, input: []const u8) !?HookInput {
    const parsed = std.json.parseFromSlice(
        struct { session_id: ?[]const u8 = null, transcript_path: ?[]const u8 = null },
        gpa,
        input,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    defer parsed.deinit();
    const id = parsed.value.session_id orelse return null;
    if (!validSessionId(id)) return null;
    const id_copy = try gpa.dupe(u8, id);
    errdefer gpa.free(id_copy);
    const transcript: ?[]u8 = if (parsed.value.transcript_path) |t|
        (if (validTranscriptPath(t)) try gpa.dupe(u8, t) else null)
    else
        null;
    return .{ .id = id_copy, .transcript = transcript };
}

/// Absolute, free of control characters -- a newline would end the line on
/// the FIFO early -- and short enough that a whole line fits `Lines`.
fn validTranscriptPath(t: []const u8) bool {
    if (t.len == 0 or t[0] != '/') return false;
    if (t.len > max_path_len) return false;
    return !hasControl(t);
}

/// Room for a pid, a session id and two spaces as well, inside `Lines.max_line`.
const max_path_len = Lines.max_line - 160;

/// One line on the FIFO, from the hook to the wrapper: the pid of the
/// process that ran the hook, which must be the wrapper's `claude`, then the
/// session id, then the transcript path if the hook knew it. The path goes
/// last, and is everything after the second space, so a space in it is
/// harmless.
pub const HookLine = struct {
    ppid: i32,
    id: []const u8,
    transcript: ?[]const u8 = null,

    /// Fits in `Lines.max_line`, which is below `PIPE_BUF`, so one `write`
    /// of it is atomic and cannot interleave with another hook's.
    pub fn format(l: HookLine, buf: *[Lines.max_line]u8) error{NoSpaceLeft}![]const u8 {
        return if (l.transcript) |t|
            std.fmt.bufPrint(buf, "{d} {s} {s}\n", .{ l.ppid, l.id, t })
        else
            std.fmt.bufPrint(buf, "{d} {s}\n", .{ l.ppid, l.id });
    }

    /// A line as `Lines.next` hands it out, without its newline. Null if it
    /// is not one; the id is not checked here.
    pub fn parse(line: []const u8) ?HookLine {
        const sp = std.mem.findScalar(u8, line, ' ') orelse return null;
        const ppid = std.fmt.parseInt(i32, line[0..sp], 10) catch return null;
        const rest = line[sp + 1 ..];
        const sp2 = std.mem.findScalar(u8, rest, ' ') orelse return .{ .ppid = ppid, .id = rest };
        const t = rest[sp2 + 1 ..];
        return .{ .ppid = ppid, .id = rest[0..sp2], .transcript = if (t.len == 0) null else t };
    }
};

/// Newline-terminated lines out of a byte stream that arrives in arbitrary
/// pieces -- what the wrapper reads from the FIFO.
pub const Lines = struct {
    buf: std.ArrayList(u8) = .empty,
    /// How far `next` has consumed.
    pos: usize = 0,

    /// Anything longer than this without a newline is not a line the hook
    /// wrote, and is thrown away rather than buffered without limit. Below
    /// `PIPE_BUF`, which is 512 at the least.
    pub const max_line = 512;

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

test "the session id and transcript come out of the hook's JSON" {
    const gpa = testing.allocator;
    const h = (try parseHookInput(gpa,
        \\{"session_id":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","transcript_path":"/x y/z.jsonl","cwd":"/y","hook_event_name":"SessionStart","source":"startup"}
    )).?;
    defer h.deinit(gpa);
    try testing.expectEqualStrings("6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f", h.id);
    try testing.expectEqualStrings("/x y/z.jsonl", h.transcript.?);

    try testing.expect(try parseHookInput(gpa, "{}") == null);
    try testing.expect(try parseHookInput(gpa, "not json") == null);
    try testing.expect(try parseHookInput(gpa, "{\"session_id\":\"--evil\"}") == null);
    try testing.expect(try parseHookInput(gpa, "{\"session_id\":5}") == null);
}

test "a transcript path that is not fit to pass on is left out" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        \\{"session_id":"abc"}
        ,
        \\{"session_id":"abc","transcript_path":"relative.jsonl"}
        ,
        \\{"session_id":"abc","transcript_path":"/a\nb.jsonl"}
        ,
        \\{"session_id":"abc","transcript_path":""}
    }) |input| {
        const h = (try parseHookInput(gpa, input)).?;
        defer h.deinit(gpa);
        try testing.expectEqualStrings("abc", h.id);
        try testing.expect(h.transcript == null);
    }
}

test "hook lines round-trip, with and without a transcript" {
    var buf: [Lines.max_line]u8 = undefined;
    const with = try (HookLine{ .ppid = 42, .id = "abc", .transcript = "/a b/c.jsonl" }).format(&buf);
    try testing.expectEqualStrings("42 abc /a b/c.jsonl\n", with);
    const a = HookLine.parse(with[0 .. with.len - 1]).?;
    try testing.expectEqual(42, a.ppid);
    try testing.expectEqualStrings("abc", a.id);
    try testing.expectEqualStrings("/a b/c.jsonl", a.transcript.?);

    const without = try (HookLine{ .ppid = 7, .id = "abc" }).format(&buf);
    const b = HookLine.parse(without[0 .. without.len - 1]).?;
    try testing.expectEqual(7, b.ppid);
    try testing.expectEqualStrings("abc", b.id);
    try testing.expect(b.transcript == null);

    try testing.expect(HookLine.parse("abc") == null);
    try testing.expect(HookLine.parse("x abc") == null);

    // The longest path the hook will pass still makes a line.
    const long = "/" ++ @as([max_path_len - 1]u8, @splat('p'));
    _ = try (HookLine{ .ppid = std.math.minInt(i32), .id = &@as([128]u8, @splat('i')), .transcript = long }).format(&buf);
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
