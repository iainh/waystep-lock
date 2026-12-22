//! The panel every output shows, laid out as waystep-polkit-agent's
//! window: a picture at the top (the fingerprint once the reader has
//! asked for one, else a padlock), that the computer is locked, in bold,
//! who is locked out, one line saying what to do, the password field, a
//! status line and the Unlock button. Drawn with WayStep's toolkit
//! widgets in its Haiku-style look.
//!
//! While the reader waits for a finger, Use Password takes the field's and
//! Unlock's place until the user types or presses it. A finger still
//! unlocks after that.
//!
//! The field on screen is a secure `ui.TextField` that holds one
//! placeholder byte per character of the password, never the password
//! itself; the keys edit the `Password` and the field is set to match.

const std = @import("std");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const raster = toolkit.raster;
const Password = toolkit.lock.password.Password;

const gpa = std.heap.c_allocator;
const Rect = ui.Rect;

const pad = 20;
const gap = 8;
const heading = "This computer is locked.";
/// Text that matters less than the rest: darker than the palette's
/// dimmed text, which is hard to read on the panel's grey.
const quiet: ui.Color = .gray(0x58);
const field_id = ui.Id.of("password", 0);
const button_id = ui.Id.of("unlock", 0);
const switch_id = ui.Id.of("use-password", 0);

/// The pictures at the top of the panel.
pub const Art = struct {
    fingerprint: ?*raster.Image = null,
    padlock: ?*raster.Image = null,
};

/// A line of text the panel keeps its own copy of.
const Line = struct {
    buf: [255]u8 = undefined,
    len: usize = 0,

    fn text(l: *const Line) []const u8 {
        return l.buf[0..l.len];
    }

    fn set(l: *Line, s: []const u8) void {
        l.len = @min(s.len, l.buf.len);
        @memcpy(l.buf[0..l.len], s[0..l.len]);
    }
};

