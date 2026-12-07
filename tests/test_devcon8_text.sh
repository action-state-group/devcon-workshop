#!/usr/bin/env bash
# test_devcon8_text.sh: what a participant reads first (devcon-workshop#103, #104, #105), run from the
# checkout with a throwaway HOME. `devcon8 help` gives the sticker trade's steps in the order the code
# enforces (lib/trade.sh: a brain and a mailbox first) without `join`, says what each step asks for, and
# keeps real money separate and optional; the invite prompt says where the invite comes from and that
# the sticker trade needs none; `doctor` ends with a plain verdict at the memory and disk thresholds.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
dc() { D=$root HOME=$T/home bash "$root/bin/devcon8" "$@"; }

help=$(dc help) || fail "devcon8 help exited non-zero"
# section NAME: the lines from the heading that starts with NAME up to the next blank line.
section() { awk -v h="$1" 'index($0, h) == 1 {on = 1} on && /^$/ {exit} on' <<<"$help"; }
trade=$(section "The sticker trade")
[ -n "$trade" ] || fail "help has no sticker trade section"
line() { grep -n -- "$1" <<<"$trade" | head -1 | cut -d: -f1; }
b=$(line "1. devcon8 brain claude|codex"); n=$(line "2. devcon8 nanda <email>"); t=$(line "3. devcon8 trade")
[ -n "$b" ] && [ -n "$n" ] && [ -n "$t" ] && [ "$b" -lt "$n" ] && [ "$n" -lt "$t" ] || fail "sticker trade steps not numbered brain, nanda, trade: $trade"
grep -q "join" <<<"$trade" && fail "the sticker trade section names join, which it does not need"
grep -q "nothing real is paid" <<<"$trade" || fail "the sticker trade section does not say nothing real is paid"
grep -q "No invite" <<<"$trade" || fail "the sticker trade section does not say it needs no invite"
grep -q "Asks you to sign in" <<<"$trade" || fail "brain: what it asks for is missing"
grep -q "six-digit code" <<<"$trade" || fail "nanda: what it asks for is missing"
grep -q "stops and asks you in the chat" <<<"$trade" || fail "trade: what it asks for is missing"
grep -q "Agent Box mailbox: its own address" <<<"$trade" || fail "Agent Box mailbox has no plain meaning on first use"
grep -q "NANDA Index, a" <<<"$trade" || fail "NANDA Index has no plain meaning on first use"
grep -q -- "--pay lexe" <<<"$trade" && fail "real money is mixed into the simulated trade's steps"
money=$(section "Real money (optional")
[ -n "$money" ] || fail "no separate optional real-money section"
grep -q "devcon8 trade --pay lexe" <<<"$money" || fail "trade --pay lexe is not in the real-money section"
[ "$(grep -n "^The sticker trade" <<<"$help" | cut -d: -f1)" -lt "$(grep -n "^Real money" <<<"$help" | cut -d: -f1)" ] \
  || fail "real money comes before the sticker trade"
grep -q "invite the workshop" <<<"$(section "The mesh demo")" || fail "join's line does not say where the invite comes from"
ok "help: sticker trade steps in order, what each asks for, plain names, real money separate"

# The invite prompt, answered with an empty line: the guidance shows, then it stops without starting a node.
out=$(printf '\n' | dc join 2>&1) && fail "join with no invite did not stop"
for want in "workshop host hands it out" "needs no invite" "Ctrl-C" "nothing real is paid" "no invite pasted"; do
  grep -q "$want" <<<"$out" || fail "join prompt lacks \"$want\": $out"
done
[ ! -e "$T/home/.devcon8/join.txt" ] || fail "join saved an empty invite"
ok "join: says where the invite comes from, that the sticker trade needs none and pays nothing real"

# doctor's verdict at and around both thresholds (7 GiB of memory, 3 GiB of free disk).
verdict() { (D=$root HOME=$T/home; . "$root/lib/common.sh"; doctor_verdict "$1" "$2"); }
g=$((1024 * 1024))
v=$(verdict $((7 * g)) $((3 * g)))
grep -q "S08 (catching a lying node): enough memory" <<<"$v" || fail "7 GiB is not enough: $v"
grep -q "model files" <<<"$v" && fail "3 GiB free reported as too little: $v"
v=$(verdict $((7 * g - 1)) $((3 * g)))
grep -q "probably not enough memory" <<<"$v" || fail "just under 7 GiB not reported: $v"
grep -q "Docker Desktop > Settings > Resources > Memory" <<<"$v" || fail "no way to raise memory given: $v"
v=$(verdict $((7 * g)) $((3 * g - 1)))
if ! { grep -q "): enough memory" <<<"$v" && grep -q "may not fit: 2 GiB free" <<<"$v"; }; then fail "low disk not reported alone: $v"; fi
v=$(verdict $((2 * g)) $((1 * g)))
if ! { grep -q "probably not enough memory" <<<"$v" && grep -q "may not fit" <<<"$v"; }; then fail "low memory and disk together: $v"; fi
for v in "$(verdict $((2 * g)) $((1 * g)))" "$(verdict $((16 * g)) $((50 * g)))"; do
  grep -q "sticker trade" <<<"$v" || fail "verdict does not name the sticker trade: $v"
done
ok "doctor: verdict at the 7 GiB memory and 3 GiB disk thresholds, all four combinations"
# A container limit below the machine's memory is the one measured; "max" (no limit) leaves the machine's memory.
printf '%s\n' 2147483648 > "$T/cg-limit"; printf 'max\n' > "$T/cg-max"
# shellcheck disable=SC2031 # root is set once at the top; the subshells only read it
memlim() { (D=$root HOME=$T/home; . "$root/lib/common.sh"; DEVCON8_CGROUP_MEM=$1 mem_kb_limited); }
limited=$(memlim "$T/cg-limit")
[ "$limited" = 2097152 ] || fail "doctor: a 2 GiB container limit measured $limited KiB"
unlimited=$(memlim "$T/cg-max")
[ "$unlimited" = "$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null)" ] || [ ! -r /proc/meminfo ] || fail "doctor: no container limit changed the memory measured"
ok "doctor: the container's own memory limit is measured, not only /proc/meminfo"
