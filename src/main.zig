//! waystep-lock: WayStep's screen locker. It locks the session with
//! ext-session-lock-v1, shows the current workspace background blurred on
//! every output under a panel with a password field and an Unlock button,
//! and checks the password with PAM in a child process, as swaylock does.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const lock_mod = toolkit.lock.display;
const Lock = lock_mod.Display;
const Password = toolkit.lock.password.Password;
const Auth = @import("auth.zig").Auth;
const Fingerprint = @import("fingerprint.zig").Fingerprint;
const panel_mod = @import("panel.zig");
const Panel = panel_mod.Panel;
const Store = toolkit.store.Store;
const background = toolkit.lock.background;
const Background = background.Background;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.waystep_lock);

/// The password is cleared after this many seconds without typing.
const clear_after = 10;
/// The panel hides after this many seconds without input.
const hide_after = 15;

const App = struct {
    lock: *Lock,
    panel: Panel,
    pw: Password,
    auth: Auth,
    finger: Fingerprint,
    back: Background,
    /// Background renders may start: not before daemonizing, since a fork
    /// keeps only the thread that forks.
    rendering: bool = false,
    wake_fd: c_int,
    clear_fd: c_int,
    hide_fd: c_int,
    signal_fd: c_int,

    /// Input: the panel shows, and hides again `hide_after` seconds after
    /// the last input.
    fn wake(app: *App) void {
        app.lock.setAlpha(.panel, 1);
        var spec = std.mem.zeroes(c.struct_itimerspec);
        spec.it_value.tv_sec = hide_after;
        _ = c.timerfd_settime(app.hide_fd, 0, &spec, null);
    }

    fn canSubmit(app: *const App) bool {
        return app.pw.len > 0 and !app.panel.checking and app.auth.request_fd >= 0;
    }

    fn submit(app: *App) void {
        if (!app.canSubmit()) return;
        app.panel.wrong = false;
        app.panel.said_len = 0;
        if (app.auth.request(&app.pw)) {
            app.panel.checking = true;
        } else app.authGone();
        app.pw.clear();
        app.panel.sync(&app.pw);
        app.armClear(false);
        app.lock.redraw();
    }

    /// Shows the password field in place of the fingerprint's prompt.
    fn usePassword(app: *App) void {
        if (app.panel.trouble != null) return;
        app.panel.use_password = true;
        app.lock.redraw();
    }

    /// The PAM child is gone: no password can be checked, but the screen
    /// stays locked.
    fn authGone(app: *App) void {
        app.panel.checking = false;
        app.panel.trouble = "Cannot check passwords.";
        if (app.auth.request_fd >= 0) _ = c.close(app.auth.request_fd);
        if (app.auth.reply_fd >= 0) _ = c.close(app.auth.reply_fd);
        app.auth.request_fd = -1;
        app.auth.reply_fd = -1;
        app.lock.redraw();
    }

    fn armClear(app: *App, on: bool) void {
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (on) spec.it_value.tv_sec = clear_after;
        _ = c.timerfd_settime(app.clear_fd, 0, &spec, null);
    }

    fn key(app: *App, sym: u32, mods: lock_mod.Mods, utf8: []const u8) void {
        const pw = &app.pw;
        switch (sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => return if (app.panel.showsField()) app.submit() else app.usePassword(),
            c.XKB_KEY_Escape => pw.clear(),
            c.XKB_KEY_BackSpace => if (mods.ctrl) pw.clear() else pw.backspace(),
            c.XKB_KEY_Delete, c.XKB_KEY_KP_Delete => pw.deleteForward(),
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left => pw.left(),
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right => pw.right(),
            c.XKB_KEY_Home, c.XKB_KEY_KP_Home => pw.home(),
            c.XKB_KEY_End, c.XKB_KEY_KP_End => pw.end(),
            else => {
                if (mods.ctrl) {
                    if (sym == c.XKB_KEY_u or sym == c.XKB_KEY_U) pw.clear() else return;
                } else {
                    if (utf8.len == 0 or utf8[0] < 0x20 or utf8[0] == 0x7f) return;
                    pw.insert(utf8);
                    app.panel.use_password = true;
                    app.panel.wrong = false;
                }
            },
        }
        app.panel.sync(pw);
        app.armClear(pw.len > 0);
        app.lock.redraw();
    }

    // ---- Lock.Handler ----

    fn size(ctx: *anyopaque) [2]i32 {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.panel.size();
    }

    fn paint(ctx: *anyopaque, pt: *toolkit.ui.Paint) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.panel.ui;
        u.begin(.none, pt.surface());
        _ = app.panel.pass(app.canSubmit());
        u.end();
        u.changed = false;
    }

    fn input(ctx: *anyopaque, ev: lock_mod.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.panel.ui;
        const hidden = app.lock.alphaOf(.panel) == 0;
        switch (ev) {
            .motion, .press, .key => app.wake(),
            else => {},
        }
        const e: toolkit.ui.Event = switch (ev) {
            .enter => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            .motion => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            // A click on the hidden panel only shows it.
            .press => |p| if (hidden) return else .{ .press = .{ .button = p.button, .time = p.time } },
            .leave => blk: {
                u.pointer = .{ .x = -1, .y = -1 };
                break :blk .motion;
            },
            .release => |b| .{ .release = b },
            .key => |k| {
                // Return on the hidden panel only shows it.
                if (hidden and (k.sym == c.XKB_KEY_Return or k.sym == c.XKB_KEY_KP_Enter)) return;
                return app.key(k.sym, k.mods, k.utf8);
            },
            .modifiers => {
                const caps = app.lock.capsLock();
                const layout = app.lock.layoutName();
                const same_layout = if (layout) |l| (if (app.panel.layout) |o| std.mem.eql(u8, l, o) else false) else app.panel.layout == null;
                if (caps != app.panel.caps_lock or !same_layout) {
                    app.panel.caps_lock = caps;
                    app.panel.layout = layout;
                    app.lock.redraw();
                }
                return;
            },
        };
        u.begin(e, null);
        switch (app.panel.pass(app.canSubmit())) {
            .none => {},
            .submit => app.submit(),
            .use_password => app.usePassword(),
            .place_cursor => |i| {
                app.pw.setCursorChar(i);
                app.panel.sync(&app.pw);
            },
        }
        u.end();
        app.lock.setCursor(u.cursor);
        if (u.changed or e != .motion) app.lock.redraw();
        u.changed = false;
    }

    fn outputs(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.lock.redraw();
        if (app.rendering) app.requestBackground();
    }

    fn requestBackground(app: *App) void {
        var areas: std.ArrayList(background.Area) = .empty;
        defer areas.deinit(gpa);
        for (app.lock.outputs.items) |o| {
            if (!o.configured or o.width <= 0 or o.height <= 0) continue;
            areas.append(gpa, .{ .id = o.name, .x = o.x, .y = o.y, .w = o.width, .h = o.height }) catch return;
        }
        app.back.request(areas.items);
    }

    // ---- watches ----

    fn onWake(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.wake_fd, &n, 8);
        var results = app.back.take() orelse return;
        defer results.deinit(gpa);
        for (results.items) |r| {
            const o = for (app.lock.outputs.items) |o| {
                if (o.name == r.id) break o;
            } else {
                r.image.deinit(gpa);
                continue;
            };
            if (o.blurred) |old| old.deinit(gpa);
            o.blurred = r.image;
            app.lock.showBackground(o);
        }
    }

    fn onReply(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var buf: [255]u8 = undefined;
        const ok = switch (app.auth.reply(&buf) orelse return app.authGone()) {
            // Kept for the status line once the answer comes.
            .message => |m| return app.panel.addSaid(m),
            .answer => |ok| ok,
        };
        app.panel.checking = false;
        if (ok) return app.lock.stop();
        app.panel.wrong = true;
        app.panel.failed += 1;
        app.lock.redraw();
    }

    /// The fingerprint child: a match unlocks; a complaint shows the
    /// panel, an instruction only changes it.
    fn onFinger(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var buf: [256]u8 = undefined;
        const m = app.finger.read(&buf) orelse {
            app.panel.fingerGone();
            return app.lock.redraw();
        };
        switch (m.kind) {
            .match => app.lock.stop(),
            .info, .err => {
                if (!app.panel.setFinger(m.text, m.kind == .err)) return;
                if (m.kind == .err) app.wake();
                app.lock.redraw();
            },
        }
    }

    fn onClear(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.clear_fd, &n, 8);
        app.pw.clear();
        app.panel.sync(&app.pw);
        app.lock.redraw();
    }

    /// No input for `hide_after` seconds: the panel hides, taking the
    /// password with it, unless a check is running.
    fn onHide(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(app.hide_fd, &n, 8);
        if (app.panel.checking) return app.wake();
        app.pw.clear();
        app.panel.sync(&app.pw);
        app.armClear(false);
        app.panel.use_password = false;
        app.lock.setAlpha(.panel, 0);
    }

    /// SIGUSR1: unlock without a password.
    fn onSignal(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var info: c.struct_signalfd_siginfo = undefined;
        _ = c.read(app.signal_fd, &info, @sizeOf(c.struct_signalfd_siginfo));
        app.lock.stop();
    }
};