pub const Panel = struct {
    ui: ui.Context,
    field: ui.TextField,
    art: Art = .{},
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
    /// The fingerprint reader waits for a finger.
    touch: bool = false,
    /// The user has chosen the password over a finger, by typing or with
    /// Use Password.
    use_password: bool = false,
    /// What the reader last complained of.
    complaint: Line = .{},
    /// The reader has said something: the fingerprint shows, also when
    /// only the password unlocks after that.
    fingerprint: bool = false,
    /// The reader takes no more fingers.
    finger_gone: bool = false,

    pub fn init(lib: *toolkit.font.Library, config: ui.FontConfig, name: []const u8) !Panel {
        const u = try ui.Context.init(gpa, lib, config);
        // The field's height places its text; `textField` moves it to
        // its rectangle each pass but keeps that.
        var field = ui.TextField.init(u.theme.fonts.normal, .{ .h = u.theme.metrics.field_height });
        field.secure = true;
        return .{ .ui = u, .field = field, .name = name };
    }

    /// `n` pixels at the 20-pixel row the panel was drawn for, scaled
    /// with the fonts.
    fn scaled(p: *const Panel, n: i32) i32 {
        return @divTrunc(n * p.ui.theme.metrics.row_height, 20);
    }

    /// The panel's size in logical pixels, from the fonts and the text.
    pub fn size(p: *const Panel) [2]i32 {
        const at = p.places();
        return .{ at.button.x + at.button.w + pad, at.button.y + at.button.h + pad };
    }

    /// Where everything goes, top to bottom.
    const Places = struct { art: Rect, heading: Rect, name: Rect, hint: Rect, field: Rect, status: Rect, button: Rect };

    fn places(p: *const Panel) Places {
        const t = &p.ui.theme;
        const m = t.metrics;
        const w = p.scaled(280);
        const inner = w - 2 * pad;
        const art_h = p.scaled(64);
        const art: Rect = .{ .x = @divTrunc(w - art_h, 2), .y = pad, .w = art_h, .h = art_h };
        const head = p.textRect(art.y + art.h + 14, inner, t.fonts.bold, heading);
        const name = p.textRect(head.y + head.h + 4, inner, null, p.name);
        const hint_at = p.textRect(name.y + name.h + 10, inner, null, p.hint());
        const field: Rect = .{ .x = pad, .y = hint_at.y + hint_at.h + 10, .w = inner, .h = m.field_height };
        var buf: [128]u8 = undefined;
        // One line is kept for the status even when it is empty: the
        // panel is centred, so all of it would move with each message.
        // It grows only for one that wraps.
        const status_y = if (p.showsField()) field.y + field.h + gap else field.y;
        const status_at = p.textRect(status_y, inner, null, p.status(&buf));
        const button: Rect = .{ .x = pad, .y = status_at.y + status_at.h + 12, .w = inner, .h = p.scaled(32) };
        if (p.trouble != null) {
            // Nothing to type or press: the notice, under what the reader
            // wants if it still waits, ends the panel.
            const y = if (p.touch) hint_at.y + hint_at.h + gap else hint_at.y;
            const notice = p.textRect(y, inner, null, p.status(&buf));
            return .{ .art = art, .heading = head, .name = name, .hint = hint_at, .field = field, .status = notice, .button = .{ .x = pad, .y = notice.y + notice.h, .w = inner, .h = 0 } };
        }
        return .{ .art = art, .heading = head, .name = name, .hint = hint_at, .field = field, .status = status_at, .button = button };
    }

    /// A centred label's rectangle at `y`: as tall as `s` wraps to, and
    /// at least a line. Labels keep 4 pixels clear on each side.
    fn textRect(p: *const Panel, y: i32, inner: i32, f: ?*toolkit.font.WMFont, s: []const u8) Rect {
        const w = p.evenWidth(f, inner + 8, s);
        return .{ .x = pad - 4 + @divTrunc(inner + 8 - w, 2), .y = y, .w = w, .h = @max(p.ui.theme.metrics.line_height, p.ui.wrapHeight(f, w, s)) };
    }

    /// The narrowest label, up to `max` wide, that shows `s` in as few
    /// lines as `max` does without breaking a word: its lines come out
    /// about as long as each other, and none is left with one word.
    fn evenWidth(p: *const Panel, f: ?*toolkit.font.WMFont, max: i32, s: []const u8) i32 {
        const h = p.ui.wrapHeight(f, max, s);
        if (h <= p.ui.wrapHeight(f, max, "x")) return max;
        var least: i32 = 0;
        var words = std.mem.tokenizeAny(u8, s, " \n");
        while (words.next()) |word| least = @max(least, p.ui.labelWidth(f, word));
        var w = max;
        while (w - 4 >= least and p.ui.wrapHeight(f, w - 4, s) == h) w -= 4;
        return w;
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

    /// Takes in what the fingerprint reader says. An instruction ("Place
    /// your finger…") means it waits for a finger, which the panel says in
    /// its own words, as the password works too. A complaint ("Failed to
    /// match fingerprint", a lockout) goes on the status line, where it
    /// stays when pam_fprintd asks for the finger again at once. Returns
    /// whether the panel changed.
    pub fn setFinger(p: *Panel, text: []const u8, is_error: bool) bool {
        if (is_error) {
            const said = std.mem.trim(u8, text, "\n ");
            if (std.mem.eql(u8, p.complaint.text(), said)) return false;
            p.complaint.set(said);
        } else {
            if (p.touch) return false;
            p.touch = true;
        }
        p.fingerprint = true;
        return true;
    }

    /// The fingerprint reader takes no more fingers: only the password
    /// unlocks now. Its last complaint, such as "Your password is required
    /// to enable Touch ID.", says why.
    pub fn fingerGone(p: *Panel) void {
        p.touch = false;
        p.finger_gone = true;
    }

    /// The field and Unlock show, rather than Use Password.
    pub fn showsField(p: *const Panel) bool {
        return p.trouble == null and (!p.touch or p.use_password);
    }

    /// The line saying what to do.
    fn hint(p: *const Panel) []const u8 {
        // `status` says that no password can be checked.
        if (p.trouble != null) return if (p.touch) "Touch the fingerprint reader to unlock." else "";
        if (p.touch) return "Touch the fingerprint reader or type your password.";
        return "Enter your password to unlock.";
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
        if (p.complaint.len > 0) return p.complaint.text();
        if (p.caps_lock) return "Caps Lock is on.";
        if (p.layout) |l| return std.fmt.bufPrint(buf, "Keyboard layout: {s}", .{l}) catch "";
        return "";
    }

    pub const Action = union(enum) { none, submit, use_password, place_cursor: usize };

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
            u.relief(.{ .x = 1, .y = 1, .w = w - 2, .h = h - 2 }, .raised);
            u.canvas().outline(all, pal.black);
        }

        const at = p.places();
        // The picture, centred in its square at its own proportions.
        if (if (p.fingerprint) p.art.fingerprint else p.art.padlock) |img| {
            const iw = @divTrunc(at.art.h * @as(i32, @intCast(img.width)), @as(i32, @intCast(@max(1, img.height))));
            u.image(img, .{ .x = at.art.x + @divTrunc(at.art.w - iw, 2), .y = at.art.y, .w = iw, .h = at.art.h });
        }
        u.label(at.heading, heading, .{ .font = t.fonts.bold, .alignment = .center, .wrap = true });
        u.label(at.name, p.name, .{ .alignment = .center, .wrap = true, .color = quiet });
        u.label(at.hint, p.hint(), .{ .alignment = .center, .wrap = true });

        const shows_field = p.showsField();
        u.focus = if (shows_field) field_id else null;
        if (shows_field and p.checking and p.field.text.items.len == 0) {
            // Nothing to type until the answer comes: the field rests.
            if (u.painting()) {
                const cv = u.canvas();
                const corners = ui.look.Corners.save(cv, at.field.x, at.field.y, at.field.w, at.field.h);
                cv.outline(at.field, pal.shade);
                corners.round(cv, pal.shade);
            }
        } else if (shows_field) {
            // The field has the keyboard whenever it shows; the caller
            // gives it the keys. A click in it moves the cursor.
            const before = p.field.cursor;
            _ = u.textField(field_id, &p.field, at.field, .{}) catch {};
            if (p.field.cursor != before or p.field.anchor != p.field.cursor) action = .{ .place_cursor = p.field.cursor };
            // The toolkit shows a placeholder only in a field without the
            // keyboard, so the panel draws this one.
            if (p.field.text.items.len == 0) {
                const o = p.field.offsetWidth();
                u.text(t.fonts.normal, at.field.x + o + 6, at.field.y + o, pal.dark_gray, "Password");
            }
        }

        var buf: [128]u8 = undefined;
        const red = p.wrong or p.trouble != null or (p.complaint.len > 0 and !p.finger_gone and !p.checking);
        // The layout is only there to be looked up: the rest is news.
        const news = p.checking or p.wrong or p.trouble != null or p.complaint.len > 0 or p.caps_lock;
        const col: ui.Color = if (red) .{ .r = 0xb0, .g = 0x10, .b = 0x10 } else if (news) pal.black else .gray(0x58);
        u.label(at.status, p.status(&buf), .{ .alignment = .center, .wrap = true, .color = col });

        if (p.trouble != null) return action;
        const id = if (shows_field) button_id else switch_id;
        const label = if (shows_field) "Unlock" else "Use Password\u{2026}";
        const enabled = !shows_field or can_submit;
        if (u.button(id, at.button, label, .{ .enabled = enabled })) action = if (shows_field) .submit else .use_password;
        // Return presses it while it is enabled, so it then has the default
        // button's ring.
        if (u.painting()) ui.look.button(u.canvas(), t, at.button, .{ .enabled = enabled, .pressed = u.pushed(id, at.button), .default = enabled }, label);
        return action;
    }
};

