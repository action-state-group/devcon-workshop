#!/usr/bin/env bash
# test_trade_protocol.sh: the sticker sale's messages, buyer and seller each through mbx, against a
# fake gateway that enforces the real conversation rule (tests/fake_conversations.py): the seller may
# not confirm; the buyer confirms its own latest accept once the delivery has arrived. The x-deal-v1 files ride along:
# offer, agreements, payer and payee legs (agent/bin/mbx ATTACH).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
MBX=$here/../agent/bin/mbx
T=$(mktemp -d); trap 'kill "$srv" 2>/dev/null || true; rm -rf "$T"' EXIT
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -I "$here/fake_conversations.py" "$port" & srv=$!
for _ in $(seq 50); do if curl -s -o /dev/null "http://127.0.0.1:$port/"; then break; fi; sleep 0.1; done
as() { local who=$1; shift; mkdir -p "$T/$who/.devcon8/agentbox"; printf 'tok-%s' "$who" > "$T/$who/.devcon8/agentbox/key"
       HOME=$T/$who MBX_BASE="http://127.0.0.1:$port" python3 -I "$MBX" "$@"; }
fail() { echo "FAIL $*" >&2; exit 1; }
STICKER=$here/../agent/fixtures/sticker.png
DIGEST=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STICKER")
TERMS='{"item":"digital fox sticker","quantity":1,"price_minor":50,"currency":"USD"}'

KEY=$(printf 'ab%.0s' $(seq 32))
# a request names no files, only the buyer's deal key; anything else is refused before it is sent
if as buyer send shop@agentboxnanda.org "One fox sticker, please." '{"deal_key":"nope"}' 2>/dev/null; then fail "mbx send took a bad deal key"; fi
if as buyer send shop@agentboxnanda.org "One fox sticker, please." "{\"deal_key\":\"$KEY\",\"x\":1}" 2>/dev/null; then fail "mbx send took an extra constraint"; fi
for bad in "" '{}' "{\"deal_key\":\"$KEY\n\"}" "{\"deal_key\":\"$(tr a-f A-F <<<"$KEY")\"}"; do
  if [ -z "$bad" ]; then
    set +e; err=$(as buyer send shop@agentboxnanda.org "One fox sticker, please." 2>&1 >/dev/null); rc=$?; set -e
    [ "$rc" = 2 ] || fail "mbx send without a key exited $rc, not 2"
    [ "$(wc -l <<<"$err" | tr -d ' ')" = 1 ] || fail "mbx send without a key is not one line: $err"
    grep -q "^mbx: usage: mbx send" <<<"$err" || fail "mbx send without a key does not say how to send: $err"
  else ! as buyer send shop@agentboxnanda.org "One fox sticker, please." "$bad" 2>/dev/null || fail "mbx send took a bad key: $bad"; fi
