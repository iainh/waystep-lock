//! The Wayland side of the lock: the session lock (ext-session-lock-v1),
//! one lock surface per output, the seat, and the poll loop.
//!
//! Each lock surface shows the background as a small buffer that the
//! compositor enlarges to the output (viewporter), and the panel as a
//! subsurface centred on it. The panel is painted in logical pixels and
//! shown at the output's scale the way the control centre shows its
//! window: each logical pixel becomes the device pixels it covers, then
//! text and lines are drawn again at device pixels. Every output shows
//! the same panel; the pointer's position is given relative to the panel
//! of the output it is on.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const font = toolkit.font;
const Blurred = @import("blur.zig").Blurred;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.lock);

pub const Mods = toolkit.widgets.Mods;

pub const Input = union(enum) {
    /// The pointer came onto a surface, relative to the panel. Not the
    /// user's doing: it happens when a surface appears under the pointer.
    enter: struct { x: i32, y: i32 },
    /// The pointer moved, relative to the panel.
    motion: struct { x: i32, y: i32 },
    leave,
    press: struct { button: u32, time: u32 },
    release: u32,
    key: struct { sym: u32, mods: Mods, utf8: []const u8 },
    /// Caps Lock or the keyboard layout may have changed.
    modifiers,
};

/// What a paint draws into: the panel's logical canvas.
pub const Frame = struct {
    cv: font.Canvas,

    /// The widgets' `image`, unused: the panel shows no pictures.
    pub fn image(_: *Frame, _: font.Canvas, _: *toolkit.raster.Image, _: i32, _: i32, _: i32, _: i32) void {}
};

/// What the lock tells the application.
pub const Handler = struct {
    ctx: *anyopaque,
    /// The panel's size in logical pixels.
    size: *const fn (ctx: *anyopaque) [2]i32,
    paint: *const fn (ctx: *anyopaque, frame: *Frame) void,
    input: *const fn (ctx: *anyopaque, ev: Input) void,
    /// Outputs came, went, moved or changed size.
    outputs: *const fn (ctx: *anyopaque) void,
};

const Buffer = struct {
    wl: ?*c.struct_wl_buffer = null,
    data: []u8 = &.{},
    width: i32 = 0,
    height: i32 = 0,
    busy: bool = false,

    fn destroy(b: *Buffer) void {
        if (b.wl) |w| {
            c.wl_buffer_destroy(w);
            _ = c.munmap(b.data.ptr, b.data.len);
        }
        b.* = .{};
    }

    const listener: c.struct_wl_buffer_listener = .{ .release = onRelease };

    fn onRelease(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
        const b: *Buffer = @ptrCast(@alignCast(data));
        b.busy = false;
    }
};

/// A free buffer of the size from `bufs`, made when needed; null while
/// the compositor holds all of them.
fn pick(shm: *c.struct_wl_shm, bufs: []Buffer, width: i32, height: i32) ?*Buffer {
    for (bufs) |*b| {
        if (b.busy) continue;
        if (b.wl != null and (b.width != width or b.height != height)) b.destroy();
        if (b.wl == null) {
            const size: usize = @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
            const fd = c.memfd_create("waystep-lock", c.MFD_CLOEXEC);
            if (fd < 0) return null;
            defer _ = c.close(fd);
            if (c.ftruncate(fd, @intCast(size)) != 0) return null;
            const p = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
            if (p == c.MAP_FAILED) return null;
            const pool = c.wl_shm_create_pool(shm, fd, @intCast(size));
            defer c.wl_shm_pool_destroy(pool);
            b.wl = c.wl_shm_pool_create_buffer(pool, 0, width, height, width * 4, c.WL_SHM_FORMAT_XRGB8888);
            _ = c.wl_buffer_add_listener(b.wl, &Buffer.listener, b);
            b.data = @as([*]u8, @ptrCast(p))[0..size];
            b.width = width;
            b.height = height;
        }
        return b;
    }
    return null;
}

