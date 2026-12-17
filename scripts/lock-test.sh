#!/bin/sh
# Locks a headless WayStep with two outputs (the second at scale 2),
# types a wrong password, then unlocks with SIGUSR1, checking that the
# screen stays locked until then, and with the right password.
#
# PAM reads the test's own services (scripts/pam-redirect.c, preloaded),
# where the password is "right-password": nothing is checked against
# your account, so its pam_faillock count is left alone, and the
# fingerprint reader is never used.
#
# Usage: scripts/lock-test.sh
#
# Needs a built WayStep beside this tree (../waystep/zig-out) and a built
# waystep-lock (zig build). Runs WayStep with a fresh HOME and prints one
# line per check; exits 1 if any failed. Captures go to
# .amp/in/artifacts/lock-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
LOCK=$ROOT/zig-out/bin/waystep-lock

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$LOCK"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/lock-test.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	# PAM from the test's own services, never /etc/pam.d: one password
	# opens it, and the fingerprint service always refuses.
	cc -shared -fPIC -o "$TMP/pam-redirect.so" "$ROOT/scripts/pam-redirect.c" -lpam
	mkdir "$TMP/pam.d"
	printf '#!/bin/sh\n[ "$(tr -d "\\000")" = right-password ]\n' >"$TMP/check-password"
	chmod +x "$TMP/check-password"
	echo "auth required pam_exec.so quiet expose_authtok $TMP/check-password" >"$TMP/pam.d/waystep-lock"
	echo "auth required pam_deny.so" >"$TMP/pam.d/waystep-lock-fingerprint"
	echo "auth required pam_deny.so" >"$TMP/pam.d/other"
	# Only HOME is written: no XDG directories from the caller.
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	# A tiled icon as the background, so the blur shows.
	HOME="$TMP/home" "$WS/zig-out/bin/waystep-wdwrite" WindowMaker WorkspaceBack \
		"(tpixmap, \"$WS/data/WindowMaker/Icons/GNUstep.png\", black)"
	env -u DISPLAY HOME="$TMP/home" LT_TMP="$TMP" timeout 120 "$WS/zig-out/bin/waystep" \
		--headless 1024x768,800x600@2 --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${LT_TMP:?}
OUT=$TMP/out
export LD_PRELOAD="$TMP/pam-redirect.so" WAYSTEP_LOCK_TEST_PAMDIR="$TMP/pam.d"
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}
ctl() { "$CTL" "$@" >/dev/null; }
running() { if kill -0 "$1" 2>/dev/null; then echo yes; else echo no; fi; }
# panel FILE: whether the capture shows the panel, by its grey just left
# of the first output's centre (the capture is at scale 2), below the
# password field.
panel() {
	if [ "$(python3 -I "$ROOT/scripts/pixel.py" "$1" 724 888)" = d8d8d8 ]; then echo shown; else echo hidden; fi
}

sleep 0.5
ctl capture "$ART/lock-before.png"

"$LOCK" >"$TMP/lock.log" 2>&1 &
PID=$!
# The blur renders on a thread; give it time.
sleep 3
# Only the background until there is input.
ctl capture "$ART/lock-locked.png"
check "locks and keeps running" yes "$(running $PID)"
check "the panel hides until there is input" hidden "$(panel "$ART/lock-locked.png")"

# Typing shows the panel, with what was typed.
for k in w r o n g; do ctl key "$k"; done
sleep 0.3
ctl capture "$ART/lock-typed.png"
check "typing shows the panel" shown "$(panel "$ART/lock-typed.png")"
ctl key Return
sleep 2
ctl capture "$ART/lock-wrong.png"
check "a wrong password leaves it locked" yes "$(running $PID)"

# Clicking Unlock submits too. The 380-pixel panel is centred on the
# 1024x768 output; its button ends 20 pixels in from the right, about
# 80 wide, below the name and a line of text.
for k in x y z; do ctl key "$k"; done
ctl motion 650 400
ctl button 1 click
sleep 2
ctl capture "$ART/lock-wrong2.png"
check "clicking Unlock checks the password" 2 "$(grep -c 'pam_authenticate failed' "$TMP/lock.log")"
check "still locked after two wrong passwords" yes "$(running $PID)"

# 15 seconds without input hide the panel; moving the pointer shows it.
ctl key a
sleep 16
ctl capture "$ART/lock-idle.png"
check "15 seconds without input hide the panel" hidden "$(panel "$ART/lock-idle.png")"
ctl motion 300 300
sleep 0.5
ctl capture "$ART/lock-moved.png"
check "moving the pointer shows it again" shown "$(panel "$ART/lock-moved.png")"

kill -USR1 $PID
STATUS=0
wait $PID || STATUS=$?
check "SIGUSR1 unlocks and exits 0" 0 "$STATUS"

# The right password unlocks.
"$LOCK" >/dev/null 2>&1 &
PID=$!
sleep 1
for k in r i g h t minus p a s s w o r d Return; do ctl key "$k"; done
sleep 2
RUNNING=$(running $PID)
[ "$RUNNING" = yes ] && kill -9 $PID
STATUS=0
wait $PID || STATUS=$?
# Exits 0, so it was not a crash.
check "the right password unlocks" "no 0" "$RUNNING $STATUS"
sleep 0.5
ctl capture "$ART/lock-after.png"
cp "$TMP/lock.log" "$ART/lock-test.log"

# -f returns once the screen is locked and leaves the lock running, as
# WayStep's LockCommand expects.
STATUS=0
timeout 10 "$LOCK" -f || STATUS=$?
check "-f returns 0 once locked" 0 "$STATUS"
# Moving the pointer onto a lock surface whose panel has never been
# shown there must not end the lock.
ctl motion 200 200
sleep 1
# Matched by this build's path, so a lock from another session is left alone.
DPID=$(pgrep -n -f "^$LOCK -f$" || true)
check "-f leaves the lock running" yes "$([ -n "$DPID" ] && echo yes || echo no)"
[ -n "$DPID" ] && kill -USR1 "$DPID"

# A gradient comes from WayStep's code as one column to stretch over the
# layout; the second output shows its part, not the plain dark grey.
"$WS/zig-out/bin/waystep-wdwrite" WindowMaker WorkspaceBack '(vgradient, red, blue)'
"$LOCK" >/dev/null 2>&1 &
PID=$!
sleep 3
ctl capture "$ART/lock-gradient.png"
kill -USR1 $PID
wait $PID || true
check "a gradient covers the second output" no \
	"$([ "$(python3 -I "$ROOT/scripts/pixel.py" "$ART/lock-gradient.png" 2300 100)" = 303030 ] && echo yes || echo no)"