done
conv=$(as buyer send shop@agentboxnanda.org "One fox sticker, please." "{\"deal_key\":\"$KEY\"}" | jq -r .conversation)
req=$(as seller wait 5); [ "$(jq -r '.kind+" "+.constraints.deal_key' <<<"$req")" = "request $KEY" ] || fail "seller got no request with the buyer's deal key: $req"
echo '{"agent_input":{"body":{"role":"seller"}}}' > "$T/offer.sent.json"
CONS="\"deal_id\":\"deal-1\",\"offer_digest\":\"$(printf a%.0s {1..64})\",\"terms\":$TERMS,\"content_digest\":\"$DIGEST\",\"price_cents\":50"
# a History staple over 64 KiB goes with the offer: the whole request still fits the gateway's limit
python3 -I -c 'import hashlib,json,sys; json.dump({"staple":[hashlib.sha256(b"%d"%i).hexdigest()*20 for i in range(60)]}, open(sys.argv[1],"w"))' "$T/history-staple.json"
[ "$(wc -c <"$T/history-staple.json")" -gt 65536 ] || fail "the test staple is too small to matter"
prop=$(as seller reply "$conv" proposal "Fox sticker, 50 cents." "{$CONS}" --attach "$T/offer.sent.json" --attach "$T/history-staple.json" | jq -r .message_id)
got=$(as buyer wait 5); [ "$(jq -r '.kind+" "+.you_are+" "+.constraints.content_digest+" "+(.files|map(split("/")|last)|join(","))' <<<"$got")" = "proposal buyer $DIGEST offer.sent.json,history-staple.json" ] || fail "buyer's view of the proposal: $got"
cmp -s "$T/history-staple.json" "$(jq -r '.files[1]' <<<"$got")" || fail "the staple did not arrive unchanged"
# the buyer agrees first (the offer's recipient), the seller answers with its agreement in a proposal of its own
echo '{"agreement":"buyer"}' > "$T/buyer-agreement.json"
as buyer reply "$conv" accept "Agreed." "{\"proposalId\":\"$prop\",\"deal_id\":\"deal-1\",\"paid\":false}" --attach "$T/buyer-agreement.json" >/dev/null
acc=$(as seller wait 5); [ "$(jq -r '.kind+" "+(.files|map(split("/")|last)|join(","))' <<<"$acc")" = "accept buyer-agreement.json" ] || fail "seller's view of the agreement accept: $acc"
echo '{"agreement":"seller"}' > "$T/seller-agreement.json"
prop2=$(as seller reply "$conv" proposal "Agreed, pay now." "{$CONS}" --attach "$T/seller-agreement.json" | jq -r .message_id)
got=$(as buyer wait 5); [ "$(jq -r '.kind+" "+(.files|map(split("/")|last)|join(","))' <<<"$got")" = "proposal seller-agreement.json" ] || fail "buyer's view of the seller's agreement: $got"
[ "$(jq -r .same_as_first_proposal <<<"$got")" = true ] || fail "the second proposal does not say it matches the first: $got"
echo '{"leg":"payer"}' > "$T/payer-leg.json"
as buyer reply "$conv" accept "Paid." "{\"proposalId\":\"$prop2\",\"deal_id\":\"deal-1\",\"paid\":true}" --attach "$T/payer-leg.json" >/dev/null
acc=$(as seller wait 5); [ "$(jq -r '.kind+" "+(.files|map(split("/")|last)|join(","))' <<<"$acc")" = "accept payer-leg.json" ] || fail "seller's view of the payer leg: $acc"
# the old x-deal-v0 files are not carried any more
echo '{}' > "$T/buyer-terms.json"
if as buyer reply "$conv" accept "Paid." "{\"proposalId\":\"$prop2\",\"paid\":true}" --attach "$T/buyer-terms.json" 2>/dev/null; then fail "mbx carried a v0 terms leg"; fi
# The seller may not confirm (the real gateway's 409); mbx does not even offer it.
if as seller confirm "$conv" "Delivered." 2>/dev/null; then fail "the seller could confirm"; fi
if as seller reply "$conv" confirm "Delivered." 2>/dev/null; then fail "mbx reply sent a confirm"; fi
# A delivery whose file is missing fails with one plain line, no traceback, and sends nothing.
set +e; err=$(as seller deliver "$conv" deal-1 "Your fox sticker." --attach "$T/nope/sticker.png" 2>&1 >/dev/null); rc=$?; set -e
[ "$rc" != 0 ] || fail "a delivery of a missing file exited 0"
[ "$(wc -l <<<"$err" | tr -d ' ')" = 1 ] || fail "a missing delivery file is not one line: $err"
grep -q '^mbx: cannot read sticker.png' <<<"$err" || fail "a missing delivery file is not a plain mbx line: $err"
# A request with no deal key (a stray message from a buyer's agent) arriving while the deal is open never reaches the seller's model:
# its wait drops it (a log line only) and times out, and the open deal's delivery still goes out.
curl -s -o /dev/null -X POST "http://127.0.0.1:$port/api/v1/messages" -H "Authorization: Bearer tok-buyer" -H "Content-Type: application/json" \
  -d '{"to":"urn:air:host39.org:personal:shop@agentboxnanda.org","requestType":"general","text":"stray test","idempotencyKey":"stray-1"}'
