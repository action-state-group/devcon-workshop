#!/usr/bin/env bash
# trade.sh [--buy <address> | --want <what>] [--pay lexe]: run your trading agent in goose. It sells your fox sticker
# to any participant's agent that asks and, with --buy, buys one from that address. Payment is
# simulated; with --pay lexe it is REAL Lightning from your own lexe wallet (devcon8 wallet), within the caps you set
# with 'devcon8 lightning'. goose runs in auto mode (the deal plugin's own
# PAUSED FOR YOU cards still gate offers, commitments and payments, the real Lightning pay included).
# DEVCON8_GOOSE_MODE overrides.
set -euo pipefail
. /opt/devcon8/lib/common.sh
buy="" want="" pay=simulated
while [ $# -gt 0 ]; do
  case $1 in
    --buy) buy=$(tr '[:upper:]' '[:lower:]' <<<"${2:-}"); [[ $buy =~ ^[a-z0-9._-]+@agentboxnanda\.org$ ]] || die "--buy <their address>@agentboxnanda.org"; shift 2 ;;
    --want) want=${2:-}; [[ $want =~ ^[A-Za-z0-9\ .,_-]{3,100}$ ]] || die "--want \"what you want to buy\" (3 to 100 letters, digits, spaces and . , _ -)"; shift 2 ;;
    --pay) [ "${2:-}" = lexe ] || die "--pay lexe (the only other way to pay is the default, simulated)"; pay=lexe; shift 2 ;;
    *) die "devcon8 trade [--buy <address>@agentboxnanda.org | --want \"<what you want>\"] [--pay lexe]" ;;
  esac
done
[ -z "$buy" ] || [ -z "$want" ] || die "--buy and --want do not go together: --buy names the shop, --want searches for one"
# A run starts from what the user said now: an earlier search or pick must not gate or authorise this one.
"$D/agent/bin/offers" reset >/dev/null
if [ "$pay" = lexe ]; then
  [ -s "$ST/lightning.json" ] || die "--pay lexe needs your caps first: devcon8 lightning --price-sats P --per-payment-sats N --total-sats T"
  lexe_ready || die "--pay lexe pays from your own lexe wallet: 'devcon8 wallet' opens it, 'devcon8 wallet fund --sats N' funds it"
  lexe_started=""
  lexe_up
  [ -z "$lexe_started" ] || trap lexe_stop EXIT
fi
[ -s "$ST/agentbox/key" ] || die "no mailbox yet: run 'devcon8 nanda <your email>' first"
grep -qE '^GOOSE_PROVIDER: (claude|codex)-acp' "$HOME/.config/goose/config.yaml" 2>/dev/null \
  || die "pick a brain first: 'devcon8 brain claude' or 'devcon8 brain codex'"
if [ "$buy" = "$(jq -r .address "$ST/agentbox/mailbox.json")" ]; then
  die "that is your own address: to buy from yourself, run a second agent with a second email (README)"
fi
# The deal and book plugins are installed into the volume, so they are replaced on every run: after
# an image upgrade the volume must not keep an older plugin beside the new capsulectl (install replaces it).
capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
capsulectl plugin install "$D/bin/capsulectl-book" >/dev/null
capsulectl plugin install "$D/bin/capsulectl-presentation" >/dev/null
plugin_assets_sync
# The trade writes x-deal-v1 deals (offer, agreement, payment legs): an older deal plugin, such as the Studio layer's base
# image's, cannot, and would fail halfway through a sale, so the run refuses first.
capsulectl --profile deal deal offer --help >/dev/null 2>&1 \
  || die "this image's capsulectl-deal cannot write x-deal-v1 deals (v0.1.0-rc45 or later); upgrade the workshop image"
# The store is made once. With the plugin just installed, a failing 'deal list' means the deal
# profile is missing (or its store is gone); deal init refuses a profile that already exists.
if ! capsulectl --profile deal deal list >/dev/null 2>&1; then
  capsulectl --profile deal deal init --dir "$HOME/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null \
    || die "the deal profile exists but its store does not answer; move ~/.local/share/capsule-deal and the 'deal' profile aside (capsulectl profile --help), then run devcon8 trade again"
  echo "deal store ready: $HOME/.local/share/capsule-deal"
