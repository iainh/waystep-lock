//! The panel every output shows: who is locked out, the password field,
//! the Unlock button and one status line, drawn with WayStep's toolkit
//! widgets in its Haiku-style look.
//!
//! The field on screen is a secure `ui.TextField` that holds one
//! placeholder byte per character of the password, never the password
//! itself; the keys edit the `Password` and the field is set to match.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Password = toolkit.lock.password.Password;

const gpa = std.heap.c_allocator;
const Rect = ui.Rect;

const pad = 20;
const min_width = 380;
const field_id = ui.Id.of("password", 0);
const button_id = ui.Id.of("unlock", 0);

pub const Panel = struct {
    ui: ui.Context,
    field: ui.TextField,
    /// Who is locked out: the full name, else the login name.
    name: []const u8,
    /// A check is running.
    checking: bool = false,
    /// The last check said no.
    wrong: bool = false,
    failed: u32 = 0,
    /// What PAM said during the last check, such as pam_faillock's
    /// "The account is locked…": shown instead of "Wrong password.".
    said_buf: [255]u8 = undefined,
    said_len: usize = 0,
    /// Something is wrong with checking passwords at all.
    trouble: ?[]const u8 = null,
    caps_lock: bool = false,
    layout: ?[]const u8 = null,
    /// What the fingerprint reader last said, and whether it complained.
    finger_buf: [255]u8 = undefined,
    finger_len: usize = 0,
    finger_error: bool = false,

    pub fn init(lib: *toolkit.font.Library, config: ui.FontConfig, name: []const u8) !Panel {
        const u = try ui.Context.init(gpa, lib, config);
        // The field's height places its text; `textField` moves it to
        // its rectangle each pass but keeps that.
        var field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
        field.secure = true;
        return .{ .ui = u, .field = field, .name = name };
    }

    /// The panel's size in logical pixels, from the fonts.
    pub fn size(p: *const Panel) [2]i32 {
        const t = &p.ui.theme;
        const m = t.metrics;
        const title_h: i32 = @intCast(t.title.height);
        var buf: [128]u8 = undefined;
        const text_w = @max(p.ui.textWidth(t.title, p.name), p.ui.textWidth(null, p.status(&buf)));
        const w = @max(min_width, text_w + 2 * pad);
        const h = pad + title_h + 4 + m.line_height + 16 + m.button_height + 10 + m.line_height + pad;
        return .{ w, h };
    }

    /// Where the field, the button and the status line go.
    const Places = struct { field: Rect, button: Rect, status_y: i32 };

    fn places(p: *const Panel) Places {
        const t = &p.ui.theme;
        const w = p.size()[0];
        const y = pad + @as(i32, @intCast(t.title.height)) + 4 + t.metrics.line_height + 16;
        const bw = p.ui.buttonWidth("Unlock", 80);
        const fh = t.metrics.field_height;
        const bh = t.metrics.button_height;
        return .{
            .field = .{ .x = pad, .y = y + @divTrunc(bh - fh, 2), .w = w - 2 * pad - bw - 8, .h = fh },
            .button = .{ .x = w - pad - bw, .y = y, .w = bw, .h = bh },
            .status_y = y + bh + 10,
        };
    }

    /// Sets the field to show `pw` as placeholders, cursor included.
    pub fn sync(p: *Panel, pw: *const Password) void {
        // The field scrolls to show the cursor by its width, which it
        // needs before the panel has been shown.
        p.field.rect = p.places().field;
        var buf: [Password.max_chars]u8 = undefined;
        const n = @min(pw.chars(), buf.len);
        @memset(buf[0..n], 'x');
        p.field.setText(gpa, buf[0..n]) catch {};
        const cur = pw.cursorChar();
        p.field.select(cur, cur);
    }

    /// Adds what PAM said to the current check's, after a space: some
    /// modules say one thing in several messages.
    pub fn addSaid(p: *Panel, text: []const u8) void {
        var rest: []u8 = p.said_buf[p.said_len..];
        if (p.said_len > 0 and rest.len > 0) {
            rest[0] = ' ';
            p.said_len += 1;
            rest = rest[1..];
        }
        const n = @min(text.len, rest.len);
        @memcpy(rest[0..n], text[0..n]);
        p.said_len += n;
    }

    /// Shows what the fingerprint reader says. A hint ("Place your
    /// finger…") does not replace a complaint ("Failed to match
    /// fingerprint", a lockout), which pam_fprintd follows with the next
    /// hint at once. Returns whether the status line changed.
    pub fn setFinger(p: *Panel, text: []const u8, is_error: bool) bool {
        if (!is_error and p.finger_error) return false;
        const n = @min(text.len, p.finger_buf.len);
        if (is_error == p.finger_error and std.mem.eql(u8, p.finger_buf[0..p.finger_len], text[0..n])) return false;
        @memcpy(p.finger_buf[0..n], text[0..n]);
        p.finger_len = n;
        p.finger_error = is_error;
        return true;
    }

    fn status(p: *const Panel, buf: []u8) []const u8 {
        if (p.checking) return "Checking\u{2026}";
        if (p.trouble) |t| return t;
        if (p.wrong and p.said_len > 0) return p.said_buf[0..p.said_len];
        if (p.wrong) {
            // Caps Lock is the likeliest reason, so it shows too.
            const caps = if (p.caps_lock) " Caps Lock is on." else "";
            if (p.failed > 1) return std.fmt.bufPrint(buf, "Wrong password. {d} failed attempts.{s}", .{ p.failed, caps }) catch "Wrong password.";
            return std.fmt.bufPrint(buf, "Wrong password.{s}", .{caps}) catch "Wrong password.";
        }
        if (p.finger_error or (p.finger_len > 0 and !p.caps_lock)) return p.finger_buf[0..p.finger_len];
        if (p.caps_lock) return "Caps Lock is on.";
        if (p.layout) |l| return std.fmt.bufPrint(buf, "Keyboard layout: {s}", .{l}) catch "";
        return "";
    }

    pub const Action = union(enum) { none, submit, place_cursor: usize };

    /// One pass of the immediate-mode widgets: handles the pass's pointer
    /// event (keys are handled by the caller) and paints when painting.
    pub fn pass(p: *Panel, can_submit: bool) Action {
        const u = &p.ui;
        const t = &u.theme;
        const pal = &t.palette;
        var action: Action = .none;
        const sz = p.size();
        const w = sz[0];
        const h = sz[1];
        const all: Rect = .{ .w = w, .h = h };
        u.fill(all, pal.gray);
        if (u.painting()) {
            const cv = u.canvas();
            cv.outline(all, pal.outline);
            cv.fill(.{ .x = 1, .y = 1, .w = w - 2, .h = 1 }, pal.white);
            cv.fill(.{ .x = 1, .y = 1, .w = 1, .h = h - 2 }, pal.white);
        }
        u.text(t.title, pad, pad, pal.black, p.name);
        u.text(t.fonts.normal, pad, pad + @as(i32, @intCast(t.title.height)) + 4, pal.black, "This computer is locked.");

        const at = p.places();
        // The field always has the keyboard; the caller gives it the
        // keys. A click in it moves the cursor.
        u.focus = field_id;
        const before = p.field.cursor;
        _ = u.textField(field_id, &p.field, at.field, .{}) catch {};
        if (p.field.cursor != before or p.field.anchor != p.field.cursor) action = .{ .place_cursor = p.field.cursor };
        if (u.button(button_id, at.button, "Unlock", .{ .enabled = can_submit })) action = .submit;

        var buf: [128]u8 = undefined;
        const red = p.wrong or p.trouble != null or (p.finger_error and !p.checking);
        const col: ui.Color = if (red) .{ .r = 0xb0, .g = 0x10, .b = 0x10 } else pal.black;
        u.text(t.fonts.normal, pad, at.status_y, col, p.status(&buf));
        return action;
    }
};