pub const Output = struct {
    lock: *Lock,
    /// The wl_output global's name, which identifies the output.
    name: u32,
    wl: *c.struct_wl_output,
    xdg: ?*c.struct_zxdg_output_v1 = null,
    /// The position in the layout, from xdg-output.
    x: i32 = 0,
    y: i32 = 0,

    surface: ?*c.struct_wl_surface = null,
    lock_surface: ?*c.struct_ext_session_lock_surface_v1 = null,
    viewport: ?*c.struct_wp_viewport = null,
    fractional: ?*c.struct_wp_fractional_scale_v1 = null,
    panel: ?*c.struct_wl_surface = null,
    subsurface: ?*c.struct_wl_subsurface = null,
    panel_viewport: ?*c.struct_wp_viewport = null,
    panel_pos: [2]i32 = .{ std.math.minInt(i32), 0 },

    /// The size the lock surface was configured to, logical pixels.
    width: i32 = 0,
    height: i32 = 0,
    configured: bool = false,
    /// A background buffer has been committed, so the surface is mapped.
    shown: bool = false,
    /// The preferred scale, in 120ths.
    scale120: u32 = 120,
    /// The panel needs painting, and the background showing again.
    dirty: bool = true,
    back_dirty: bool = true,
    /// The blurred background, once rendered; else the plain colour.
    blurred: ?Blurred = null,
    back_bufs: [2]Buffer = .{ .{}, .{} },
    panel_bufs: [2]Buffer = .{ .{}, .{} },

    pub fn scale(o: *const Output) f32 {
        return @as(f32, @floatFromInt(o.scale120)) / 120;
    }

    fn destroy(o: *Output) void {
        for (&o.back_bufs) |*b| b.destroy();
        for (&o.panel_bufs) |*b| b.destroy();
        if (o.lock_surface) |s| c.ext_session_lock_surface_v1_destroy(s);
        if (o.fractional) |f| c.wp_fractional_scale_v1_destroy(f);
        if (o.panel_viewport) |v| c.wp_viewport_destroy(v);
        if (o.viewport) |v| c.wp_viewport_destroy(v);
        if (o.subsurface) |s| c.wl_subsurface_destroy(s);
        if (o.panel) |s| c.wl_surface_destroy(s);
        if (o.surface) |s| c.wl_surface_destroy(s);
        if (o.xdg) |x| c.zxdg_output_v1_destroy(x);
        if (c.wl_proxy_get_version(@ptrCast(o.wl)) >= 3) c.wl_output_release(o.wl) else c.wl_output_destroy(o.wl);
        if (o.blurred) |b| b.deinit(gpa);
        gpa.destroy(o);
    }
};