/// Who is locked out: the full name from the password database's GECOS
/// field, else the login name.
fn userName() []const u8 {
    const pwd = c.getpwuid(c.getuid()) orelse return "";
    if (pwd.*.pw_gecos != null) {
        const gecos = std.mem.span(pwd.*.pw_gecos);
        const full = gecos[0 .. std.mem.indexOfScalar(u8, gecos, ',') orelse gecos.len];
        if (full.len > 0) return gpa.dupe(u8, full) catch "";
    }
    return gpa.dupe(u8, std.mem.span(pwd.*.pw_name)) catch "";
}

/// The desktop's font from GTK's settings, as the control centre uses;
/// else WINGs' default.
fn fontConfig(store: *Store) toolkit.ui.FontConfig {
    return toolkit.gtk_settings.fontConfig(gpa, store.io, store.env, store.home()) orelse .{};
}

/// The pictures at the top of the panel, from where the build installed
/// them; a missing one is left out.
fn loadArt() panel_mod.Art {
    return .{ .fingerprint = picture("fingerprint.svg"), .padlock = picture("padlock.svg") };
}

fn picture(name: []const u8) ?*toolkit.raster.Image {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ build_options.artdir, name }, 0) catch return null;
    // Large enough to stay sharp on a 3x output.
    return toolkit.raster.loadImage(gpa, path, .{ .svg_size = 256 }) catch |e| {
        log.warn("cannot load {s}: {t}", .{ path, e });
        return null;
    };
}

