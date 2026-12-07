#!/usr/bin/env bash
# test_nanda.sh: devcon8 nanda against a fake gateway (tests/fake_agentbox.py) that answers as the
# real one did for a key rejoining an already-verified mailbox. The step must still ask for the code
# and verify this key before it takes the duty (found 10-31: it skipped the prompt, then got 409).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'kill "$srv" 2>/dev/null || true; rm -rf "$T"' EXIT
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -I "$here/fake_agentbox.py" "$port" "$T/requests.log" & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
out=$(printf 'y\n123456\n' | HOME=$T/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  bash "$here/../lib/nanda.sh" p@example.com 2>&1) || { echo "$out"; echo "FAIL nanda.sh exited non-zero"; exit 1; }
# The prompt text shows only on a terminal (read -p); the request log shows the code was asked for.
grep -q '/verify {"code": "123456"}' "$T/requests.log" || { cat "$T/requests.log"; echo "FAIL the code was not asked for"; exit 1; }
v=$(grep -n "/verify" "$T/requests.log" | head -1 | cut -d: -f1)
d=$(grep -n "/duty" "$T/requests.log" | tail -1 | cut -d: -f1)   # the duty taken; an earlier probe is refused
if [ -z "$v" ] || [ -z "$d" ] || [ "$v" -ge "$d" ]; then cat "$T/requests.log"; echo "FAIL verify must come before duty"; exit 1; fi
[ -f "$T/home/.devcon8/agentbox/verified" ] || { echo "FAIL no verified marker"; exit 1; }
echo "ok   nanda: an unverified key that rejoined a verified mailbox is asked for the code, then takes the duty"
kill "$srv"; wait "$srv" 2>/dev/null || true

# A volume an older image set up: key and mailbox present, the key verified and on duty, no marker.
# It must not be asked for a code that will never come.
U=$T/old; mkdir -p "$U/home/.devcon8/agentbox"; : > "$U/requests.log"
printf 'test-token\n' > "$U/home/.devcon8/agentbox/key"
echo '{"id":"m1","address":"m1@agentboxnanda.org","existing":false}' > "$U/home/.devcon8/agentbox/mailbox.json"
python3 -I "$here/fake_agentbox.py" "$port" "$U/requests.log" verified & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
out=$(HOME=$U/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  bash "$here/../lib/nanda.sh" p@example.com < /dev/null 2>&1) || { echo "$out"; echo "FAIL the old volume's run failed"; exit 1; }
if grep -q "/verify" "$U/requests.log"; then cat "$U/requests.log"; echo "FAIL a verified key was asked for a code"; exit 1; fi
[ -f "$U/home/.devcon8/agentbox/verified" ] || { echo "FAIL no marker after the duty check"; exit 1; }
echo "ok   nanda: a key an older image verified (no marker) is not asked for a code"
kill "$srv"; wait "$srv" 2>/dev/null || true

# A new signup against a gateway that would grant the duty to an unverified key: the code is still asked.
N=$T/new; mkdir -p "$N"; : > "$N/requests.log"
python3 -I "$here/fake_agentbox.py" "$port" "$N/requests.log" lenient & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
out=$(printf 'y\n123456\n' | HOME=$N/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  bash "$here/../lib/nanda.sh" p@example.com 2>&1) || { echo "$out"; echo "FAIL the new signup failed"; exit 1; }
grep -q '/verify {"code": "123456"}' "$N/requests.log" || { cat "$N/requests.log"; echo "FAIL a new key skipped its code"; exit 1; }
echo "ok   nanda: a new key is always asked for its code, whatever the duty answer"
kill "$srv"; wait "$srv" 2>/dev/null || true

# A mailbox with history joined from a new volume starts after the newest message, so `mbx wait`
# never replays an earlier run; a cursor already on the volume is left alone.
[ "$(cat "$N/home/.devcon8/agentbox/cursor")" = 7 ] || { echo "FAIL a new volume's cursor is not the newest seq"; exit 1; }
echo "ok   nanda: a new volume with inbox history starts its cursor at the newest seq (no replay)"
python3 -I "$here/fake_agentbox.py" "$port" "$N/requests.log" verified & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
echo 3 > "$N/home/.devcon8/agentbox/cursor"
HOME=$N/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  bash "$here/../lib/nanda.sh" p@example.com < /dev/null >/dev/null 2>&1 || { echo "FAIL the same-volume rerun failed"; exit 1; }
[ "$(cat "$N/home/.devcon8/agentbox/cursor")" = 3 ] || { echo "FAIL an existing cursor was changed"; exit 1; }
echo "ok   nanda: the same volume keeps its cursor"
kill "$srv"; wait "$srv" 2>/dev/null || true

