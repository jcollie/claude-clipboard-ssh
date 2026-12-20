// SPDX-FileCopyrightText: © 2026 mindfulmonk <mindfulmonk@users.noreply.github.com>
// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A pty proxy that lets Claude Code paste images over SSH.
//!
//!     [kitty/ghostty/harrier] <--tty--> [claude-wrap] <--pty--> [real claude]
//!
//! ghostty's OSC 5522 is per-paste authenticated: when the user pastes, the
//! terminal hands the foreground application a single-use password and gives
//! it five seconds to ask for the bytes. An application that does not speak
//! the protocol -- and shells out to `xclip` some time later -- cannot
//! participate, because by then the password is gone. So something has to be
//! reading stdin at the moment of the gesture, and that something is this.
//!
//! On a paste it captures the password, picks the best MIME type on offer,
//! fetches it, writes the bytes where the `xclip` stub will find them, and
//! then sends `claude` a Ctrl+V. The keystroke, not a synthesised bracketed
//! paste, is what triggers Claude Code's clipboard read -- bracketed paste
//! is treated as ordinary text input.
//!
//! kitty's version of the protocol has the same shape without the password,
//! so one mechanism covers both terminals. On any other terminal the wrapper
//! execs `claude` directly and adds nothing at all.
//!
//! It also accepts drops, through kitty's drag-and-drop protocol (OSC 72).
//! A file dropped on a local terminal is pasted as its path, which over SSH
//! names a file on the wrong machine; so the wrapper fetches what was
//! dropped, mirrors it into a private directory on this side, and pastes
//! those paths instead. Claude Code takes a pasted image path as an
//! attachment, exactly as it would locally. See `ccssh.drop`.
//!
//! And when the terminal offers the Program Resume Protocol (OSC 7577), it
//! tells the terminal how to bring the session back -- `claude --resume
//! <id>` -- so a terminal that restores its windows restores the
//! conversation in them. See `ccssh.program_resume`.

const std = @import("std");
const builtin = @import("builtin");
const ccssh = @import("ccssh");
const pty = ccssh.pty;
const sys = ccssh.sys;
const program_resume = ccssh.program_resume;

const posix = std.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const native_os = builtin.os.tag;

/// Where the paste conversation is up to.
const State = enum {
    /// Waiting for a paste event.
    idle,
    /// Got the password (or noted its absence); collecting the advertised
    /// MIME types until DONE.
    collecting_paste,
    /// Asked for one MIME type; accumulating the chunked reply.
    awaiting_data,
};

/// The master descriptor, for the SIGWINCH handler. An atomic because the
/// handler can fire while the main flow is closing it.
var g_master_fd: std.atomic.Value(i32) = .init(-1);