/// Forks; the parent exits once the child has its own session, as
/// swaylock's daemonize does.
fn daemonize() void {
    const pid = c.fork();
    if (pid < 0) {
        log.err("cannot fork into the background", .{});
        return;
    }
    if (pid > 0) c._exit(0);
    _ = c.setsid();
    _ = c.chdir("/");
    const devnull = c.open("/dev/null", c.O_RDWR);
    if (devnull >= 0) {
        _ = c.dup2(devnull, 1);
        _ = c.dup2(devnull, 2);
        _ = c.close(devnull);
    }
}

fn usage(code: u8) u8 {
    std.debug.print(
        \\Usage: waystep-lock [-f] [--ready-fd N]
        \\
        \\Locks the screen until your password is typed.
        \\
        \\  -f, --daemonize   Go into the background once the screen is locked.
        \\  --ready-fd N      Write a newline to file descriptor N once locked.
        \\  -v, --version     Print the version.
        \\  -h, --help        Print this help.
        \\
        \\SIGUSR1 unlocks without a password.
        \\
    , .{});
    return code;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var daemon = false;
    var ready_fd: c_int = -1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const eql = std.mem.eql;
        if (eql(u8, a, "-f") or eql(u8, a, "--daemonize")) {
            daemon = true;
        } else if (eql(u8, a, "--ready-fd") and i + 1 < args.len) {
            i += 1;
            ready_fd = std.fmt.parseInt(c_int, args[i], 10) catch return usage(1);
        } else if (eql(u8, a, "-v") or eql(u8, a, "--version")) {
            std.debug.print("waystep-lock {s}\n", .{build_options.version});
            return 0;
        } else if (eql(u8, a, "-h") or eql(u8, a, "--help")) {
            return usage(0);
        } else return usage(1);
    }
    if (c.getuid() != c.geteuid() or c.getgid() != c.getegid()) {
        std.debug.print("waystep-lock: refusing to run setuid or setgid\n", .{});
        return 1;
    }
    return run(init, daemon, ready_fd) catch |e| {
        std.debug.print("waystep-lock: {t}\n", .{e});
        return 1;
    };
}