test "the field gives way to the reader until the password is wanted" {
    var lib = try toolkit.font.Library.init(gpa, .{});
    defer lib.deinit();
    var p = try Panel.init(&lib, .{}, "Someone");
    defer p.ui.deinit();
    defer p.field.deinit(gpa);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Enter your password to unlock.", p.hint());
    try std.testing.expect(p.showsField());
    const with_field = p.size();
    try std.testing.expect(p.setFinger("Place your finger", false));
    try std.testing.expectEqualStrings("Touch the fingerprint reader or type your password.", p.hint());
    try std.testing.expect(!p.showsField());
    try std.testing.expect(p.size()[1] < with_field[1]);
    p.use_password = true;
    try std.testing.expect(p.showsField());
    p.use_password = false;
    try std.testing.expectEqualStrings("", p.status(&buf));
    // pam_fprintd asks for the finger again straight after a miss.
    try std.testing.expect(p.setFinger("Failed to match fingerprint", true));
    try std.testing.expect(!p.setFinger("Place your finger", false));
    try std.testing.expect(!p.showsField());
    try std.testing.expectEqualStrings("Failed to match fingerprint", p.status(&buf));
    // A lockout ends the scan: the password is asked for, with the reason.
    try std.testing.expect(p.setFinger("Too many failed fingerprint attempts. Use your password.\n", true));
    p.fingerGone();
    try std.testing.expect(p.showsField());
    try std.testing.expectEqualStrings("Enter your password to unlock.", p.hint());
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

test "the panel keeps its size for a short message and grows for a long one" {
    var lib = try toolkit.font.Library.init(gpa, .{});
    defer lib.deinit();
    var p = try Panel.init(&lib, .{}, "Someone");
    defer p.ui.deinit();
    defer p.field.deinit(gpa);
    const empty = p.size();
    p.wrong = true;
    try std.testing.expectEqual(empty, p.size());
    p.addSaid("The account is locked due to 3 failed logins. (9 minutes left to unlock)");
    try std.testing.expectEqual(empty[0], p.size()[0]);
    try std.testing.expect(p.size()[1] > empty[1]);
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