test "a fingerprint complaint stays until the reader says something else is wrong" {
    var lib = try toolkit.font.Library.init(gpa, .{});
    defer lib.deinit();
    var p = try Panel.init(&lib, .{}, "Someone");
    defer p.ui.deinit();
    defer p.field.deinit(gpa);
    var buf: [128]u8 = undefined;
    try std.testing.expect(p.setFinger("Place your finger", false));
    try std.testing.expectEqualStrings("Place your finger", p.status(&buf));
    try std.testing.expect(p.setFinger("Failed to match fingerprint", true));
    // pam_fprintd asks for the finger again straight after a miss.
    try std.testing.expect(!p.setFinger("Place your finger", false));
    try std.testing.expectEqualStrings("Failed to match fingerprint", p.status(&buf));
    try std.testing.expect(p.setFinger("Too many failed fingerprint attempts. Use your password.", true));
    try std.testing.expectEqualStrings("Too many failed fingerprint attempts. Use your password.", p.status(&buf));
    // A wrong password says so first.
    p.wrong = true;
    p.failed = 1;
    try std.testing.expectEqualStrings("Wrong password.", p.status(&buf));
    // Unless PAM said why: pam_faillock's lockout, in two messages.
    p.addSaid("The account is locked due to 3 failed logins.");
    p.addSaid("(9 minutes left to unlock)");
    try std.testing.expectEqualStrings("The account is locked due to 3 failed logins. (9 minutes left to unlock)", p.status(&buf));
}

test "what is typed before the panel first shows is all drawn" {
    var lib = try toolkit.font.Library.init(gpa, .{});
    defer lib.deinit();
    var p = try Panel.init(&lib, .{}, "Someone");
    defer p.ui.deinit();
    defer p.field.deinit(gpa);
    var pw = try Password.init();
    defer pw.deinit();
    for ("abc") |ch| {
        pw.insert(&.{ch});
        p.sync(&pw);
    }
    var buf: [256]u8 = undefined;
    // One mask for each character, whichever mask the font has.
    const shown = p.field.shown(p.field.view_position, p.field.text.items.len, &buf);
    try std.testing.expectEqual(@as(usize, 3), try std.unicode.utf8CountCodepoints(shown));
    try std.testing.expect(std.mem.indexOfAny(u8, shown, "abc") == null);
}