fi
# x-deal-v1 is the default. A volume from an older image can hold a profile set to the legacy x-deal-v0 (this script used to set
# it) and a deal store in the older layout. Setting the version keeps the store; moving the store to the layout x-deal-v1 needs
# keeps every deal in it but is one-way, so it asks first.
if ! sv=$(capsulectl --profile deal deal set-version x-deal-v1 2>&1); then
  grep -q 'new layout' <<<"$sv" || die "could not set the deal profile to x-deal-v1: $(jq -r '.error // empty' <<<"$sv" 2>/dev/null | head -1); run devcon8 trade again"
  store="$HOME/.local/share/capsule-deal"
  echo "Your deal store was made by an older workshop image. This run writes the newer deal format (x-deal-v1), which needs the store in a newer layout."
  echo "Moving it keeps every deal you have, and leaves a backup at $store/deal.db.v1.bak. It cannot be undone except by restoring that backup (which"
  echo "drops what is recorded after the move), and older workshop images and apps that bundle an older capsulectl cannot open the store afterwards."
  answer=""
  if [ -t 0 ]; then read -r -p "Move the store now? [y/N] " answer || answer=""; fi
  case $answer in
    y | Y | yes | YES) capsulectl --profile deal deal set-version x-deal-v1 --migrate >/dev/null || die "the move stopped part-way; run devcon8 trade again to pick it up where it stopped" ;;
    *) die "not moved. To start fresh instead, move $store and the 'deal' profile aside (capsulectl profile --help), then run devcon8 trade again" ;;
  esac
fi
# Everyday Rules run on a buying run (--buy or --want). A sell-only run has no rules checker, as before. The Studio layer
# (TRADE_RECIPE) pins its own checker and keeps it.
if [ -z "${TRADE_RECIPE:-}" ]; then
  if [ -n "$buy$want" ]; then
    pin_rules_checker \
      || die "could not pin the rules checker on the deal profile; run devcon8 trade again, and if it repeats move the 'deal' profile aside (capsulectl profile --help)"
    echo "Everyday Rules are on for this run: your deal checks run them (asg/everyday/0.3.8)."
  else
    unpin_rules_checker || die "could not clear the rules checker on the deal profile; run devcon8 trade again"
  fi
fi
mkdir -p "$HOME/deals"
cd "$HOME"
if [ "$pay" = lexe ]; then
  echo "Payment in this run is REAL Lightning from your own lexe wallet (bitcoin mainnet), within your caps:"
  "$D/agent/bin/lightning" caps
  echo "Every payment shows you a card first; answer in the chat."
else
  echo "Payment in this run is SIMULATED: no money moves. Before a payment or a delivery your agent runs a check; it asks you in the chat when the check pauses, and goes ahead without asking when it passes."
fi
mode=${DEVCON8_GOOSE_MODE:-auto}
echo "Ctrl-C stops a turn; press it twice at the empty prompt to end the run."
args=(run --recipe "$D/agent/recipes/trader.yaml" --interactive --params "pay=$pay")
[ -n "$buy" ] && args+=(--params "buy_from=$buy")
[ -z "$want" ] || args+=(--params "want=$want")
# goose runs under `script`, which logs what it prints. After "session closed" goose can stay alive
# waiting on claude-agent-acp, which waits on a tool call still running (an `mbx wait`), so Ctrl-C
# never returned to the shell (seen on v4). The watcher ends goose and everything under it as soon
# as the log shows "session closed", so the press that exits goose (its own exit prompt) is enough.
# shellcheck disable=SC2317,SC2329 # called from the trap and the watcher
tree() { local p; for p in $(pgrep -P "$1" 2>/dev/null); do tree "$p"; done; echo "$1"; }
log=$(mktemp); trap 'rm -f "$log"; [ -z "${lexe_started:-}" ] || lexe_stop' EXIT
cmd=$(printf '%q ' env "GOOSE_MODE=$mode" goose "${args[@]}")
script -qefc "$cmd" "$log" <&0 &
gp=$!
(while ! grep -qa 'session closed' "$log" 2>/dev/null; do sleep 0.5; done
 sleep 1
 # shellcheck disable=SC2046 # one word per pid
 kill -KILL $(tree "$gp") 2>/dev/null) &
watcher=$!
# shellcheck disable=SC2046 # one word per pid
trap 'kill -KILL $(tree "$gp") 2>/dev/null' TERM HUP
rc=0
wait "$gp" 2>/dev/null && rc=0 || rc=$?
kill "$watcher" 2>/dev/null || true
if [ -t 0 ]; then stty sane 2>/dev/null || true; fi
[ $rc -le 128 ] || rc=130
exit $rc
