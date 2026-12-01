#!/usr/bin/env bash
# test_devcon8_text.sh: what a participant reads first (devcon-workshop#103, #105), run from the
# checkout with a throwaway HOME. `devcon8 help` gives the sticker trade's steps in the order the code
# enforces (lib/trade.sh: a brain and a mailbox first) without `join`, says what each step asks for, and
# keeps real money separate and optional; the invite prompt says where the invite comes from and that
# the sticker trade needs none.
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