pub const Lock = struct {
    display: *c.struct_wl_display,
    registry: *c.struct_wl_registry,
    compositor: ?*c.struct_wl_compositor = null,
    subcompositor: ?*c.struct_wl_subcompositor = null,
    shm: ?*c.struct_wl_shm = null,
    seat: ?*c.struct_wl_seat = null,
    lock_manager: ?*c.struct_ext_session_lock_manager_v1 = null,
    viewporter: ?*c.struct_wp_viewporter = null,
    fractional_manager: ?*c.struct_wp_fractional_scale_manager_v1 = null,
    cursor_shape_manager: ?*c.struct_wp_cursor_shape_manager_v1 = null,
    xdg_output_manager: ?*c.struct_zxdg_output_manager_v1 = null,

    session: ?*c.struct_ext_session_lock_v1 = null,
    locked: bool = false,
    /// The compositor refused the lock or ended it.
    finished: bool = false,
    running: bool = true,
    outputs: std.ArrayList(*Output) = .empty,
    /// The background until the blurred one is ready, XRGB8888.
    colour: u32 = 0xff303030,
    /// The panel shows (see `showPanel`).
    panel_visible: bool = false,

    pointer: ?*c.struct_wl_pointer = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
    /// The output the pointer is on, and whether it is over the panel.
    pointer_output: ?*Output = null,
    pointer_on_panel: bool = false,
    /// Where the pointer was last, in the layout, to tell an enter caused
    /// by moving the pointer from one caused by a surface appearing or
    /// going under it.
    pointer_at: ?[2]i32 = null,
    xkb: ?*c.struct_xkb_context = null,
    keymap: ?*c.struct_xkb_keymap = null,
    xkb_state: ?*c.struct_xkb_state = null,
    mods: Mods = .{},

    /// Key repeat: the timer, the key held and the rate.
    repeat_fd: c_int = -1,
    repeat_key: u32 = 0,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    handler: Handler,

    /// Connects and finds what locking needs. Nothing is locked yet.
    pub fn connect(handler: Handler) !*Lock {
        const display = c.wl_display_connect(null) orelse return error.NoWaylandDisplay;
        const l = try gpa.create(Lock);
        l.* = .{
            .display = display,
            .registry = c.wl_display_get_registry(display) orelse return error.NoRegistry,
            .handler = handler,
        };
        _ = c.wl_registry_add_listener(l.registry, &registry_listener, l);
        if (c.wl_display_roundtrip(display) < 0) return error.ConnectionFailed;
        if (l.lock_manager == null) return error.NoSessionLock;
        if (l.compositor == null or l.subcompositor == null or l.shm == null or l.viewporter == null) return error.MissingGlobals;
        // Outputs may come before the xdg-output manager.
        for (l.outputs.items) |o| l.watchOutput(o);
        l.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
        l.repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        if (c.wl_display_roundtrip(display) < 0) return error.ConnectionFailed;
        return l;
    }

    /// Locks the session and waits until the compositor says it is
    /// locked.
    pub fn lockSession(l: *Lock) !void {
        l.session = c.ext_session_lock_manager_v1_lock(l.lock_manager.?) orelse return error.OutOfMemory;
        _ = c.ext_session_lock_v1_add_listener(l.session.?, &session_listener, l);
        for (l.outputs.items) |o| l.createSurface(o);
        while (!l.locked and !l.finished) {
            if (c.wl_display_dispatch(l.display) < 0) return error.ConnectionFailed;
        }
        if (l.finished) return error.LockRefused;
    }

    /// Unlocks the session.
    pub fn unlock(l: *Lock) void {
        const s = l.session orelse return;
        c.ext_session_lock_v1_unlock_and_destroy(s);
        l.session = null;
        _ = c.wl_display_roundtrip(l.display);
    }

    /// Makes `run` return.
    pub fn stop(l: *Lock) void {
        l.running = false;
    }

    /// Paints every output's panel again.
    pub fn redraw(l: *Lock) void {
        for (l.outputs.items) |o| o.dirty = true;
    }

    /// Shows or hides the panel on every output. A hidden panel's surface
    /// has no buffer, so only the background shows.
    pub fn showPanel(l: *Lock, visible: bool) void {
        if (visible == l.panel_visible) return;
        l.panel_visible = visible;
        for (l.outputs.items) |o| {
            if (visible) {
                o.dirty = true;
            } else if (o.panel) |p| {
                c.wl_surface_attach(p, null, 0, 0);
                c.wl_surface_commit(p);
            }
        }
    }

    /// Shows `o`'s background again, as after it was rendered.
    pub fn showBackground(_: *Lock, o: *Output) void {
        o.back_dirty = true;
    }

    /// Whether Caps Lock is on.
    pub fn capsLock(l: *const Lock) bool {
        const st = l.xkb_state orelse return false;
        return c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_LOCKED) > 0;
    }

    /// The keyboard layout in use, when there is more than one.
    pub fn layoutName(l: *const Lock) ?[]const u8 {
        const km = l.keymap orelse return null;
        const st = l.xkb_state orelse return null;
        const n = c.xkb_keymap_num_layouts(km);
        if (n < 2) return null;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (c.xkb_state_layout_index_is_active(st, i, c.XKB_STATE_LAYOUT_EFFECTIVE) > 0) {
                const name = c.xkb_keymap_layout_get_name(km, i);
                return if (name != null) std.mem.span(name) else null;
            }
        }
        return null;
    }

    /// A file descriptor polled with the display's. `fd` is read on every
    /// pass, so the owner may close it and set it to -1. `ready` reads it.
    pub const Watch = struct { fd: *const c_int, ready: *const fn (ctx: *anyopaque) void };

    pub const Ending = enum { stopped, finished, disconnected };

    /// Shows the outputs and handles events until `stop` is called, the
    /// compositor ends the lock, or the connection is lost.
    pub fn run(l: *Lock, watches: []const Watch) Ending {
        var fds: [10]c.struct_pollfd = undefined;
        std.debug.assert(watches.len + 2 <= fds.len);
        while (l.running) {
            if (l.finished) return .finished;
            for (l.outputs.items) |o| {
                if (!o.configured) continue;
                if (o.back_dirty) l.drawBackground(o);
                if (o.dirty and o.shown and l.panel_visible) l.paintPanel(o);
            }
            while (c.wl_display_prepare_read(l.display) != 0) {
                if (c.wl_display_dispatch_pending(l.display) < 0) return .disconnected;
            }
            _ = c.wl_display_flush(l.display);
            fds[0] = .{ .fd = c.wl_display_get_fd(l.display), .events = c.POLLIN, .revents = 0 };
            fds[1] = .{ .fd = l.repeat_fd, .events = c.POLLIN, .revents = 0 };
            for (watches, 2..) |wa, i| fds[i] = .{ .fd = wa.fd.*, .events = c.POLLIN, .revents = 0 };
            const n = c.poll(&fds, @intCast(watches.len + 2), -1);
            if (n < 0) {
                c.wl_display_cancel_read(l.display);
                if (std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
                return .disconnected;
            }
            if (fds[0].revents & c.POLLIN != 0) {
                if (c.wl_display_read_events(l.display) != 0) return .disconnected;
            } else c.wl_display_cancel_read(l.display);
            if (fds[0].revents & (c.POLLERR | c.POLLHUP) != 0) return .disconnected;
            if (c.wl_display_dispatch_pending(l.display) < 0) return .disconnected;
            if (fds[1].revents & c.POLLIN != 0) l.repeatFired();
            for (watches, 2..) |wa, i| {
                if (fds[i].revents & (c.POLLIN | c.POLLHUP | c.POLLERR) != 0) wa.ready(l.handler.ctx);
            }
        }
        return .stopped;
    }

    // ---- outputs and their surfaces ----

    fn watchOutput(l: *Lock, o: *Output) void {
        const m = l.xdg_output_manager orelse return;
        if (o.xdg != null) return;
        o.xdg = c.zxdg_output_manager_v1_get_xdg_output(m, o.wl);
        if (o.xdg) |x| _ = c.zxdg_output_v1_add_listener(x, &xdg_output_listener, o);
    }

    fn createSurface(l: *Lock, o: *Output) void {
        const session = l.session orelse return;
        const s = c.wl_compositor_create_surface(l.compositor.?) orelse return;
        o.surface = s;
        _ = c.wl_surface_add_listener(s, &surface_listener, o);
        o.viewport = c.wp_viewporter_get_viewport(l.viewporter.?, s);
        if (l.fractional_manager) |m| {
            o.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(m, s);
            if (o.fractional) |f| _ = c.wp_fractional_scale_v1_add_listener(f, &fractional_listener, o);
        }
        if (c.wl_compositor_create_surface(l.compositor.?)) |p| {
            o.panel = p;
            o.subsurface = c.wl_subcompositor_get_subsurface(l.subcompositor.?, p, s);
            if (o.subsurface) |sub| c.wl_subsurface_set_desync(sub);
            o.panel_viewport = c.wp_viewporter_get_viewport(l.viewporter.?, p);
        }
        o.lock_surface = c.ext_session_lock_v1_get_lock_surface(session, s, o.wl);
        if (o.lock_surface) |ls| _ = c.ext_session_lock_surface_v1_add_listener(ls, &lock_surface_listener, o);
    }

    /// Shows the blurred background, else the plain colour, scaled to the
    /// output.
    fn drawBackground(l: *Lock, o: *Output) void {
        const s = o.surface orelse return;
        const bw: i32 = if (o.blurred) |b| @intCast(b.width) else 1;
        const bh: i32 = if (o.blurred) |b| @intCast(b.height) else 1;
        const buf = pick(l.shm.?, &o.back_bufs, bw, bh) orelse return;
        o.back_dirty = false;
        if (o.blurred) |b| {
            @memcpy(buf.data, std.mem.sliceAsBytes(b.pixels));
        } else std.mem.writeInt(u32, buf.data[0..4], l.colour, .little);
        c.wl_surface_attach(s, buf.wl, 0, 0);
        c.wp_viewport_set_destination(o.viewport.?, o.width, o.height);
        c.wl_surface_damage_buffer(s, 0, 0, bw, bh);
        buf.busy = true;
        c.wl_surface_commit(s);
        o.shown = true;
    }

    /// Paints the panel at the output's scale and centres it.
    fn paintPanel(l: *Lock, o: *Output) void {
        const panel = o.panel orelse return;
        const size = l.handler.size(l.handler.ctx);
        const lw: u32 = @intCast(@max(1, size[0]));
        const lh: u32 = @intCast(@max(1, size[1]));
        const s = o.scale();
        const dw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lw)) * s));
        const dh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(lh)) * s));
        const buf = pick(l.shm.?, &o.panel_bufs, dw, dh) orelse return;
        o.dirty = false;

        const pixels = gpa.alloc(u8, @as(usize, lw) * lh * 4) catch return;
        defer gpa.free(pixels);
        @memset(pixels, 0xff);
        var dlog: font.DeviceLog = .{ .gpa = gpa };
        defer dlog.deinit();
        var frame: Frame = .{ .cv = .{ .width = lw, .height = lh, .pixels = pixels, .log = if (s != 1) &dlog else null } };
        l.handler.paint(l.handler.ctx, &frame);
        if (s == 1) {
            toXrgb(buf.data, pixels);
        } else {
            const dev = gpa.alloc(u8, buf.data.len) catch return;
            defer gpa.free(dev);
            const cv: font.Canvas = .{ .width = @intCast(dw), .height = @intCast(dh), .pixels = dev, .scale = s };
            upscale(pixels, lw, lh, dev, @intCast(dw), s, 0, 0, @intCast(dw), @intCast(dh));
            dlog.replay(cv, 0, 0);
            toXrgb(buf.data, dev);
        }
        c.wl_surface_attach(panel, buf.wl, 0, 0);
        if (o.panel_viewport) |v| c.wp_viewport_set_destination(v, @intCast(lw), @intCast(lh));
        c.wl_surface_damage_buffer(panel, 0, 0, dw, dh);
        buf.busy = true;
        c.wl_surface_commit(panel);

        const pos = [2]i32{ @divTrunc(o.width - @as(i32, @intCast(lw)), 2), @divTrunc(o.height - @as(i32, @intCast(lh)), 2) };
        if (pos[0] != o.panel_pos[0] or pos[1] != o.panel_pos[1]) {
            o.panel_pos = pos;
            if (o.subsurface) |sub| c.wl_subsurface_set_position(sub, pos[0], pos[1]);
            // The position takes effect with the lock surface's commit.
            if (o.surface) |sf| c.wl_surface_commit(sf);
        }
    }

    fn removeOutput(l: *Lock, name: u32) void {
        for (l.outputs.items, 0..) |o, i| if (o.name == name) {
            _ = l.outputs.orderedRemove(i);
            if (l.pointer_output == o) l.pointer_output = null;
            o.destroy();
            l.handler.outputs(l.handler.ctx);
            return;
        };
    }

    fn outputOf(l: *Lock, surface: ?*c.struct_wl_surface) ?*Output {
        for (l.outputs.items) |o| if (o.surface == surface or o.panel == surface) return o;
        return null;
    }

    // ---- listeners ----

    const registry_listener: c.struct_wl_registry_listener = .{ .global = onGlobal, .global_remove = onGlobalRemove };

    fn bind(reg: ?*c.struct_wl_registry, name: u32, iface: *const c.struct_wl_interface, version: u32) ?*anyopaque {
        return c.wl_registry_bind(reg, name, iface, version);
    }

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface_c: [*c]const u8, version: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        const iface = std.mem.span(iface_c);
        const eql = std.mem.eql;
        if (eql(u8, iface, "wl_compositor")) {
            if (version >= 4) l.compositor = @ptrCast(bind(reg, name, &c.wl_compositor_interface, @min(version, 6)));
        } else if (eql(u8, iface, "wl_subcompositor")) {
            l.subcompositor = @ptrCast(bind(reg, name, &c.wl_subcompositor_interface, 1));
        } else if (eql(u8, iface, "wl_shm")) {
            l.shm = @ptrCast(bind(reg, name, &c.wl_shm_interface, 1));
        } else if (eql(u8, iface, "wl_seat") and l.seat == null) {
            l.seat = @ptrCast(bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(l.seat.?, &seat_listener, l);
        } else if (eql(u8, iface, "wl_output")) {
            const wo: *c.struct_wl_output = @ptrCast(bind(reg, name, &c.wl_output_interface, @min(version, 4)) orelse return);
            const o = gpa.create(Output) catch return;
            o.* = .{ .lock = l, .name = name, .wl = wo };
            l.outputs.append(gpa, o) catch {
                gpa.destroy(o);
                return;
            };
            l.watchOutput(o);
            // A screen plugged in while locked is locked too.
            l.createSurface(o);
        } else if (eql(u8, iface, "ext_session_lock_manager_v1")) {
            l.lock_manager = @ptrCast(bind(reg, name, &c.ext_session_lock_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_viewporter")) {
            l.viewporter = @ptrCast(bind(reg, name, &c.wp_viewporter_interface, 1));
        } else if (eql(u8, iface, "wp_fractional_scale_manager_v1")) {
            l.fractional_manager = @ptrCast(bind(reg, name, &c.wp_fractional_scale_manager_v1_interface, 1));
        } else if (eql(u8, iface, "wp_cursor_shape_manager_v1")) {
            l.cursor_shape_manager = @ptrCast(bind(reg, name, &c.wp_cursor_shape_manager_v1_interface, 1));
        } else if (eql(u8, iface, "zxdg_output_manager_v1")) {
            l.xdg_output_manager = @ptrCast(bind(reg, name, &c.zxdg_output_manager_v1_interface, @min(version, 3)));
        }
    }

    fn onGlobalRemove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.removeOutput(name);
    }

    const session_listener: c.struct_ext_session_lock_v1_listener = .{ .locked = onLocked, .finished = onFinished };

    fn onLocked(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.locked = true;
    }

    fn onFinished(data: ?*anyopaque, _: ?*c.struct_ext_session_lock_v1) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.finished = true;
    }

    const lock_surface_listener: c.struct_ext_session_lock_surface_v1_listener = .{ .configure = onConfigure };

    fn onConfigure(data: ?*anyopaque, ls: ?*c.struct_ext_session_lock_surface_v1, serial: u32, width: u32, height: u32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        c.ext_session_lock_surface_v1_ack_configure(ls, serial);
        const w: i32 = @intCast(width);
        const h: i32 = @intCast(height);
        const changed = w != o.width or h != o.height;
        o.width = w;
        o.height = h;
        o.configured = true;
        o.back_dirty = true;
        o.dirty = true;
        if (changed) o.lock.handler.outputs(o.lock.handler.ctx);
    }

    const xdg_output_listener: c.struct_zxdg_output_v1_listener = .{
        .logical_position = onLogicalPosition,
        .logical_size = onLogicalSize,
        .done = onXdgDone,
        .name = onXdgName,
        .description = onXdgDescription,
    };

    fn onLogicalPosition(data: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, x: i32, y: i32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (x == o.x and y == o.y) return;
        o.x = x;
        o.y = y;
        if (o.configured) o.lock.handler.outputs(o.lock.handler.ctx);
    }

    fn onLogicalSize(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: i32, _: i32) callconv(.c) void {}
    fn onXdgDone(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1) callconv(.c) void {}
    fn onXdgName(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: [*c]const u8) callconv(.c) void {}
    fn onXdgDescription(_: ?*anyopaque, _: ?*c.struct_zxdg_output_v1, _: [*c]const u8) callconv(.c) void {}

    const surface_listener: c.struct_wl_surface_listener = .{
        .enter = onEnter,
        .leave = onLeave,
        .preferred_buffer_scale = onPreferredScale,
        .preferred_buffer_transform = null,
    };

    fn onEnter(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}
    fn onLeave(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

    fn onPreferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (o.fractional != null) return;
        o.scale120 = @intCast(@max(1, factor) * 120);
        o.dirty = true;
    }

    const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = onFractionalScale };

    fn onFractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, s: u32) callconv(.c) void {
        const o: *Output = @ptrCast(@alignCast(data));
        if (s == o.scale120) return;
        o.scale120 = s;
        o.dirty = true;
    }

    // ---- input ----

    fn send(l: *Lock, ev: Input) void {
        l.handler.input(l.handler.ctx, ev);
    }

    const seat_listener: c.struct_wl_seat_listener = .{ .capabilities = onCapabilities, .name = onSeatName };

    fn onSeatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

    fn onCapabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0 and l.pointer == null) {
            l.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(l.pointer.?, &pointer_listener, l);
            if (l.cursor_shape_manager) |m| l.cursor_device = c.wp_cursor_shape_manager_v1_get_pointer(m, l.pointer.?);
        }
        if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0 and l.keyboard == null) {
            l.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(l.keyboard.?, &keyboard_listener, l);
        }
    }

    const pointer_listener: c.struct_wl_pointer_listener = .{
        .enter = onPointerEnter,
        .leave = onPointerLeave,
        .motion = onPointerMotion,
        .button = onPointerButton,
        .axis = onPointerAxis,
        .frame = onPointerFrame,
        .axis_source = onAxisSource,
        .axis_stop = onAxisStop,
        .axis_discrete = onAxisDiscrete,
        .axis_value120 = null,
        .axis_relative_direction = null,
    };

    /// A surface coordinate relative to the pointer's output's panel.
    fn panelPoint(l: *const Lock, x: c.wl_fixed_t, y: c.wl_fixed_t) [2]i32 {
        const px: i32 = @intFromFloat(@floor(c.wl_fixed_to_double(x)));
        const py: i32 = @intFromFloat(@floor(c.wl_fixed_to_double(y)));
        const o = l.pointer_output orelse return .{ -1, -1 };
        if (l.pointer_on_panel) return .{ px, py };
        return .{ px - o.panel_pos[0], py - o.panel_pos[1] };
    }

    /// Records where the pointer is in the layout; returns whether it
    /// moved since it was last seen.
    fn track(l: *Lock, x: c.wl_fixed_t, y: c.wl_fixed_t) bool {
        const o = l.pointer_output orelse return false;
        var at = [2]i32{
            o.x + @as(i32, @intFromFloat(@floor(c.wl_fixed_to_double(x)))),
            o.y + @as(i32, @intFromFloat(@floor(c.wl_fixed_to_double(y)))),
        };
        if (l.pointer_on_panel) {
            at[0] += o.panel_pos[0];
            at[1] += o.panel_pos[1];
        }
        const last = l.pointer_at;
        l.pointer_at = at;
        return if (last) |p| p[0] != at[0] or p[1] != at[1] else false;
    }

    fn onPointerEnter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        if (l.cursor_device) |d| c.wp_cursor_shape_device_v1_set_shape(d, serial, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT);
        l.pointer_output = l.outputOf(surface);
        l.pointer_on_panel = if (l.pointer_output) |o| o.panel == surface else false;
        const moved = l.track(x, y);
        const p = l.panelPoint(x, y);
        l.send(if (moved) .{ .motion = .{ .x = p[0], .y = p[1] } } else .{ .enter = .{ .x = p[0], .y = p[1] } });
    }

    fn onPointerLeave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.pointer_output = null;
        l.send(.leave);
    }

    fn onPointerMotion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        _ = l.track(x, y);
        const p = l.panelPoint(x, y);
        l.send(.{ .motion = .{ .x = p[0], .y = p[1] } });
    }

    fn onPointerButton(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            l.send(.{ .press = .{ .button = button, .time = time } });
        } else l.send(.{ .release = button });
    }

    fn onPointerAxis(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32, _: c.wl_fixed_t) callconv(.c) void {}
    fn onPointerFrame(_: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {}
    fn onAxisSource(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32) callconv(.c) void {}
    fn onAxisStop(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: u32) callconv(.c) void {}
    fn onAxisDiscrete(_: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: i32) callconv(.c) void {}

    const keyboard_listener: c.struct_wl_keyboard_listener = .{
        .keymap = onKeymap,
        .enter = onKeyboardEnter,
        .leave = onKeyboardLeave,
        .key = onKey,
        .modifiers = onModifiers,
        .repeat_info = onRepeatInfo,
    };

    fn onKeymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        defer _ = c.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (map == c.MAP_FAILED) return;
        defer _ = c.munmap(map, size);
        const keymap = c.xkb_keymap_new_from_string(l.xkb, @ptrCast(map), c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
        if (l.xkb_state) |s| c.xkb_state_unref(s);
        if (l.keymap) |k| c.xkb_keymap_unref(k);
        l.keymap = keymap;
        l.xkb_state = c.xkb_state_new(keymap);
    }

    fn onKeyboardEnter(_: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_array) callconv(.c) void {}

    fn onKeyboardLeave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.setRepeat(0);
    }

    fn onKey(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: u32, key: u32, state: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        if (state == c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            l.keyEvent(key);
            const repeats = if (l.keymap) |k| c.xkb_keymap_key_repeats(k, key + 8) != 0 else false;
            l.setRepeat(if (repeats) key else 0);
        } else if (key == l.repeat_key) {
            l.setRepeat(0);
        }
    }

    fn onModifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        const st = l.xkb_state orelse return;
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
        const active = struct {
            fn f(s: *c.struct_xkb_state, name: [*c]const u8) bool {
                return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
            }
        }.f;
        l.mods = .{ .shift = active(st, c.XKB_MOD_NAME_SHIFT), .ctrl = active(st, c.XKB_MOD_NAME_CTRL), .alt = active(st, c.XKB_MOD_NAME_ALT) };
        l.send(.modifiers);
    }

    fn onRepeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const l: *Lock = @ptrCast(@alignCast(data));
        l.repeat_rate = rate;
        l.repeat_delay = delay;
    }

    /// Sends a key with its text, then wipes the text: it may be part of
    /// the password.
    fn keyEvent(l: *Lock, key: u32) void {
        const st = l.xkb_state orelse return;
        const code = key + 8;
        const sym = c.xkb_state_key_get_one_sym(st, code);
        var utf8: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &utf8);
        const n = c.xkb_state_key_get_utf8(st, code, &utf8, utf8.len);
        const len: usize = if (n > 0 and n < utf8.len) @intCast(n) else 0;
        l.send(.{ .key = .{ .sym = sym, .mods = l.mods, .utf8 = utf8[0..len] } });
    }

    fn repeatFired(l: *Lock) void {
        var expirations: u64 = 0;
        if (c.read(l.repeat_fd, &expirations, 8) != 8) return;
        if (l.repeat_key == 0) return;
        l.keyEvent(l.repeat_key);
    }

    fn setRepeat(l: *Lock, key: u32) void {
        l.repeat_key = key;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (key != 0 and l.repeat_rate > 0) {
            spec.it_value.tv_sec = @divTrunc(l.repeat_delay, 1000);
            spec.it_value.tv_nsec = @as(c_long, @rem(l.repeat_delay, 1000)) * 1_000_000;
            const interval_ns: i64 = @divTrunc(1_000_000_000, l.repeat_rate);
            spec.it_interval.tv_sec = @intCast(@divTrunc(interval_ns, 1_000_000_000));
            spec.it_interval.tv_nsec = @intCast(@rem(interval_ns, 1_000_000_000));
        }
        _ = c.timerfd_settime(l.repeat_fd, 0, &spec, null);
    }
};

