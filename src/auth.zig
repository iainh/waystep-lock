//! Checking the password with PAM, as swaylock does: a child process,
//! forked before anything else starts, runs the PAM conversation, so a
//! slow PAM module never stops the screen from drawing. The lock sends it
//! each password through one pipe, the length first, and reads replies
//! back through another, each a kind byte and a length byte, then the
//! text: what PAM says during a check (such as pam_faillock's "The account
//! is locked"), then the answer, 1 for the right password and 0 for a
//! wrong one. The child ends after the first success, or when the lock
//! closes its end of the pipe.

const std = @import("std");
const c = @import("c");
const password = @import("toolkit").lock.password;
const Password = password.Password;
const capacity = password.capacity;

const log = std.log.scoped(.auth);

/// The PAM service: /etc/pam.d/waystep-lock.
const service = "waystep-lock";

pub const Auth = struct {
    /// The lock's ends of the pipes.
    request_fd: c_int,
    reply_fd: c_int,

    /// Forks the PAM child. Returns in the lock only.
    pub fn spawn() !Auth {
        var to_child: [2]c_int = undefined;
        var to_lock: [2]c_int = undefined;
        if (c.pipe2(&to_child, c.O_CLOEXEC) != 0) return error.PipeFailed;
        if (c.pipe2(&to_lock, c.O_CLOEXEC) != 0) return error.PipeFailed;
        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.close(to_child[1]);
            _ = c.close(to_lock[0]);
            // SIGUSR1 unlocks the lock; it must not end the child.
            var mask: c.sigset_t = undefined;
            _ = c.sigemptyset(&mask);
            _ = c.sigaddset(&mask, c.SIGUSR1);
            _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);
            c._exit(child(to_child[0], to_lock[1]));
        }
        _ = c.close(to_child[0]);
        _ = c.close(to_lock[1]);
        return .{ .request_fd = to_child[1], .reply_fd = to_lock[0] };
    }

    /// Sends `pw` to be checked. The answer arrives on `reply_fd`.
    pub fn request(a: *const Auth, pw: *const Password) bool {
        return writeRequest(a.request_fd, pw.withZero());
    }

    /// The next reply, once `reply_fd` is readable, its text in `buf`:
    /// null when the child has gone.
    pub fn reply(a: *const Auth, buf: *[255]u8) ?Reply {
        return readReply(a.reply_fd, buf);
    }
};

/// What the child says: something PAM said, or the answer.
pub const Reply = union(enum) { message: []const u8, answer: bool };

const kind_no = 0;
const kind_yes = 1;
const kind_message = 2;

/// One reply in one write, short enough to be atomic on a pipe.
fn writeReply(fd: c_int, kind: u8, text: []const u8) bool {
    var b: [257]u8 = undefined;
    const n: usize = @min(text.len, 255);
    b[0] = kind;
    b[1] = @intCast(n);
    @memcpy(b[2..][0..n], text[0..n]);
    return writeFull(fd, b[0 .. n + 2]);
}

fn readReply(fd: c_int, buf: *[255]u8) ?Reply {
    var head: [2]u8 = undefined;
    if (!readFull(fd, &head)) return null;
    const text = buf[0..head[1]];
    if (!readFull(fd, text)) return null;
    return switch (head[0]) {
        kind_no => .{ .answer = false },
        kind_yes => .{ .answer = true },
        kind_message => .{ .message = text },
        else => null,
    };
}

fn writeRequest(fd: c_int, data: []const u8) bool {
    const size: usize = data.len;
    return writeFull(fd, std.mem.asBytes(&size)) and writeFull(fd, data);
}

/// Reads a request into `pw`: the password and its terminating zero.
/// Returns false at the end of the pipe or on a malformed request.
fn readRequest(fd: c_int, pw: *Password) bool {
    var size: usize = 0;
    if (!readFull(fd, std.mem.asBytes(&size))) return false;
    if (size == 0 or size > capacity + 1) return false;
    pw.clear();
    if (!readFull(fd, pw.buf[0..size])) return false;
    pw.len = size - 1;
    return pw.buf[pw.len] == 0;
}