/// `std.posix.poll` retries `EINTR` internally and never surfaces the
/// signal, so a flag checked by the loop would not be seen until the next
/// keystroke. Both ioctls are bare syscalls and async-signal-safe, so the
/// resize is simply done here.
fn onWinch(_: posix.SIG) callconv(.c) void {
    const master = g_master_fd.load(.acquire);
    if (master < 0) return;
    if (pty.getWinsize(posix.STDIN_FILENO)) |ws| pty.setWinsize(master, ws);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const env = init.environ_map;

    var log = ccssh.Logger.init(io, gpa, env, "claude-wrap.log");
    defer log.deinit();

    const argv_vec: []const [*:0]const u8 = init.minimal.args.vector;

    // The same program is Claude Code's `SessionStart` hook, so that the
    // hook needs nothing installed beside the wrapper.
    if (argv_vec.len >= 2 and std.mem.eql(u8, std.mem.span(argv_vec[1]), program_resume.hook_flag))
        return runHook(io, gpa, env, &log);

    // Whatever an outer wrapper set up is not for this `claude`. Its hook
    // reporting there would be refused anyway -- the outer wrapper checks
    // whose child the hook is -- but it is better not to be told.
    _ = env.swapRemove(program_resume.fifo_env);

    const real = try findRealClaude(io, arena, env) orelse {
        try fail(io, "claude-wrap: cannot find the real claude binary\n");
        return 127;
    };
    log.print("real claude: {s}", .{real});

    // Engage whenever the terminal speaks OSC 5522, local session or not.
    //
    // Consistency is the point: with the wrapper active the terminal's paste
    // shortcut works, and without it that shortcut silently does nothing for
    // an image, so a wrapper that engaged only over SSH would mean the same
    // keystroke behaving differently depending on where `claude` happened to
    // be running.
    //
    // What makes this safe is the fallback below rather than the gate that
    // used to be here: mode 5522 stops the terminal sending pasted text, so
    // every failure path has to end with the paste still landing.
    //
    // OSC 7577 is the other reason to stay. A terminal can offer it without
    // speaking 5522 or OSC 72 at all -- Rex, the one that defines it, is not
    // ghostty, kitty or harrier -- and then the wrapper runs the same proxy
    // with neither of those turned on. The proxy is needed even with nothing
    // to intercept: a report has to be written to the terminal between two of
    // Claude's writes, not into the middle of one, and only something that
    // owns the terminal's input side can arrange that.
    //
    // All of it needs a terminal on both ends, and the proxy without one is
    // worse than nothing: `claude --version < /dev/null` met end of file on
    // stdin at once, the proxy took that for the terminal hanging up, and the
    // version was never printed -- only the escape sequences that turn the
    // bridge on and off, into a pipe that had no use for them. So `-p` into a
    // pipe, a script, anything not attached to a terminal, gets `claude` as
    // it is.
    const on_terminal = hasTerminal();
    const bridging = on_terminal and ccssh.isSupportedTerminal(env) and !disabled(env);
    const token = if (!on_terminal or disabled(env)) null else try resumeToken(arena, env);
    if (!bridging and token == null) {
        log.print("not bridging; exec'ing claude directly", .{});
        const slice_argv = try arena.alloc([]const u8, argv_vec.len);
        slice_argv[0] = real;
        for (argv_vec[1..], 1..) |a, i| slice_argv[i] = std.mem.span(a);
        const e = std.process.replace(io, .{ .argv = slice_argv, .environ_map = env });
        log.print("exec failed: {t}", .{e});
        return 127;
    }
    log.print("terminal: ghostty={} kitty={} harrier={} bridging={} resume={}", .{
        ccssh.isGhostty(env), ccssh.isKitty(env), ccssh.isHarrier(env), bridging, token != null,
    });

    // Only now, having committed to bridging, does the stub go on the PATH
    // `claude` searches.
    //
    // Doing this before the decision above shadowed the real clipboard on
    // sessions where the wrapper then stepped aside, and the stub is no
    // substitute when nothing is filling its cache. Worse than useless,
    // in fact: Claude Code probes `xclip -t TARGETS` *or* `wl-paste -l`
    // depending on what exists, so an `xclip` that answers nothing diverts
    // it away from a wl-paste path that would have worked.
    if (bridging) {
        if (try ccssh.findShimDir(io, arena, env)) |shim_dir| {
            const old_path = env.get("PATH") orelse "";
            try env.put("PATH", try std.fmt.allocPrint(arena, "{s}:{s}", .{ shim_dir, old_path }));
            log.print("shim dir: {s}", .{shim_dir});
        } else {
            log.print("no shim dir found; image paste will not work", .{});
        }
    }

    // The token goes no further than this process. The spec asks a reporting
    // program to keep it from everything it starts, and nothing below here
    // needs it: the hook reports through the FIFO, and the wrapper signs.
    var res: ?Resume = null;
    if (token) |t| {
        _ = env.swapRemove(program_resume.token_env);
        const cwd = std.process.currentPathAlloc(io, arena) catch null;
        res = Resume.open(io, gpa, env, &log, t, cwd) catch |e| blk: {
            log.print("resume: cannot make the FIFO: {t}", .{e});
            break :blk null;
        };
        if (res) |*r| try env.put(program_resume.fifo_env, r.path);
    }
    defer if (res) |*r| r.deinit();

    // argv[0] becomes the real path; everything the user typed passes through.
    const child_argv = try arena.allocSentinel(?[*:0]const u8, argv_vec.len, null);
    child_argv[0] = real.ptr;
    for (argv_vec[1..], 1..) |a, i| child_argv[i] = a;

    const envp_block = try env.createPosixBlock(gpa, .{});
    defer envp_block.deinit(gpa);

    const child = try pty.forkExec(real.ptr, child_argv.ptr, envp_block.slice.ptr);
    g_master_fd.store(child.master, .release);
    log.print("forked claude pid={d}", .{child.pid});
    if (res) |*r| r.child = child.pid;

    if (pty.getWinsize(posix.STDIN_FILENO)) |ws| pty.setWinsize(child.master, ws);
    var winch: posix.Sigaction = .{
        .handler = .{ .handler = onWinch },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaction(posix.SIG.WINCH, &winch, null);

    // From here on the terminal is ours, so every exit path has to hand it
    // back -- including the ones the Python left it raw on.
    const raw: ?pty.RawMode = pty.RawMode.enable(posix.STDIN_FILENO) catch null;
    defer if (raw) |r| r.restore();

    if (bridging) {
        ccssh.writeAllFd(posix.STDOUT_FILENO, "\x1b[?5522h") catch {};
        log.print("enabled mode 5522", .{});
    }
    // Leaving mode 5522 on would surprise whatever runs in this terminal next.
    defer if (bridging) ccssh.writeAllFd(posix.STDOUT_FILENO, "\x1b[?5522l") catch {};

    var drop = try newDrop(io, gpa, env, &log);
    defer drop.deinit();
    // The files fetched for drops are this session's and nobody else's.
    defer drop.cleanup();
    if (bridging) acceptDrops(io, gpa, &log);
    // As with mode 5522: the next program in this terminal did not ask.
    defer if (bridging) stopAcceptingDrops(gpa);

    const end = proxy(io, gpa, env, &log, &drop, child.master, if (res) |*r| r else null) catch |e| blk: {
        log.print("proxy ended: {t}", .{e});
        break :blk .terminal;
    };

    g_master_fd.store(-1, .release);
    sys.close(child.master);

    const status = reap(child.pid);
    // Withdrawn only when `claude` ended on its own -- `/exit`, Ctrl+C
    // twice -- and the terminal is still there to be told. Closing the
    // window or tab sends SIGHUP, which kills this process before it gets
    // here, and that is exactly the case the record exists for. A `claude`
    // killed by a signal is not withdrawn either.
    if (res) |*r| if (end == .child and status.exited) r.clear(io, &log);
    return status.code;
}

/// The drop handler, mirroring remote drops under
/// `<runtime>/claude-wrap-drops-<uid>/<pid>`. The pid keeps two sessions
/// from cleaning up each other's files.
fn newDrop(
    io: Io,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    log: *const ccssh.Logger,
) !ccssh.drop.Drop {
    const runtime = try ccssh.runtimeBase(io, gpa, env);
    defer gpa.free(runtime);
    const base = try std.fmt.allocPrint(
        gpa,
        "{s}/claude-wrap-drops-{d}/{d}",
        .{ runtime, sys.getuid(), sys.getpid() },
    );
    defer gpa.free(base);
    return .init(gpa, io, log, base);
}

/// Ask for drops, declaring this machine's id so that a terminal on some
/// other machine knows to serve the dropped files' contents. A terminal
/// without OSC 72 ignores it, so there is nothing to detect first.
fn acceptDrops(io: Io, gpa: Allocator, log: *const ccssh.Logger) void {
    const id = ccssh.dnd.localMachineId(io, gpa) catch return;
    defer gpa.free(id);
    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(gpa);
    ccssh.dnd.appendAccept(gpa, &seq, id) catch return;
    ccssh.writeAllFd(posix.STDOUT_FILENO, seq.items) catch {};
    log.print("accepting drops; machine id {s}", .{id});
}

fn stopAcceptingDrops(gpa: Allocator) void {
    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(gpa);
    ccssh.dnd.appendCommand(gpa, &seq, "t=A", null) catch return;
    ccssh.writeAllFd(posix.STDOUT_FILENO, seq.items) catch {};
}

/// Whether stdin and stdout are both a terminal: the window-size ioctl
/// succeeds only on one, which makes it `isatty` without the C library.
fn hasTerminal() bool {
    return pty.getWinsize(posix.STDIN_FILENO) != null and
        pty.getWinsize(posix.STDOUT_FILENO) != null;
}

/// An escape hatch, for when the bridge is the thing in the way.
fn disabled(env: *const std.process.Environ.Map) bool {
    const v = env.get("CLAUDE_WRAP_DISABLE") orelse return false;
    return v.len > 0 and !std.mem.eql(u8, v, "0");
}

fn fail(io: Io, msg: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w = Io.File.stderr().writerStreaming(io, &buf);
    try w.interface.writeAll(msg);
    try w.interface.flush();
}

const Exit = struct {
    /// Taken as the wrapper's own exit status.
    code: u8,
    /// Whether `claude` exited rather than being killed.
    exited: bool,
};

/// Wait for `claude` and take its exit status as our own.
fn reap(pid: posix.pid_t) Exit {
    const status = sys.waitpid(pid) catch return .{ .code = 0, .exited = true }; // already reaped
    if (posix.W.IFEXITED(status)) return .{ .code = @intCast(posix.W.EXITSTATUS(status)), .exited = true };
    return .{ .code = 1, .exited = false };
}

// ------------------------------------------------------------ OSC 7577

/// The token, if the terminal offered OSC 7577. A token the spec would not
/// allow a terminal to issue is treated as none, and left where it was.
fn resumeToken(arena: Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    const t = env.get(program_resume.token_env) orelse return null;
    if (!program_resume.validToken(t)) return null;
    return try arena.dupe(u8, t);
}

/// Reporting `claude --resume <id>` as the session id changes.
///
/// The id arrives from the hook on a FIFO, as a `program_resume.HookLine`.
/// The pid in it is the check that it came from *this* `claude`: Claude
/// Code runs a hook as its own direct child, and a `claude` that this one
/// started -- from its Bash tool, say -- inherits the FIFO's path along with
/// the rest of the environment, and would otherwise report its session as
/// ours.
///
/// A session is reported only once its transcript exists. A new one has
/// none until the first prompt, and the terminal would otherwise be told to
/// run a `claude --resume` that can only answer "No conversation found".
/// Until then the record for the session before it -- the one `/clear` left
/// -- is withdrawn, since that is no longer what the window is showing.
const Resume = struct {
    gpa: Allocator,
    token: []const u8,
    /// Where `claude` runs, which is where `--resume` has to be run from:
    /// Claude Code files sessions by project directory.
    cwd: ?[]const u8,
    path: [:0]u8,
    fd: posix.fd_t,
    /// The `claude` process. A hook whose parent is anything else is
    /// ignored.
    child: posix.pid_t = 0,
    lines: program_resume.Lines = .{},
    /// The session waiting to be reported.
    pending: ?Pending = null,
    /// The id last reported, so a hook that fires again for the same session
    /// -- after `/compact` -- does not report it again.
    reported: ?[]u8 = null,
    /// The report goes out once Claude has written nothing for this long...
    quiet_until: i96 = 0,
    /// ...or at this point regardless, for a screen that never stops
    /// redrawing.
    send_by: i96 = 0,
    /// The spec ignores a report older than the last one accepted.
    last_time: i64 = 0,

    /// Long enough for Claude to finish the frame it is drawing, short
    /// enough to be imperceptible.
    const quiet_ns: i96 = 30 * std.time.ns_per_ms;
    const max_wait_ns: i96 = 2 * std.time.ns_per_s;
    /// How often to look for the transcript of a session that has none yet.
    /// One `access` a second, and only until the first prompt.
    const transcript_poll_ms: i32 = 1000;

    const Pending = struct {
        id: []u8,
        /// The transcript to wait for, or null to report at once -- a hook
        /// that did not say where it is.
        transcript: ?[:0]u8,
        /// Whether it has been looked for and was not there, so that its
        /// arrival starts the wait for a quiet moment afresh.
        waited: bool = false,

        fn deinit(p: Pending, gpa: Allocator) void {
            gpa.free(p.id);
            if (p.transcript) |t| gpa.free(t);
        }
    };

    /// Make the FIFO at `<runtime>/claude-wrap-resume-<uid>/<pid>` and open
    /// it for reading. Read-write, not read-only: with a writer of its own
    /// the FIFO never reports end of file when a hook closes its end, so it
    /// stays in the poll set for the whole session.
    fn open(
        io: Io,
        gpa: Allocator,
        env: *const std.process.Environ.Map,
        log: *const ccssh.Logger,
        token: []const u8,
        cwd: ?[]const u8,
    ) !Resume {
        const runtime = try ccssh.runtimeBase(io, gpa, env);
        defer gpa.free(runtime);
        const dir = try std.fmt.allocPrint(gpa, "{s}/claude-wrap-resume-{d}", .{ runtime, sys.getuid() });
        defer gpa.free(dir);
        Io.Dir.cwd().createDir(io, dir, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };

        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{d}", .{ dir, sys.getpid() }, 0);
        errdefer gpa.free(path);
        // A FIFO left by an earlier process that had this pid and died
        // without cleaning up.
        Io.Dir.cwd().deleteFile(io, path) catch {};
        try sys.mkfifo(path.ptr, 0o600);
        errdefer Io.Dir.cwd().deleteFile(io, path) catch {};
        const fd = try sys.open(path.ptr, .{
            .ACCMODE = .RDWR,
            .NONBLOCK = true,
            .CLOEXEC = true,
        }, 0);
        log.print("resume: listening on {s}", .{path});
        return .{ .gpa = gpa, .token = token, .cwd = cwd, .path = path, .fd = fd };
    }

    fn deinit(r: *Resume) void {
        sys.close(r.fd);
        // No `Io` here, and none needed: one unlink.
        _ = posix.system.unlink(r.path.ptr);
        r.gpa.free(r.path);
        r.lines.deinit(r.gpa);
        if (r.pending) |p| p.deinit(r.gpa);
        if (r.reported) |p| r.gpa.free(p);
    }

    /// Drain the FIFO and take the newest acceptable id from it.
    fn onReadable(r: *Resume, io: Io, log: *const ccssh.Logger) void {
        var buf: [512]u8 = undefined;
        while (true) {
            const n = sys.read(r.fd, &buf) catch break;
            if (n == 0) break;
            r.lines.push(r.gpa, buf[0..n]) catch return;
        }
        while (r.lines.next()) |line| r.accept(io, log, line);
    }

    fn accept(r: *Resume, io: Io, log: *const ccssh.Logger, line: []const u8) void {
        const hook = program_resume.HookLine.parse(line) orelse return;
        if (hook.ppid != r.child) {
            log.print("resume: ignoring a hook run by pid {d}, not claude's {d}", .{ hook.ppid, r.child });
            return;
        }
        const id = hook.id;
        if (!program_resume.validSessionId(id)) return;
        if (r.reported) |old| if (std.mem.eql(u8, old, id)) {
            // Back to the session already reported -- `/resume` of it before
            // the new one was ever written -- so nothing needs saying.
            if (r.pending) |p| p.deinit(r.gpa);
            r.pending = null;
            return;
        };

        const copy = r.gpa.dupe(u8, id) catch return;
        const transcript = if (hook.transcript) |t|
            r.gpa.dupeSentinel(u8, t, 0) catch {
                r.gpa.free(copy);
                return;
            }
        else
            null;
        if (r.pending) |p| p.deinit(r.gpa);
        r.pending = .{ .id = copy, .transcript = transcript };
        const now = Io.Clock.awake.now(io).nanoseconds;
        r.quiet_until = now + quiet_ns;
        r.send_by = now + max_wait_ns;
        log.print("resume: session {s}", .{id});
    }

    /// Claude wrote something; give it a moment longer.
    fn onOutput(r: *Resume, io: Io) void {
        if (r.pending == null) return;
        r.quiet_until = Io.Clock.awake.now(io).nanoseconds + quiet_ns;
    }

    /// Report the pending session if its moment has come; otherwise say how
    /// many milliseconds until it is worth looking again, or null if nothing
    /// is pending.
    fn flushIfDue(r: *Resume, io: Io, log: *const ccssh.Logger) ?i32 {
        const p = if (r.pending) |*p| p else return null;
        const now = Io.Clock.awake.now(io).nanoseconds;

        if (p.transcript) |t| {
            if (!sys.exists(t.ptr)) {
                if (!p.waited) log.print("resume: {s} has no transcript yet", .{p.id});
                p.waited = true;
                // The record left for the session before this one goes, at
                // a quiet moment like any other report.
                if (r.reported != null) {
                    const due = @min(r.quiet_until, r.send_by);
                    if (now < due) return msUntil(due, now);
                    r.send(io, log, .clear);
                    r.gpa.free(r.reported.?);
                    r.reported = null;
                }
                return transcript_poll_ms;
            }
            if (p.waited) {
                // Written just now, by Claude in the middle of answering the
                // first prompt: wait for a pause from here.
                p.waited = false;
                r.quiet_until = now + quiet_ns;
                r.send_by = now + max_wait_ns;
            }
        }

        const due = @min(r.quiet_until, r.send_by);
        if (now < due) return msUntil(due, now);

        const id = p.id;
        if (p.transcript) |t| r.gpa.free(t);
        r.pending = null;
        if (r.reported) |old| r.gpa.free(old);
        r.reported = id;
        r.send(io, log, .{ .run = .{
            .argv = &.{ program_resume.command, "--resume", id },
            .cwd = r.cwd,
        } });
        return null;
    }

    fn msUntil(due: i96, now: i96) i32 {
        return @intCast(@divTrunc(due - now, std.time.ns_per_ms) + 1);
    }

    /// Withdraw the record, if one was ever made.
    fn clear(r: *Resume, io: Io, log: *const ccssh.Logger) void {
        if (r.reported == null) return;
        r.send(io, log, .clear);
    }

    fn send(r: *Resume, io: Io, log: *const ccssh.Logger, action: program_resume.Action) void {
        const now: i64 = @intCast(@divTrunc(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        // Never earlier than the last report, which the terminal would drop.
        const time = @max(now, r.last_time);
        var seq: std.ArrayList(u8) = .empty;
        defer seq.deinit(r.gpa);
        program_resume.append(r.gpa, &seq, r.token, sys.getpid(), time, action) catch |e| {
            log.print("resume: cannot build the report: {t}", .{e});
            return;
        };
        ccssh.writeAllFd(posix.STDOUT_FILENO, seq.items) catch return;
        r.last_time = time;
        log.print("resume: reported {t}", .{action});
    }
};

/// `claude-wrap --session-start-hook`: pass the session id to the wrapper.
///
/// Always exits 0 and never writes to stdout: a `SessionStart` hook's output
/// is added to Claude's context, and a failure here is no reason to bother
/// either Claude or the person using it. Without the wrapper -- no FIFO in
/// the environment, or nobody reading it -- it does nothing at all, so the
/// hook is safe to install everywhere.
fn runHook(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, log: *const ccssh.Logger) u8 {
    const path = env.get(program_resume.fifo_env) orelse return 0;
    const input = ccssh.readAllStdin(io, gpa) catch return 0;
    defer gpa.free(input);
    const hook = (program_resume.parseHookInput(gpa, input) catch null) orelse {
        log.print("hook: no usable session id", .{});
        return 0;
    };
    defer hook.deinit(gpa);

    var buf: [program_resume.Lines.max_line]u8 = undefined;
    const line = (program_resume.HookLine{
        .ppid = sys.getppid(),
        .id = hook.id,
        .transcript = hook.transcript,
    }).format(&buf) catch return 0;
    const path_z = gpa.dupeSentinel(u8, path, 0) catch return 0;
    defer gpa.free(path_z);
    // Non-blocking, so that a FIFO with no reader -- a wrapper that has
    // gone -- fails the open at once instead of hanging Claude's startup.
    const fd = sys.open(path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .NONBLOCK = true,
        .CLOEXEC = true,
    }, 0) catch {
        log.print("hook: nobody is reading {s}", .{path});
        return 0;
    };
    defer sys.close(fd);
    ccssh.writeAllFd(fd, line) catch {};
    return 0;
}

// ------------------------------------------------------- finding claude

/// Locate the real `claude`.
///
/// The versioned install directories come first, newest version wins, then a
/// PATH scan that skips our own directory so a wrapper installed as `claude`
/// cannot find itself.
///
/// Caller owns the returned memory (an arena, in practice).
fn findRealClaude(io: Io, arena: Allocator, env: *const std.process.Environ.Map) !?[:0]const u8 {
    if (env.get("CLAUDE_WRAP_CLAUDE_BIN")) |p| {
        if (p.len > 0) return try arena.dupeSentinel(u8, p, 0);
    }

    if (env.get("HOME")) |home| {
        const roots = [_][]const u8{ ".local/share/claude/versions", ".claude/local" };
        for (roots) |rel| {
            const dirpath = try std.fs.path.join(arena, &.{ home, rel });
            if (try newestExecutableIn(io, arena, dirpath)) |p| return p;
        }
    }

    var self_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self_exe: ?[]const u8 = blk: {
        const n = std.process.executablePath(io, &self_buf) catch break :blk null;
        break :blk self_buf[0..n];
    };
    const self_dir: ?[]const u8 = if (self_exe) |e| std.fs.path.dirname(e) else null;

    const path = env.get("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        if (self_dir) |sd| if (std.mem.eql(u8, dir, sd)) continue;
        const cand = try std.fs.path.joinZ(arena, &.{ dir, "claude" });
        if (!isExecutableFile(io, cand)) continue;
        if (isSelf(io, arena, cand, self_exe)) continue;
        return cand;
    }
    return null;
}

/// Whether a candidate is this very program reached by another name.
///
/// Skipping our own *directory* is not enough once the wrapper is installed
/// as `claude`: the copy on the PATH is then a symlink in a profile
/// directory, pointing back at us, and exec'ing it would fork bomb. Compare
/// what the paths resolve to rather than how they are spelled.
fn isSelf(io: Io, arena: Allocator, candidate: [:0]const u8, self_exe: ?[]const u8) bool {
    const mine = self_exe orelse return false;
    const theirs = Io.Dir.cwd().realPathFileAlloc(io, candidate, arena) catch return false;
    return std.mem.eql(u8, mine, theirs);
}

/// The newest-versioned executable *file* in a directory of version
/// directories, or null.
///
/// Two things the Python got wrong: it sorted the names lexicographically,
/// so `0.9.10` lost to `0.9.9`, and it accepted a directory as a candidate
/// because `os.access(dir, X_OK)` is true for directories.
fn newestExecutableIn(io: Io, arena: Allocator, dirpath: []const u8) !?[:0]const u8 {
    var dir = Io.Dir.cwd().openDir(io, dirpath, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(arena);

    var it = dir.iterate();
    while (try it.next(io)) |e| try names.append(arena, try arena.dupe(u8, e.name));

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return ccssh.compareVersionNames(a, b) == .lt;
        }
    }.lessThan);

    var i = names.items.len;
    while (i > 0) {
        i -= 1;
        const cand = try std.fs.path.joinZ(arena, &.{ dirpath, names.items[i] });
        if (isExecutableFile(io, cand)) return cand;
    }
    return null;
}