/// RGBA bytes to XRGB8888 (B, G, R, X in memory).
fn toXrgb(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len) / 4;
    for (0..n) |i| {
        const v = std.mem.readInt(u32, src[i * 4 ..][0..4], .little);
        const out = 0xff000000 | (v & 0x00ff00) | ((v >> 16) & 0xff) | ((v & 0xff) << 16);
        std.mem.writeInt(u32, dst[i * 4 ..][0..4], out, .little);
    }
}

/// Each device pixel from (x0, y0) to (x1, y1) takes the logical pixel it
/// falls in. The control centre's window.zig does the same.
fn upscale(src: []const u8, sw: u32, sh: u32, dst: []u8, dw: u32, s: f32, x0: u32, y0: u32, x1: u32, y1: u32) void {
    if (x0 >= x1 or y0 >= y1) return;
    const n = x1 - x0;
    const cols = gpa.alloc(u32, n) catch return;
    defer gpa.free(cols);
    for (cols, x0..) |*col, x| col.* = @min(sw - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x)) / s)));
    const src32: [*]const u32 = @ptrCast(@alignCast(src.ptr));
    const dst32: [*]u32 = @ptrCast(@alignCast(dst.ptr));
    var prev: ?struct { sy: u32, y: u32 } = null;
    var y: u32 = y0;
    while (y < y1) : (y += 1) {
        const sy = @min(sh - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y)) / s)));
        const row = dst32[@as(usize, y) * dw + x0 ..][0..n];
        if (prev) |p| if (p.sy == sy) {
            @memcpy(row, dst32[@as(usize, p.y) * dw + x0 ..][0..n]);
            continue;
        };
        const srow = src32[@as(usize, sy) * sw ..];
        for (row, cols) |*d, col| d.* = srow[col];
        prev = .{ .sy = sy, .y = y };
    }
}
