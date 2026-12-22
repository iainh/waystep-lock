# waystep-lock

`waystep-lock` is WayStep's screen locker. It covers every screen with a
blurred copy of the current workspace background and shows a panel with
your name, a password field and an Unlock button, drawn with WayStep's
toolkit in the same look as its panels and the control centre.

The panel is laid out as `waystep-polkit-agent`'s window: a picture at the
top, a fingerprint when the reader wants a finger and a padlock when only
the password unlocks, then your name, one line saying what to do, the
password field, a status line and the Unlock button.

It locks with the `ext-session-lock-v1` protocol, as swaylock does, so it
works with any compositor that supports it. The background comes from
WayStep's `WorkspaceSpecificBack` for the current workspace, else
`WorkspaceBack`, drawn with WayStep's own code; under another compositor
it uses `WorkspaceBack`.

## Using it

Set it as WayStep's locker:

```sh
waystep-wdwrite WindowMaker LockCommand '"waystep-lock -f"'
```

| Option | What it does |
| --- | --- |
| `-f`, `--daemonize` | Goes into the background once the screen is locked |
| `--ready-fd N` | Writes a newline to file descriptor `N` once the screen is locked |
| `-v`, `--version` | Prints the version |
| `-h`, `--help` | Prints the options |

The locked screen shows only the blurred background until you move the
pointer, click or type; then the panel appears, and it goes again after
15 seconds without input, clearing anything typed. Typing while it is
hidden goes into the password field.

Type your password and press Return or click Unlock. Escape or Ctrl+U
clears the field, and the password is cleared after 10 seconds without
typing. The status line says when a check is running, when the password
was wrong, when Caps Lock is on, and which keyboard layout is in use when
there is more than one. SIGUSR1 unlocks without a password, for scripts.

With fprintd and an enrolled finger, touching the reader (Touch ID on a
Mac) also unlocks. While the reader waits, the panel shows Use Password in
place of the password field. Start typing, or press Use Password or
Return, and the field appears; a finger still unlocks. The status line
says when a finger did not match. When the reader wants your password
first, after too many failed attempts or for the first unlock since boot,
the field shows at once and the status line says why.
Without fprintd, only the password unlocks.

If waystep-lock crashes, WayStep keeps the screen locked and black. Start
it again from another console (`WAYLAND_DISPLAY=wayland-0 waystep-lock`)
to unlock.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead) and which provides the widgets,
fonts, images, defaults domains and workspace backgrounds. Beyond
wstk's requirements it needs `wayland-client`,
`wayland-protocols` and PAM (Linux-PAM or OpenPAM).

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

**Install the PAM service file**, or no password will ever be accepted.
The install puts it in `PREFIX/etc/pam.d/waystep-lock`, but PAM only reads
`/etc/pam.d`, so with a prefix other than `/usr` copy it there:

```sh
install -m 644 data/pam/waystep-lock data/pam/waystep-lock-fingerprint /etc/pam.d/
```

The panel's pictures go in `PREFIX/share/waystep-lock`; without them the
panel leaves their place empty.

It checks the password as a console login does (`auth include login`).
`waystep-lock-fingerprint` runs `pam_fprintd` on its own, in a second
child, so waiting for a finger never holds up the password.

Like WayStep's other programs, it finds WayStep's data and global
defaults where it was built to look, else in `$XDG_DATA_DIRS/waystep`;
`WAYSTEP_PKGDATADIR` and `WAYSTEP_PKGCONFDIR` override both.

## Testing

`zig build test` runs the unit tests. `scripts/lock-test.sh` locks a
headless WayStep with two screens, one at scale 2, checks that the panel
shows and hides with input, types wrong passwords with the keyboard and
the Unlock button, unlocks with SIGUSR1 and with the right password, and
checks that a gradient background covers both screens. It checks
passwords against PAM services of its own, through a preloaded shim
(`scripts/pam-redirect.c`), so it never uses your account's password,
where `pam_faillock` would count its wrong ones, or the fingerprint
reader. It needs WayStep built in `../waystep/zig-out`, a C compiler,
Linux-PAM 1.4 or newer, and Python 3 to read pixels of the captures.

## How it keeps the password

The password is kept in one page of memory locked against swapping and
left out of core dumps, edited in place, and wiped after each check, after
10 seconds without typing and on exit. The field on screen holds only the
asterisks it draws. PAM runs in child processes forked before anything
else starts, as in swaylock, so the screens keep drawing while it checks.
The fingerprint child never sees the password.
waystep-lock refuses to run setuid.

Licence: GPL-2.0-or-later, like WayStep. See `COPYING`.