/// A regular file with an execute bit set.
///
/// This is a mode check rather than `access(X_OK)`, which is a libc call
/// and not a syscall of its own. The difference only shows on a file the
/// caller cannot actually execute despite the bit being set -- someone
/// else's `0o700` binary -- and the exec that follows reports that anyway.
/// The `kind` test is the part that matters: the Python accepted a
/// *directory* here, because `os.access` says a directory is executable.
fn isExecutableFile(io: Io, path: [:0]const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (!@TypeOf(st.permissions).has_executable_bit) return true;
    return st.permissions.toMode() & 0o111 != 0;
}

// ------------------------------------------------------------- the proxy

/// Forward bytes both ways, intercepting OSC 5522 and OSC 72 on the way in.
///
/// Output is passed through verbatim. Input is scanned for complete OSC
/// sequences: ours are consumed and drive the state machines, everything
/// else -- including other OSCs -- reaches `claude` untouched. A sequence split
/// across two reads is held back in `in_buf` until the rest arrives, which
/// matters because a large paste arrives in dozens of chunks and no read
/// lands on a packet boundary.
///
/// Returns which side went away first, which decides whether a resume record
/// is withdrawn.
fn proxy(
    io: Io,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    log: *const ccssh.Logger,
    drop: *ccssh.drop.Drop,
    master: posix.fd_t,
    res: ?*Resume,
) !End {
    var paste: Paste = .{ .gpa = gpa };
    defer paste.deinit();

    var in_buf: std.ArrayList(u8) = .empty;
    defer in_buf.deinit(gpa);
    var fwd: std.ArrayList(u8) = .empty;
    defer fwd.deinit(gpa);

    var rbuf: [64 * 1024]u8 = undefined;

    while (true) {
        var timeout_ms: i32 = -1;
        if (paste.state == .awaiting_data) {
            const now = Io.Clock.awake.now(io).nanoseconds;
            if (now >= paste.deadline) {
                // Tell claude something rather than leaving it waiting.
                log.print("data response timed out", .{});
                paste.reset();
                giveUp(io, gpa, env, log, master);
                continue;
            }
            timeout_ms = @intCast(@divTrunc(paste.deadline - now, std.time.ns_per_ms) + 1);
        }
        if (drop.busy()) {
            const now = Io.Clock.awake.now(io).nanoseconds;
            if (now >= drop.deadline) {
                drop.timeout();
                flushDrop(drop, master, null, gpa) catch return .child;
                continue;
            }
            const ms: i32 = @intCast(@divTrunc(drop.deadline - now, std.time.ns_per_ms) + 1);
            if (timeout_ms < 0 or ms < timeout_ms) timeout_ms = ms;
        }
        if (res) |r| {
            if (r.flushIfDue(io, log)) |ms| {
                if (timeout_ms < 0 or ms < timeout_ms) timeout_ms = ms;
            }
        }

        var fds = [_]posix.pollfd{
            .{ .fd = posix.STDIN_FILENO, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = master, .events = posix.POLL.IN, .revents = 0 },
            // poll skips a negative descriptor, so without OSC 7577 this
            // entry is simply never ready.
            .{ .fd = if (res) |r| r.fd else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        _ = posix.poll(&fds, timeout_ms) catch continue;

        // claude -> terminal, verbatim. HUP and ERR as well as IN, or the
        // loop spins once the child has exited.
        const hangup = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR;
        if (fds[1].revents & hangup != 0) {
            const n = posix.read(master, &rbuf) catch return .child;
            if (n == 0) return .child;
            ccssh.writeAllFd(posix.STDOUT_FILENO, rbuf[0..n]) catch return .terminal;
            if (res) |r| r.onOutput(io);
        }

        // A session id from the hook.
        if (fds[2].revents & posix.POLL.IN != 0) {
            if (res) |r| r.onReadable(io, log);
        }

        // terminal -> claude, filtered.
        if (fds[0].revents & hangup != 0) {
            const n = posix.read(posix.STDIN_FILENO, &rbuf) catch return .terminal;
            if (n == 0) return .terminal;
            try in_buf.appendSlice(gpa, rbuf[0..n]);

            fwd.clearRetainingCapacity();
            var cursor: usize = 0;
            scan: while (cursor < in_buf.items.len) {
                switch (ccssh.findCompleteOsc(in_buf.items, cursor)) {
                    .none => {
                        try fwd.appendSlice(gpa, in_buf.items[cursor..]);
                        cursor = in_buf.items.len;
                    },
                    .partial => |start| {
                        try fwd.appendSlice(gpa, in_buf.items[cursor..start]);
                        cursor = start;
                        break :scan;
                    },
                    .complete => |span| {
                        try fwd.appendSlice(gpa, in_buf.items[cursor..span.start]);
                        const osc = in_buf.items[span.start..span.end];
                        cursor = span.end;
                        if (ccssh.parse5522(osc)) |packet| {
                            try paste.handle(io, env, log, master, packet);
                        } else if (ccssh.dnd.parse72(osc)) |packet| {
                            drop.handle(packet);
                            // Into `fwd` rather than straight to `master`, so
                            // a paste the drop produced lands after whatever
                            // was typed before it.
                            try flushDrop(drop, master, &fwd, gpa);
                        } else {
                            try fwd.appendSlice(gpa, osc); // someone else's OSC
                        }
                    },
                }
            }
            if (fwd.items.len > 0) ccssh.writeAllFd(master, fwd.items) catch return .child;

            // Carry the unparsed tail forward. The ranges overlap, so this
            // cannot be @memcpy.
            const rest = in_buf.items.len - cursor;
            std.mem.copyForwards(u8, in_buf.items[0..rest], in_buf.items[cursor..]);
            in_buf.shrinkRetainingCapacity(rest);
        }
    }
}

/// Which side of the proxy went away.
const End = enum {
    /// `claude` exited, or its pty failed.
    child,
    /// The terminal hung up, or could no longer be written to.
    terminal,
};

/// Send what the drop handler has queued: its escape codes to the terminal,
/// and its paste to `claude` -- appended to `fwd` when there is one, so that
/// it keeps its place among the forwarded bytes.
fn flushDrop(
    drop: *ccssh.drop.Drop,
    master: posix.fd_t,
    fwd: ?*std.ArrayList(u8),
    gpa: Allocator,
) !void {
    if (drop.to_terminal.items.len > 0) {
        ccssh.writeAllFd(posix.STDOUT_FILENO, drop.to_terminal.items) catch {};
        drop.to_terminal.clearRetainingCapacity();
    }
    if (drop.to_child.items.len > 0) {
        if (fwd) |f| {
            try f.appendSlice(gpa, drop.to_child.items);
        } else {
            try ccssh.writeAllFd(master, drop.to_child.items);
        }
        drop.to_child.clearRetainingCapacity();
    }
}

/// The paste state machine.
const Paste = struct {
    gpa: Allocator,
    state: State = .idle,
    /// Present for ghostty, absent for kitty -- which is how the two are
    /// told apart, since the packets are otherwise the same shape.
    password: ?[]u8 = null,
    mimes: std.ArrayList([]u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    mime: ?[]u8 = null,
    deadline: i96 = 0,

    fn deinit(p: *Paste) void {
        p.clear();
        p.mimes.deinit(p.gpa);
        p.data.deinit(p.gpa);
    }

    fn clear(p: *Paste) void {
        if (p.password) |v| p.gpa.free(v);
        p.password = null;
        if (p.mime) |v| p.gpa.free(v);
        p.mime = null;
        for (p.mimes.items) |m| p.gpa.free(m);
        p.mimes.clearRetainingCapacity();
        p.data.clearRetainingCapacity();
    }

    fn reset(p: *Paste) void {
        p.clear();
        p.state = .idle;
        p.deadline = 0;
    }

    fn handle(
        p: *Paste,
        io: Io,
        env: *const std.process.Environ.Map,
        log: *const ccssh.Logger,
        master: posix.fd_t,
        packet: ccssh.Packet,
    ) !void {
        const status = packet.field("status") orelse "";
        const gpa = p.gpa;

        switch (p.state) {
            .idle => {
                if (!std.mem.eql(u8, status, "OK")) return;
                p.clear();
                // `pw` is what the terminal writes. `password` is the
                // spelling an earlier ghostty used, kept because reading
                // the wrong one costs the whole paste: without a password
                // the follow-up read is refused, and by then the terminal
                // has already replaced the bracketed paste with this event,
                // so there is no text left to fall back to.
                const pw = packet.field("pw") orelse packet.field("password");
                if (pw) |v| p.password = try gpa.dupe(u8, v);
                log.print("paste event; password={}", .{p.password != null});
                p.state = .collecting_paste;
            },

            .collecting_paste => {
                if (std.mem.eql(u8, status, "DATA")) {
                    ccssh.collectAdvertisedMimes(gpa, packet, &p.mimes) catch |e|
                        log.print("undecodable advertisement: {t}", .{e});
                    return;
                }
                if (!std.mem.eql(u8, status, "DONE")) return;

                const idx = ccssh.chooseMime(p.mimes.items) orelse {
                    log.print("no usable MIME type among {d} offered", .{p.mimes.items.len});
                    p.reset();
                    giveUp(io, gpa, env, log, master);
                    return;
                };
                const chosen = p.mimes.items[idx];
                log.print("requesting {s}", .{chosen});
                try sendReadRequest(gpa, chosen, p.password);
                p.mime = try gpa.dupe(u8, chosen);
                p.data.clearRetainingCapacity();
                p.deadline = Io.Clock.awake.now(io).nanoseconds + ccssh.data_response_timeout_ns;
                p.state = .awaiting_data;
            },

            .awaiting_data => {
                // The data response opens with its own OK, which is only an
                // acknowledgement -- the password came with the paste event.
                if (std.mem.eql(u8, status, "OK")) return;

                if (std.mem.eql(u8, status, "DATA")) {
                    if (packet.payload) |chunk|
                        ccssh.appendDecodedChunk(gpa, &p.data, chunk) catch |e|
                            log.print("undecodable chunk: {t}", .{e});
                    return;
                }

                if (std.mem.eql(u8, status, "DONE")) {
                    const mime = p.mime orelse "";
                    // Already decoded, chunk by chunk, as it arrived.
                    const raw = p.data.items;
                    log.print("received {d} bytes of {s}", .{ raw.len, mime });

                    cacheWrite(io, gpa, env, mime, raw) catch |e|
                        log.print("cache write failed: {t}", .{e});

                    if (std.mem.startsWith(u8, ccssh.baseMime(mime), "text/")) {
                        // Text goes in as a real bracketed paste.
                        ccssh.writeAllFd(master, "\x1b[200~") catch {};
                        ccssh.writeAllFd(master, raw) catch {};
                        ccssh.writeAllFd(master, "\x1b[201~") catch {};
                    } else {
                        if (native_os == .macos)
                            loadMacClipboard(io, gpa, raw, mime, log) catch {};
                        // Ctrl+V: the keystroke is what makes Claude Code go
                        // and read the clipboard. A bracketed paste would
                        // just be typed in as text.
                        ccssh.writeAllFd(master, "\x16") catch {};
                    }
                    p.reset();
                    return;
                }

                // EPERM, ENOSYS, EBUSY, EIO, EINVAL -- the terminal will not
                // serve it, so fall back to reading the clipboard locally.
                log.print("terminal refused the read: {s}", .{status});
                p.reset();
                giveUp(io, gpa, env, log, master);
            },
        }
    }
};

/// Abandon the exchange and let Claude Code read the clipboard itself.
///
/// Mode 5522 has already replaced the pasted text with the event, so doing
/// nothing here loses the paste outright. Sending Ctrl+V instead makes Claude
/// Code run its own clipboard read, which reaches the stubs -- and those hand
/// over to the real `xclip` or `wl-paste` when the cache has nothing, so a
/// local paste still lands.
///
/// The cache is invalidated first. Without that, a failure inside the
/// sixty-second window would be answered with the *previous* paste's
/// contents, which is worse than failing.
fn giveUp(
    io: Io,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    log: *const ccssh.Logger,
    master: posix.fd_t,
) void {
    ccssh.Cache.invalidate(io, gpa, env);
    log.print("handing the paste back to claude's own clipboard read", .{});
    ccssh.writeAllFd(master, "\x16") catch {};
}

/// Ask the terminal for one MIME type.
///
/// The requested types go in the *payload*, whitespace-separated and base64
/// encoded -- not in a `mime=` metadata field, which is only how the
/// terminal labels the data coming back. A password is accompanied by
/// `name=`, because a terminal discards a password that arrives without a
/// human-readable name to show.
fn sendReadRequest(gpa: Allocator, mime: []const u8, password: ?[]const u8) !void {
    const m64 = try ccssh.b64EncodeAlloc(gpa, mime);
    defer gpa.free(m64);

    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(gpa);
    try seq.appendSlice(gpa, "\x1b]5522;type=read");
    if (password) |pw| {
        const name64 = try ccssh.b64EncodeAlloc(gpa, ccssh.program_name);
        defer gpa.free(name64);
        try seq.print(gpa, ":name={s}:pw={s}", .{ name64, pw });
    }
    try seq.print(gpa, ";{s}\x1b\\", .{m64});
    ccssh.writeAllFd(posix.STDOUT_FILENO, seq.items) catch {};
}

/// Replace the cache with exactly what this paste produced. Everything else
/// is removed first, so a stale entry from an earlier paste can never be
/// served alongside a fresh one.
fn cacheWrite(
    io: Io,
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    mime: []const u8,
    data: []const u8,
) !void {
    // Store under the base type: the stub looks up `text/plain`, and an
    // entry called `text/plain;charset=utf-8` is one it can never find.
    // The full advertised string still goes on the wire, because that is
    // what the terminal offered us.
    const key = ccssh.baseMime(mime);

    const dirpath = try ccssh.cacheDirPath(io, gpa, env);
    defer gpa.free(dirpath);

    Io.Dir.cwd().createDirPath(io, dirpath) catch {};
    var dir = try Io.Dir.cwd().openDir(io, dirpath, .{ .iterate = true });
    defer dir.close(io);
    dir.setPermissions(io, .fromMode(0o700)) catch {};

    var it = dir.iterate();
    while (try it.next(io)) |e| dir.deleteFile(io, e.name) catch {};

    const name = try ccssh.mimeToFileName(gpa, key);
    defer gpa.free(name);
    try dir.writeFile(io, .{
        .sub_path = name,
        .data = data,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    // Written last: its mtime is what the stub checks, so it must not be
    // fresh before the payload beside it is complete.
    try dir.writeFile(io, .{
        .sub_path = ".ts",
        .data = "",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
}

/// On a Mac remote, Claude Code reads images from the NSPasteboard with
/// osascript and never looks at the xclip cache, so put them there instead.
/// This does overwrite the remote Mac's clipboard, which on a box you are
/// ssh'd into is almost always what you want.
fn loadMacClipboard(
    io: Io,
    gpa: Allocator,
    data: []const u8,
    mime: []const u8,
    log: *const ccssh.Logger,
) !void {
    const base = ccssh.baseMime(mime);
    const flavor: []const u8 =
        if (std.mem.eql(u8, base, "image/png"))
            "\u{ab}class PNGf\u{bb}"
        else if (std.mem.eql(u8, base, "image/jpeg"))
            "\u{ab}class JPEG\u{bb}"
        else if (std.mem.eql(u8, base, "image/tiff"))
            "\u{ab}class TIFF\u{bb}"
        else {
            log.print("no pasteboard flavor for {s}", .{mime});
            return;
        };

    var name_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&name_buf, "/tmp/claude-wrap-paste-{d}.bin", .{sys.getpid()});
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = data,
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    const script = try std.fmt.allocPrint(
        gpa,
        "set the clipboard to (read POSIX file \"{s}\" as {s})",
        .{ path, flavor },
    );
    defer gpa.free(script);

    const res = std.process.run(gpa, io, .{
        .argv = &.{ "osascript", "-e", script },
        // ghostty's password expires at five seconds and we have already
        // spent some of that fetching; three is all this is worth waiting.
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } },
    }) catch |e| {
        log.print("osascript failed: {t}", .{e});
        return;
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    log.print("osascript: {any}", .{res.term});
}

test "reference every declaration so lazy analysis cannot hide a broken one" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Paste);
    std.testing.refAllDecls(Resume);
}