fn readFull(fd: c_int, buf: []u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.read(fd, buf[off..].ptr, buf.len - off);
        if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn writeFull(fd: c_int, buf: []const u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.write(fd, buf[off..].ptr, buf.len - off);
        if (n < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// What the conversation answers PAM's password prompt with: the
/// password once, then nothing. What PAM says goes to the lock.
const Conversation = struct {
    reply_fd: c_int,
    password: ?[*:0]const u8 = null,

    fn converse(num_msg: c_int, msg: [*c][*c]const c.struct_pam_message, resp: [*c][*c]c.struct_pam_response, data: ?*anyopaque) callconv(.c) c_int {
        const conv: *Conversation = @ptrCast(@alignCast(data));
        if (num_msg <= 0) return c.PAM_CONV_ERR;
        const n: usize = @intCast(num_msg);
        const replies: [*c]c.struct_pam_response = @ptrCast(@alignCast(c.calloc(n, @sizeOf(c.struct_pam_response)) orelse return c.PAM_BUF_ERR));
        resp.* = replies;
        for (0..n) |i| switch (msg[i].*.msg_style) {
            c.PAM_PROMPT_ECHO_OFF, c.PAM_PROMPT_ECHO_ON => {
                // pam_systemd_home asks again after a wrong password; the
                // conversation ends instead, as swaylock's does.
                const pw = conv.password orelse return c.PAM_ABORT;
                // PAM clears and frees its copy.
                replies[i].resp = c.strdup(pw) orelse return c.PAM_BUF_ERR;
                conv.password = null;
            },
            c.PAM_ERROR_MSG, c.PAM_TEXT_INFO => _ = writeReply(conv.reply_fd, kind_message, std.mem.span(msg[i].*.msg)),
            else => {},
        };
        return c.PAM_SUCCESS;
    }
};

/// The child: answers requests until a password is right or the lock
/// goes away. Returns its exit status.
fn child(request_fd: c_int, reply_fd: c_int) u8 {
    const pwd = c.getpwuid(c.getuid()) orelse {
        log.err("cannot find the user's name", .{});
        return 1;
    };
    var conv: Conversation = .{ .reply_fd = reply_fd };
    const pam_conv: c.struct_pam_conv = .{ .conv = Conversation.converse, .appdata_ptr = &conv };
    var handle: ?*c.pam_handle_t = null;
    if (c.pam_start(service, pwd.*.pw_name, &pam_conv, &handle) != c.PAM_SUCCESS) {
        log.err("pam_start failed", .{});
        return 1;
    }
    var pw = Password.init() catch return 1;
    defer pw.deinit();
    var status: c_int = c.PAM_AUTH_ERR;
    while (readRequest(request_fd, &pw)) {
        conv.password = @ptrCast(pw.withZero().ptr);
        status = c.pam_authenticate(handle, 0);
        conv.password = null;
        pw.clear();
        const ok = status == c.PAM_SUCCESS;
        if (!ok) log.err("pam_authenticate failed: {s}", .{std.mem.span(c.pam_strerror(handle, status))});
        if (!writeReply(reply_fd, if (ok) kind_yes else kind_no, "")) break;
        // Requests queued after a success are not checked.
        if (ok) break;
    }
    if (status == c.PAM_SUCCESS) _ = c.pam_setcred(handle, c.PAM_REFRESH_CRED);
    _ = c.pam_end(handle, status);
    return if (status == c.PAM_SUCCESS) 0 else 1;
}

test "a request carries the password and its zero, and nothing longer is read" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    var sent = try Password.init();
    defer sent.deinit();
    sent.insert("pässword");
    try std.testing.expect(writeRequest(fds[1], sent.withZero()));
    // Too long for the buffer: refused, not read past the page.
    const huge: usize = capacity + 2;
    try std.testing.expect(writeFull(fds[1], std.mem.asBytes(&huge)));
    _ = c.close(fds[1]);

    var got = try Password.init();
    defer got.deinit();
    try std.testing.expect(readRequest(fds[0], &got));
    try std.testing.expectEqualStrings("pässword", got.bytes());
    try std.testing.expect(!readRequest(fds[0], &got));
}

test "PAM's messages arrive whole and in order before the answer" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.pipe(&fds));
    defer _ = c.close(fds[0]);
    try std.testing.expect(writeReply(fds[1], kind_message, "The account is locked due to 3 failed logins."));
    // Longer than a reply holds: cut to 255 bytes, not run into the next.
    const long: [300]u8 = @splat('x');
    try std.testing.expect(writeReply(fds[1], kind_message, &long));
    try std.testing.expect(writeReply(fds[1], kind_no, ""));
    _ = c.close(fds[1]);

    var buf: [255]u8 = undefined;
    try std.testing.expectEqualStrings("The account is locked due to 3 failed logins.", readReply(fds[0], &buf).?.message);
    try std.testing.expectEqual(@as(usize, 255), readReply(fds[0], &buf).?.message.len);
    try std.testing.expectEqual(Reply{ .answer = false }, readReply(fds[0], &buf).?);
    try std.testing.expect(readReply(fds[0], &buf) == null);
}
