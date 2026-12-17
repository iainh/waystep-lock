//! Unlocking with a fingerprint (Touch ID, or any reader fprintd drives):
//! a second PAM child, forked at start beside the password's, runs the
//! waystep-lock-fingerprint service (pam_fprintd) again and again until a
//! finger matches, while the password field stays usable. It sends the
//! lock what pam_fprintd says, one packet per message on a socket: a byte
//! for the kind, then the text.
//!
//! The child ends after a match; when the service has no fingerprint
//! module; when the reader wants the password first (a lockout, or the
//! first unlock after boot), which pam_fprintd reports as an error and
//! PAM_AUTHINFO_UNAVAIL; and once the lock has closed its end.

const std = @import("std");
const c = @import("c");

const log = std.log.scoped(.fingerprint);

/// The PAM service: /etc/pam.d/waystep-lock-fingerprint.
const service = "waystep-lock-fingerprint";

/// How long to wait before trying again when pam_fprintd gave up without
/// a word: no reader just now (the lid is closed) or no prints enrolled.
const retry_ms = 10_000;

pub const Kind = enum(u8) { info, err, match };
pub const Message = struct { kind: Kind, text: []const u8 };

pub const Fingerprint = struct {
    /// The lock's end of the socket, or -1 once the child has gone.
    fd: c_int = -1,
    pid: c.pid_t = -1,

    /// Forks the fingerprint child. `close_fds` are the lock's other
    /// descriptors, which the child must not keep open. Returns in the
    /// lock only.
    pub fn spawn(close_fds: []const c_int) !Fingerprint {
        var sv: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_SEQPACKET | c.SOCK_CLOEXEC, 0, &sv) != 0) return error.SocketFailed;
        const pid = c.fork();
        if (pid < 0) {
            _ = c.close(sv[0]);
            _ = c.close(sv[1]);
            return error.ForkFailed;
        }
        if (pid == 0) {
            _ = c.close(sv[0]);
            for (close_fds) |fd| _ = c.close(fd);
            // SIGUSR1 unlocks the lock; it must not end the child.
            var mask: c.sigset_t = undefined;
            _ = c.sigemptyset(&mask);
            _ = c.sigaddset(&mask, c.SIGUSR1);
            _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);
            c._exit(child(sv[1]));
        }
        _ = c.close(sv[1]);
        return .{ .fd = sv[0], .pid = pid };
    }

    /// The next message, once `fd` is readable: null when the child has
    /// gone, which closes `fd`.
    pub fn read(f: *Fingerprint, buf: []u8) ?Message {
        while (true) {
            const n = c.recv(f.fd, buf.ptr, buf.len, 0);
            if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
            if (n > 0) {
                const kind: Kind = switch (buf[0]) {
                    0 => .info,
                    1 => .err,
                    2 => .match,
                    else => break,
                };
                return .{ .kind = kind, .text = buf[1..@intCast(n)] };
            }
            break;
        }
        _ = c.close(f.fd);
        f.fd = -1;
        _ = c.waitpid(f.pid, null, 0);
        return null;
    }

    /// Ends a child still running, so it lets go of the reader now.
    pub fn end(f: *Fingerprint) void {
        if (f.fd < 0) return;
        _ = c.kill(f.pid, c.SIGTERM);
        _ = c.close(f.fd);
        f.fd = -1;
    }
};

fn send(fd: c_int, kind: Kind, text: []const u8) void {
    var buf: [256]u8 = undefined;
    buf[0] = @intFromEnum(kind);
    const n: usize = @min(text.len, buf.len - 1);
    @memcpy(buf[1..][0..n], text[0..n]);
    _ = c.send(fd, &buf, n + 1, c.MSG_NOSIGNAL);
}

/// Whether the lock still has its end open, waiting up to `ms` for it to
/// close. The lock never writes, so anything to read means it has gone.
fn alive(fd: c_int, ms: c_int) bool {
    var p: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    return c.poll(&p, 1, ms) <= 0;
}

/// Passes pam_fprintd's messages to the lock. It never asks for anything,
/// and the conversation has nothing to answer with.
const Conversation = struct {
    fd: c_int,
    /// The kind of the last message in this attempt, if any.
    last: ?Kind = null,

    fn converse(num_msg: c_int, msg: [*c][*c]const c.struct_pam_message, resp: [*c][*c]c.struct_pam_response, data: ?*anyopaque) callconv(.c) c_int {
        const conv: *Conversation = @ptrCast(@alignCast(data));
        if (num_msg <= 0) return c.PAM_CONV_ERR;
        const n: usize = @intCast(num_msg);
        for (0..n) |i| switch (msg[i].*.msg_style) {
            c.PAM_TEXT_INFO, c.PAM_ERROR_MSG => {},
            else => return c.PAM_CONV_ERR,
        };
        const replies: [*c]c.struct_pam_response = @ptrCast(@alignCast(c.calloc(n, @sizeOf(c.struct_pam_response)) orelse return c.PAM_BUF_ERR));
        resp.* = replies;
        for (0..n) |i| {
            const kind: Kind = if (msg[i].*.msg_style == c.PAM_ERROR_MSG) .err else .info;
            send(conv.fd, kind, std.mem.span(msg[i].*.msg));
            conv.last = kind;
        }
        return c.PAM_SUCCESS;
    }
};

/// The child: tries fingerprints until one matches or there is no point.
/// Returns its exit status.
fn child(fd: c_int) u8 {
    const pwd = c.getpwuid(c.getuid()) orelse return 1;
    var conv: Conversation = .{ .fd = fd };
    const pam_conv: c.struct_pam_conv = .{ .conv = Conversation.converse, .appdata_ptr = &conv };
    var handle: ?*c.pam_handle_t = null;
    if (c.pam_start(service, pwd.*.pw_name, &pam_conv, &handle) != c.PAM_SUCCESS) {
        log.err("pam_start failed", .{});
        return 1;
    }
    var status: c_int = c.PAM_AUTH_ERR;
    while (alive(fd, 0)) {
        conv.last = null;
        status = c.pam_authenticate(handle, 0);
        if (status == c.PAM_SUCCESS) {
            send(fd, .match, "");
            break;
        }
        // No pam_fprintd: the service's -auth line found no module.
        if (status == c.PAM_MODULE_UNKNOWN) break;
        const pause: c_int = if (conv.last == null) blk: {
            // pam_fprintd gives up silently, with PAM_AUTHINFO_UNAVAIL,
            // when there is no reader or no print for now. Any other
            // silent failure will not change: no service file, so PAM
            // used its "other" service.
            if (status != c.PAM_AUTHINFO_UNAVAIL) break;
            break :blk retry_ms;
        } else if (status == c.PAM_AUTHINFO_UNAVAIL) blk: {
            // The reader wants the password first, and said so.
            if (conv.last == .err) break;
            // A timeout: try again at once.
            break :blk 0;
        } else 1000;
        if (!alive(fd, pause)) break;
    }
    _ = c.pam_end(handle, status);
    return if (status == c.PAM_SUCCESS) 0 else 1;
}
