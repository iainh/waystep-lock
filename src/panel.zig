//! The panel every output shows: who is locked out, the password field,
//! the Unlock button and one status line, drawn with WayStep's toolkit
//! widgets in its Haiku-style look.
//!
//! The field on screen is a secure `wings.TextField` that holds one
//! placeholder byte per character of the password, never the password
//! itself; the keys edit the `Password` and the field is set to match.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const wings = toolkit.wings;
const lock_mod = @import("lock.zig");
const Password = @import("password.zig").Password;

pub const Ui = toolkit.widgets.Ui(lock_mod.Frame);
const Rect = toolkit.widgets.Rect;

const pad = 20;
const min_width = 380;
const field_id = Ui.id("password", 0);
const button_id = Ui.id("unlock", 0);

pub const Panel = struct {
    ui: Ui,
    field: wings.TextField,
    /// Who is locked out: the full name, else the login name.
    name: []const u8,
    /// A check is running.
    checking: bool = false,
    /// The last check said no.
    wrong: bool = false,
    failed: u32 = 0,
    /// Something is wrong with checking passwords at all.
    trouble: ?[]const u8 = null,
    caps_lock: bool = false,
    layout: ?[]const u8 = null,

    pub fn init(lib: *toolkit.font.Library, config: wings.FontConfig, name: []const u8) !Panel {
        const ui = try Ui.init(lib, config);
        var field = wings.TextField.init(ui.scr.normal_font, .{});
        field.secure = true;
        field.focused = true;
        return .{ .ui = ui, .field = field, .name = name };
    }

    /// The panel's size in logical pixels, from the fonts.
    pub fn size(p: *const Panel) [2]i32 {
        const u = &p.ui;
        const title_h: i32 = @intCast(u.title_font.height);
        const w = @max(min_width, wings.textWidth(u.title_font, p.name) + 2 * pad);
        const h = pad + title_h + 4 + u.lineH() + 16 + u.buttonH() + 10 + u.lineH() + pad;
        return .{ w, h };
    }

    /// Sets the field to show `pw` as placeholders, cursor included.
    pub fn sync(p: *Panel, pw: *const Password) void {
        var buf: [Password.max_chars]u8 = undefined;
        const n = @min(pw.chars(), buf.len);
        @memset(buf[0..n], 'x');
        p.field.setText(buf[0..n]);
        const cur = pw.cursorChar();
        p.field.select(cur, cur);
    }

    fn status(p: *const Panel, buf: []u8) []const u8 {
        if (p.checking) return "Checking\u{2026}";
        if (p.trouble) |t| return t;
        if (p.wrong) {
            if (p.failed > 1) return std.fmt.bufPrint(buf, "Wrong password. {d} failed attempts.", .{p.failed}) catch "Wrong password.";
            return "Wrong password.";
        }
        if (p.caps_lock) return "Caps Lock is on.";
        if (p.layout) |l| return std.fmt.bufPrint(buf, "Keyboard layout: {s}", .{l}) catch "";
        return "";
    }

    pub const Action = union(enum) { none, submit, place_cursor: usize };

    /// One pass of the immediate-mode widgets: handles the pass's pointer
    /// event (keys are handled by the caller) and paints when painting.
    pub fn pass(p: *Panel, can_submit: bool) Action {
        const u = &p.ui;
        var action: Action = .none;
        const sz = p.size();
        const w = sz[0];
        const h = sz[1];
        u.fill(.{ .w = w, .h = h }, wings.gray);
        if (u.painting) {
            wings.rectangle(u.cv(), 0, 0, w - 1, h - 1, wings.outline);
            wings.line(u.cv(), 1, 1, w - 2, 1, wings.white);
            wings.line(u.cv(), 1, 1, 1, h - 2, wings.white);
        }
        var y: i32 = pad;
        u.text(u.title_font, pad, y, wings.black, p.name);
        y += @as(i32, @intCast(u.title_font.height)) + 4;
        u.text(u.scr.normal_font, pad, y, wings.black, "This computer is locked.");
        y += u.lineH() + 16;

        const label = "Unlock";
        const bw = u.buttonW(label, 80);
        const fh = u.fieldH();
        const bh = u.buttonH();
        const field: Rect = .{ .x = pad, .y = y + @divTrunc(bh - fh, 2), .w = w - 2 * pad - bw - 8, .h = fh };
        p.field.rect = field;
        if (u.pressIn(field_id, field)) |at| action = .{ .place_cursor = p.field.pointToCursor(at[0] - field.x) };
        _ = u.released(field_id);
        if (u.painting) p.field.paint(u.cv());
        if (u.button(button_id, .{ .x = w - pad - bw, .y = y, .w = bw, .h = bh }, label, can_submit)) action = .submit;
        y += bh + 10;

        var buf: [128]u8 = undefined;
        const col: toolkit.widgets.Rgb = if (p.wrong or p.trouble != null) .{ .r = 0xb0, .g = 0x10, .b = 0x10 } else wings.black;
        u.text(u.scr.normal_font, pad, y, col, p.status(&buf));
        return action;
    }
};