fn run(init: std.process.Init, daemon: bool, ready_fd: c_int) !u8 {
    // The PAM children first, before anything else is set up. Without
    // the fingerprint one, the password still unlocks.
    const auth = try Auth.spawn();
    const finger = Fingerprint.spawn(&.{ auth.request_fd, auth.reply_fd }) catch |e| blk: {
        log.err("cannot start the fingerprint check: {t}", .{e});
        break :blk Fingerprint{};
    };

    // SIGUSR1 arrives through a file descriptor. Blocked before any
    // thread starts, so every thread has it blocked.
    var mask: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    _ = c.sigaddset(&mask, c.SIGUSR1);
    _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);

    toolkit.proplist.setCaseSensitive(false);
    const app = try gpa.create(App);
    var store = Store.init(gpa, init.io, init.environ_map, .{ .prog = "waystep-lock", .version = build_options.version, .pkgdatadir = build_options.pkgdatadir, .pkgconfdir = build_options.pkgconfdir });
    const lib = try gpa.create(toolkit.font.Library);
    lib.* = try toolkit.font.Library.init(gpa, .{});
    app.* = .{
        .lock = undefined,
        .panel = try Panel.init(lib, fontConfig(&store), userName()),
        .pw = try Password.init(),
        .auth = auth,
        .finger = finger,
        .back = undefined,
        .wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK),
        .clear_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .hide_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        .signal_fd = c.signalfd(-1, &mask, c.SFD_CLOEXEC | c.SFD_NONBLOCK),
    };
    app.panel.ui.theme.palette = .withAccent(toolkit.ui.readAccent(gpa, init.io, init.environ_map));
    app.back.init(&store, app.wake_fd);
    defer app.pw.deinit();
    // Lets go of the reader as soon as the lock ends, however it ends.
    defer app.finger.end();

    app.lock = try Lock.connect(.{ .ctx = app, .size = App.size, .paint = App.paint, .input = App.input, .outputs = App.outputs });
    app.lock.colour = app.back.colour;
    // The panel shows at the first input.
    app.lock.setAlpha(.panel, 0);
    if (app.lock.outputs.items.len == 0) return error.NoOutputs;
    try app.lock.lockSession();

    if (ready_fd >= 0) {
        _ = c.write(ready_fd, "\n", 1);
        _ = c.close(ready_fd);
    }
    if (daemon) daemonize();
    // After the fork, as librsvg may start threads, and before the panel
    // first shows.
    app.panel.art = loadArt();
    app.rendering = true;
    app.requestBackground();

    const watches = [_]Lock.Watch{
        .{ .fd = &app.wake_fd, .ready = App.onWake },
        .{ .fd = &app.auth.reply_fd, .ready = App.onReply },
        .{ .fd = &app.finger.fd, .ready = App.onFinger },
        .{ .fd = &app.clear_fd, .ready = App.onClear },
        .{ .fd = &app.hide_fd, .ready = App.onHide },
        .{ .fd = &app.signal_fd, .ready = App.onSignal },
    };
    return switch (app.lock.run(&watches)) {
        .stopped => blk: {
            app.lock.unlock();
            break :blk 0;
        },
        .finished => blk: {
            log.err("the compositor ended the lock", .{});
            break :blk 1;
        },
        .disconnected => 2,
    };
}

test {
    _ = @import("auth.zig");
    _ = @import("fingerprint.zig");
    _ = @import("panel.zig");
}