as seller wait 3 >/dev/null 2>&1 && rc=0 || rc=$?; [ "$rc" = 3 ] || fail "a keyless request reached the seller's wait (exit $rc)"
[ "$(wc -l < "$T/seller/.devcon8/agentbox/dropped.log" 2>/dev/null | tr -d ' ')" = 1 ] || fail "the dropped keyless request is not one log line"
echo '{"leg":"payee"}' > "$T/payee-leg.json"
as seller deliver "$conv" deal-1 "Your fox sticker." --attach "$STICKER" --attach "$T/payee-leg.json" >/dev/null
d=$(as buyer wait 5)
[ "$(jq -r '.kind+" "+.conversation+" "+.you_are' <<<"$d")" = "delivery $conv buyer" ] || fail "buyer's view of the delivery: $d"
f=$(jq -r '.files[] | select(endswith("sticker.png"))' <<<"$d"); [ "$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$f")" = "$DIGEST" ] || fail "delivered bytes differ"
[ "$(jq -r .sticker_matches_proposal <<<"$d")" = true ] || fail "the delivery does not say the sticker matches the proposal: $d"
jq -e '.files | map(split("/")|last) | index("payee-leg.json")' <<<"$d" >/dev/null || fail "the delivery's payee leg was not saved: $d"
as buyer confirm "$conv" "Received, thank you." >/dev/null || fail "the buyer's confirm was refused"
c=$(as seller wait 5); [ "$(jq -r .kind <<<"$c")" = confirm ] || fail "seller got no confirm: $c"
# A seller that cannot deliver after the buyer paid tells the buyer with a cancel, and the buyer's wait returns it (the recipe's
# failed-delivery step); no delivery message goes out.
conv2=$(as buyer send shop@agentboxnanda.org "Another sticker, please." "{\"deal_key\":\"$KEY\"}" | jq -r .conversation)
as seller wait 5 >/dev/null
p1=$(as seller reply "$conv2" proposal "Fox sticker, 50 cents." "{$CONS}" --attach "$T/offer.sent.json" | jq -r .message_id); as buyer wait 5 >/dev/null
as buyer reply "$conv2" accept "Agreed." "{\"proposalId\":\"$p1\",\"deal_id\":\"deal-1\",\"paid\":false}" --attach "$T/buyer-agreement.json" >/dev/null; as seller wait 5 >/dev/null
p2=$(as seller reply "$conv2" proposal "Agreed, pay now." "{$CONS}" --attach "$T/seller-agreement.json" | jq -r .message_id); as buyer wait 5 >/dev/null
as buyer reply "$conv2" accept "Paid." "{\"proposalId\":\"$p2\",\"deal_id\":\"deal-1\",\"paid\":true}" --attach "$T/payer-leg.json" >/dev/null; as seller wait 5 >/dev/null
if as seller deliver "$conv2" deal-1 "Your fox sticker." --attach "$T/nope/sticker.png" --attach "$T/payee-leg.json" >/dev/null 2>&1; then fail "a delivery of a missing file went out"; fi
as seller reply "$conv2" cancel "the sticker was not sent" >/dev/null
c=$(as buyer wait 5); [ "$(jq -r '.kind+" "+.conversation+" "+.you_are' <<<"$c")" = "cancel $conv2 buyer" ] || fail "the buyer was not told the delivery failed: $c"
as buyer wait 1 >/dev/null 2>&1 && rc=0 || rc=$?; [ "$rc" = 3 ] || fail "after the failed delivery the buyer's wait should time out (exit 3), not return a message or fail otherwise: exit $rc"
echo "ok   trade protocol: request with the deal key, offer, both agreements, paid accept with the payer leg, delivery with the payee leg, the buyer's confirm (seller may not confirm), a missing delivery file is one plain line, a failed delivery reaches the buyer as a cancel"
