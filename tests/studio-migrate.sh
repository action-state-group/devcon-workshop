#!/usr/bin/env bash
# studio-migrate.sh LAYER BASE: a home volume made by the older workshop image (BASE: x-deal-v0, the older store layout, one
# deal in it) opened by the Studio layer. `devcon8 trade` asks before it moves the store; no answer leaves the store as it
# was, and "y" moves it, keeps the deal and leaves a backup. Runs on the host. The mailbox and brain are placeholders and
# goose is a stand-in: nothing is sent and no login is needed.
set -euo pipefail
layer=${1:?studio-migrate.sh LAYER BASE} base=${2:?studio-migrate.sh LAYER BASE}
vol=devcon8-migrate-$$
trap 'docker volume rm -f "$vol" >/dev/null 2>&1 || true' EXIT
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; exit 1; }
in_image() { # IMAGE, script on stdin
  docker run --rm -i -v "$vol:/home/participant" --entrypoint bash "$1" -s
}

in_image "$base" >/dev/null <<'IN' || fail "the older image did not make its store"
set -euo pipefail
D=/opt/devcon8
capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
capsulectl plugin install "$D/bin/capsulectl-book" >/dev/null
capsulectl --profile deal deal init --dir "$HOME/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null
jq -n '{type:"purchase", channel:"agentboxnanda.org.agent_box",
  intent:{verbatim:"Buy me one digital fox sticker, 50 cents at most.", asked:{item:"digital fox sticker", quantity:1}, max_total_minor:50, allowed:["pay"]},
  who:{relay_address:"shop@agentboxnanda.org", payee:"shop@agentboxnanda.org"},
  terms:{item:"digital fox sticker", quantity:1, price_minor:50, currency:"USD"}, recourse:{rail:"simulated", refundable:false}}' >/tmp/open.json
capsulectl --profile deal deal open --deal-id deal-0000000000005aaa --records typed --input /tmp/open.json >/dev/null
mkdir -p "$HOME/.devcon8/agentbox" "$HOME/.config/goose"
echo placeholder >"$HOME/.devcon8/agentbox/key"
echo '{"id":"m1","address":"m1@agentboxnanda.org"}' >"$HOME/.devcon8/agentbox/mailbox.json"
echo 'GOOSE_PROVIDER: claude-acp' >"$HOME/.config/goose/config.yaml"
mkdir -p "$HOME/stand-in" && printf '#!/bin/sh\necho "stand-in goose: session closed"\n' >"$HOME/stand-in/goose" && chmod +x "$HOME/stand-in/goose"
IN

# shellcheck disable=SC2016  # the scripts expand in the container
out=$(echo 'PATH=$HOME/stand-in:$PATH; devcon8-studio </dev/null' | in_image "$layer" 2>&1) && fail "trade went on without an answer: $out"
grep -q 'older workshop image' <<<"$out" || fail "no question about the older store: $out"
grep -q 'not moved' <<<"$out" || fail "no question about the older store: $out"
# shellcheck disable=SC2016
echo '[ ! -e "$HOME/.local/share/capsule-deal/deal.db.v1.bak" ] && capsulectl --profile deal deal list --json | grep -q deal-0000000000005aaa' \
  | in_image "$base" >/dev/null || fail "an unanswered question changed the store"
ok "no answer: trade stops, and the older image still reads the store"

# shellcheck disable=SC2016
out=$(echo 'PATH=$HOME/stand-in:$PATH; { sleep 5; echo y; sleep 5; } | timeout 60 script -qec /opt/devcon8/lib/trade.sh /dev/null' \
  | in_image "$layer" 2>&1) || fail "trade failed after y: $out"
grep -q 'Move the store now' <<<"$out" || fail "y did not carry on to goose: $out"
grep -q 'stand-in goose' <<<"$out" || fail "y did not carry on to goose: $out"
# shellcheck disable=SC2016
echo 'test -s "$HOME/.local/share/capsule-deal/deal.db.v1.bak" && capsulectl --profile deal deal list --json | grep -q deal-0000000000005aaa' \
  | in_image "$layer" >/dev/null || fail "the moved store lost the deal or left no backup"
ok "y: the store is moved, the deal is still listed, a backup is left"