# A failed history read must not leave a cursor (a stored 0 would replay everything for good); the rerun can set it.
F=$T/fail; mkdir -p "$F/home/.devcon8/agentbox"; : > "$F/requests.log"
printf 'test-token\n' > "$F/home/.devcon8/agentbox/key"
echo '{"id":"m1","address":"m1@agentboxnanda.org","existing":false}' > "$F/home/.devcon8/agentbox/mailbox.json"
python3 -I "$here/fake_agentbox.py" "$port" "$F/requests.log" verified inbox500 & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
if HOME=$F/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  bash "$here/../lib/nanda.sh" p@example.com < /dev/null >/dev/null 2>&1; then echo "FAIL nanda succeeded with an unreadable inbox"; exit 1; fi
[ ! -e "$F/home/.devcon8/agentbox/cursor" ] || { echo "FAIL a cursor was written after a failed history read"; exit 1; }
echo "ok   nanda: a failed history read leaves no cursor and fails the step"
kill "$srv"; wait "$srv" 2>/dev/null || true

# On a terminal the code is not echoed (a pipe never echoes, so this needs a pseudo-terminal). stdout
# is captured apart: the newline after the code must follow the prompt on the terminal (stderr).
P=$T/pty; mkdir -p "$P"; : > "$P/requests.log"
python3 -I "$here/fake_agentbox.py" "$port" "$P/requests.log" & srv=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$port/api/v1/me" >/dev/null 2>&1 && break; sleep 0.1; done
HOME=$P/home MBX_BASE="http://127.0.0.1:$port" NANDA_INDEX="http://127.0.0.1:$port" \
  python3 -I - "$here/../lib/nanda.sh" <<'PY' || { echo "FAIL the code prompt on a terminal"; exit 1; }
import os, pty, select, subprocess, sys, tempfile, termios, time
master, slave = pty.openpty()
out = tempfile.TemporaryFile()
child = subprocess.Popen(["bash", sys.argv[1], "p@example.com"], stdin=slave, stdout=out, stderr=slave, start_new_session=True)
seen = bytearray()

def drain(wait):
    end = time.monotonic() + 1   # bounded: a closed terminal stays readable and returns nothing
    while time.monotonic() < end and select.select([master], [], [], wait)[0]:
        try:
            data = os.read(master, 4096)
        except OSError:
            data = b""
        if not data:
            time.sleep(wait)
            return
        seen.extend(data)

def until(done, what):
    deadline = time.monotonic() + 20
    while not done():
        if time.monotonic() > deadline or child.poll() is not None:
            sys.exit("%s: %r" % (what, bytes(seen)))
        drain(0.05)

try:
    until(lambda: b"[y/N] " in seen, "no signup question")
    os.write(master, b"y\r")
    until(lambda: b"code from that email: " in seen, "no code prompt")
    # bash turns echo off around the prompt; wait for it briefly, then type either way.
    end = time.monotonic() + 2
    while termios.tcgetattr(slave)[3] & termios.ECHO and time.monotonic() < end:
        time.sleep(0.01)
    os.write(master, b"123456\r")
    until_end = time.monotonic() + 30
    while child.poll() is None and time.monotonic() < until_end:
        drain(0.05)
    drain(0.2)
    if child.poll() != 0:
        sys.exit("exit %s: %r" % (child.poll(), bytes(seen)))
    out.seek(0)
    if b"123456" in seen or b"123456" in out.read():
        sys.exit("the code was echoed: %r" % bytes(seen))
    if b"code from that email: \r\n" not in seen:
        sys.exit("no newline after the code: %r" % bytes(seen))
finally:
    if child.poll() is None:
        child.kill()
PY
grep -q '/verify {"code": "123456"}' "$P/requests.log" || { cat "$P/requests.log"; echo "FAIL the typed code did not reach verify"; exit 1; }
echo "ok   nanda: on a terminal the code is not echoed and the next output starts on a new line"
kill "$srv"; wait "$srv" 2>/dev/null || true
