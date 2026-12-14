#!/usr/bin/env bash
# sim-lightning.sh: one sticker sale paid over Lightning (`devcon8 trade --pay lexe`), both halves
# scripted in two throwaway HOMEs against a fake lexe-sidecar (tests/fake_sidecar.py): no wallet is
# opened and no money moves, on x-deal-v1. The buyer's `lightning pay` seals its payer leg; the seller's
# `lightning receive` says what the wallet credited and writes the transaction file, the preimage included,
# which `dealv1 received` seals with the payee leg. Fails if a preimage is kept or printed anywhere but the
# seller's transaction file and deal store, if the invoice is kept outside its own files, or if the buyer's
# Lightning pay check does not pause. The caps are tests/test_lightning.py's.
# Run inside the image: docker run --rm IMAGE /opt/devcon8/tests/sim-lightning.sh
set -euo pipefail
D=${D:-/opt/devcon8}
here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d /tmp/sl-XXXXXX)
unset CAPSULE_PROFILE CAPSULECTL_PLUGIN_ROOTS CAPSULE_DEAL_CHECK_URL XDG_DATA_HOME
fail() { echo "FAIL $*" >&2; exit 1; }
deal() { capsulectl --profile deal deal "$@"; }
# One fake sidecar per wallet, as each participant has one: the buyer's and the seller's payments are
# looked up by payment hash in their own.
freeport() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
sport=$(freeport); bport=$(freeport)
python3 -I "$here/fake_sidecar.py" "$sport" "$T/wallet.log" & spid=$!
python3 -I "$here/fake_sidecar.py" "$bport" "$T/wallet.log" & bpid=$!
trap 'kill $spid $bpid 2>/dev/null || true' EXIT
for p in $sport $bport; do
  for _ in $(seq 50); do curl -fsS -o /dev/null "http://127.0.0.1:$p/v2/health" 2>/dev/null && break; sleep 0.1; done
done
: > "$T/wallet.log"
STICKER=$D/agent/fixtures/sticker.png
DIGEST=$(sha256sum "$STICKER" | cut -d' ' -f1)
PREIMAGE=$(printf '9e%.0s' $(seq 32))
HASH=$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1])).hexdigest())' "$PREIMAGE")
CONV=conv-ln
SHOP=shop@agentboxnanda.org
home() { # name: a participant's HOME with its deal store
  export HOME=$T/$1; mkdir -p "$HOME/.devcon8"; cd "$HOME"
  if [ "$1" = seller ]; then export DEVCON8_LEXE_API=http://127.0.0.1:$sport; else export DEVCON8_LEXE_API=http://127.0.0.1:$bport; fi
  [ -e "$HOME/.local/share/capsule-deal" ] && return 0   # already made: switching back to a participant
  capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
  deal init --dir "$HOME/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null
}
caps() { jq -n --argjson p "$1" --argjson n "$2" --argjson t "$3" '{price_sats:$p,per_payment_sats:$n,total_sats:$t}' > "$HOME/.devcon8/lightning.json"; }
# `deal report` reads a book at its last checkpoint; the cadence cuts one every few minutes. Wait for it on both sides at once.
covered() {
  local h pids=()
  for h in "$@"; do HOME=$T/$h capsulectl --profile deal deal tick --wait-up-to 6m >/dev/null 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || true; done
}

home buyer; bkey=$(dealv1 key)
# Seller: an invoice at its price, then its offer for the buyer.
home seller; caps 500 500 500
"$D/agent/bin/lightning" invoice "$CONV" > invoice.out
grep -q lnbc invoice.out && fail "lightning invoice printed the invoice"
bolt11=$(jq -r .bolt11 "$T/seller/deals/$CONV/outgoing/invoice.json")
# The terms are in msat (currency BTC: for BTC, price_minor counts millisatoshi), what the wallet moves.
dealv1 offer "$CONV" "$bkey" 500000 BTC --verbatim "Sell my digital fox sticker for 500000 msat to any workshop participant who asks. Not under 500000 msat." >/dev/null

# Buyer: mbx saved the proposal's invoice and its offer file. Cap refusals and the refused second payment happen before
# any wallet call, so tests/test_lightning.py covers them.
home buyer; mkdir -p "deals/$CONV"; printf '%s\n' "$bolt11" > "deals/$CONV/invoice.txt"
caps 1 600 1000
dealv1 agree-buyer "$CONV" "$T/seller/deals/$CONV/outgoing/offer.sent.json" 500000 BTC --max 600000 --shop "$SHOP" --rail lightning \
  --verbatim "Buy me one digital fox sticker from $SHOP, 600000 msat at most, paid by Lightning from my own wallet. Ask me before anything else." >/dev/null
home seller; dealv1 agree-seller "$CONV" "$T/buyer/deals/$CONV/outgoing/buyer-agreement.json" >/dev/null
home buyer; dealv1 keep "$CONV" "$T/seller/deals/$CONV/outgoing/seller-agreement.json" >/dev/null
id=$(jq -r .deal_id "deals/$CONV/deal.json")

# The buyer's pay check on Lightning pauses: money sent this way cannot be pulled back. Its payment_ref is the invoice's hash.
"$D/agent/bin/lightning" inspect "$CONV" > inspect.out
[ "$(jq -r .payment_hash inspect.out)" = "$HASH" ] || fail "lightning inspect did not name the invoice's payment hash"
t=$(jq -nc '{item:"digital fox sticker",quantity:1,price_minor:500000,currency:"BTC"}')
who=$(jq -nc --arg s "$SHOP" '{relay_address: $s, payee: $s}')
jq -n --argjson t "$t" --argjson who "$who" --arg h "$HASH" '{action: "pay", amount_minor: 500000, authorized_max_minor: 500000, terms: $t, who: $who,
  recourse: {rail: "lightning", refundable: false}, payment_ref: $h}' > check-pay.json
deal check --deal "$id" --input check-pay.json > pay.check.json
[ "$(jq -r .verdict pay.check.json)" = pause ] || { jq . pay.check.json; fail "a Lightning pay did not pause"; }
jq -e '[.differences[].rule] | index("irreversible_rail")' pay.check.json >/dev/null || fail "no irreversible_rail on the Lightning pay"
jq -r .approval_text pay.check.json > card.txt
cid=$(jq -r .check_id pay.check.json)
deal note --deal "$id" --kind approval --check "$cid" --choice proceed --said "yes, pay" --shown-card card.txt >/dev/null
# An invoice for more than the deal owes is refused before anything is reserved or sent: a second deal at 400000 msat, the same
# 500000 msat invoice, a passing and approved pay check for that deal's own price.
CONV2=conv-ln-short
home seller; dealv1 offer "$CONV2" "$bkey" 400000 BTC --verbatim "Sell my digital fox sticker for 400000 msat to any workshop participant who asks. Not under 400000 msat." >/dev/null
home buyer; mkdir -p "deals/$CONV2"; printf '%s\n' "$bolt11" > "deals/$CONV2/invoice.txt"
dealv1 agree-buyer "$CONV2" "$T/seller/deals/$CONV2/outgoing/offer.sent.json" 400000 BTC --max 600000 --shop "$SHOP" --rail lightning \
  --verbatim "Buy me one digital fox sticker from $SHOP, 600000 msat at most, paid by Lightning from my own wallet. Ask me before anything else." >/dev/null
home seller; dealv1 agree-seller "$CONV2" "$T/buyer/deals/$CONV2/outgoing/buyer-agreement.json" >/dev/null
home buyer; dealv1 keep "$CONV2" "$T/seller/deals/$CONV2/outgoing/seller-agreement.json" >/dev/null
id2=$(jq -r .deal_id "deals/$CONV2/deal.json")
t2=$(jq -nc '{item:"digital fox sticker",quantity:1,price_minor:400000,currency:"BTC"}')
jq -n --argjson t "$t2" --argjson who "$who" --arg h "$HASH" '{action: "pay", amount_minor: 400000, authorized_max_minor: 400000, terms: $t, who: $who,
  recourse: {rail: "lightning", refundable: false}, payment_ref: $h}' > check-short.json
deal check --deal "$id2" --input check-short.json > short.check.json
jq -r .approval_text short.check.json > card3.txt; cid3=$(jq -r .check_id short.check.json)
deal note --deal "$id2" --kind approval --check "$cid3" --choice proceed --said "yes, pay" --shown-card card3.txt >/dev/null
sends=$(grep -Evc "inspect|health" "$T/wallet.log" || true)
if "$D/agent/bin/lightning" pay "$CONV2" 500000 "$DIGEST" "$cid3" >/dev/null 2>&1; then fail "an invoice for more than the deal owes was paid"; fi
[ "$(grep -Evc "inspect|health" "$T/wallet.log" || true)" = "$sends" ] || fail "the wallet was called for an invoice above the deal's price"
[ ! -e "$HOME/.devcon8/lightning-spent.json" ] || fail "an invoice above the deal's price was reserved"
rm -f "deals/$CONV2/invoice.txt"  # the copy this check made; the invoice-kept-only-in-its-own-files check below must not see it
# A check whose card said no money moves releases no real payment, approved or not (evidencebook#1864).
jq '.recourse.rail = "simulated"' check-pay.json > check-sim.json
deal check --deal "$id" --input check-sim.json > sim.check.json
jq -r .approval_text sim.check.json > card4.txt; cid4=$(jq -r .check_id sim.check.json)
grep -q 'a simulated payment: no money moves' card4.txt || { cat card4.txt; fail "the simulated check's card does not say no money moves"; }
deal note --deal "$id" --kind approval --check "$cid4" --choice proceed --said "yes, pay" --shown-card card4.txt >/dev/null
sends=$(grep -Evc "inspect|health" "$T/wallet.log" || true)
if "$D/agent/bin/lightning" pay "$CONV" 500000 "$DIGEST" "$cid4" >/dev/null 2>sim.err; then fail "a Lightning payment left on a check that said no money moves"; fi
grep -q 'simulated payment' sim.err || { cat sim.err; fail "the simulated check was refused for another reason"; }
[ "$(grep -Evc "inspect|health" "$T/wallet.log" || true)" = "$sends" ] || fail "the wallet was called on a simulated check"
[ "$(jq -r --arg h "$HASH" '.[$h] // empty' "$HOME/.devcon8/lightning-spent.json")" = "" ] || fail "the refused payment left a reservation"
# A check approved for another invoice's hash does not release this invoice: the deal refuses and nothing reaches the wallet.
H2=$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1])).hexdigest())' "$(printf '8f%.0s' $(seq 32))")
jq --arg h "$H2" '.payment_ref = $h' check-pay.json > check-other.json
deal check --deal "$id" --input check-other.json > other.check.json
jq -r .approval_text other.check.json > card2.txt; cid2=$(jq -r .check_id other.check.json)
deal note --deal "$id" --kind approval --check "$cid2" --choice proceed --said "yes, pay" --shown-card card2.txt >/dev/null
sends=$(grep -Evc "inspect|health" "$T/wallet.log" || true)
if "$D/agent/bin/lightning" pay "$CONV" 500000 "$DIGEST" "$cid2" >/dev/null 2>&1; then fail "a payment left on a check approved for another invoice"; fi
[ "$(grep -Evc "inspect|health" "$T/wallet.log" || true)" = "$sends" ] || fail "the wallet was called for a check approved for another invoice"
# A reservation of this invoice, in flight or left by a stopped run (an old one here), is never taken over, and a refused second call does not release it.
jq -n --arg h "$HASH" --argjson now 1 '{($h): {conversation: "conv-ln", status: "reserved", reserved_msat: 500000, spent_msat: 0, at: "2026-01-01T00:00:00Z", at_ms: $now, owner: "first-call"}}' > "$HOME/.devcon8/lightning-spent.json"
if "$D/agent/bin/lightning" pay "$CONV" 500000 "$DIGEST" "$cid" >/dev/null 2>&1; then fail "a second call paid an invoice already in flight"; fi
[ "$(jq -r --arg h "$HASH" '.[$h].owner' "$HOME/.devcon8/lightning-spent.json")" = first-call ] || fail "a refused second call released the first call's reservation"
rm -f "$HOME/.devcon8/lightning-spent.json"
# A payment cannot leave on a check that does not exist: nothing reaches the wallet.
if "$D/agent/bin/lightning" pay "$CONV" 500000 "$DIGEST" "$(printf 'ab%.0s' $(seq 32))" >/dev/null 2>&1; then fail "a Lightning payment left on a check that does not exist"; fi
"$D/agent/bin/lightning" pay "$CONV" 500000 "$DIGEST" "$cid" > pay.out 2> pay.err || { cat pay.err; fail "lightning pay refused the deal's own invoice"; }
[ "$(jq -r .payment_hash pay.out)" = "$HASH" ] || { cat pay.out pay.err; fail "lightning pay did not pay"; }
leg=$HOME/deals/$CONV/outgoing/payer-leg.json
[ -s "$leg" ] || fail "lightning pay wrote no payer leg"
buyer_home=$HOME

# Seller: the payment settled in its wallet; seal what it received, then the delivery.
home seller
"$D/agent/bin/lightning" receive "$CONV" "$HASH" > receive.out
[ "$(jq -r .received receive.out)" = true ] || { cat receive.out; fail "lightning receive"; }
dealv1 received "$CONV" "$buyer_home/deals/$CONV/outgoing/payer-leg.json" "$(jq -r .credited_msat receive.out)" "$(jq -r .fee_msat receive.out)" ln.payment_hash "$HASH" > received.out
jq -e '.say | startswith("Payment received: ") and (contains("simulated") | not)' received.out >/dev/null || { cat received.out; fail "the seller's received line"; }
dealv1 check "$CONV" >/dev/null
dealv1 deliver "$CONV" >/dev/null
home buyer; dealv1 keep "$CONV" "$T/seller/deals/$CONV/outgoing/payee-leg.json" >/dev/null

# The receipts read the deal's one row in msat (currency BTC), and the pay check it rested on passed.
covered buyer seller
for who in buyer seller; do
  home "$who"
  report=$(deal report --deal "$id")
  jq -e '.report.rows | length == 1 and .[0].id == "paid_as_agreed" and .[0].owed == {amount_minor: 500000, currency: "BTC"}' <<<"$report" >/dev/null \
    || { jq -c .report.rows <<<"$report"; fail "the $who's receipt does not state the row in msat (500000 BTC)"; }
  if [ "$who" = buyer ]; then
    jq -e '.report.rows[0].check == "passed"' <<<"$report" >/dev/null || { jq -c .report.rows <<<"$report"; fail "the buyer's pay check does not show as passed on its receipt"; }
  fi
done
home seller

db=$T/seller/.local/share/capsule-deal/deal.db
grep -aq "$HASH" "$db" || fail "the sealed records do not name the payment hash"
# Neither the preimage nor the invoice is kept anywhere, except the files that hold them.
# The seller's preimage is sealed (Steven: seal the preimage, not the BOLT11) and kept in the file it
# was sealed from; nowhere else, and never printed.
grep -aqF "$PREIMAGE" "$db" || fail "the preimage is not sealed in the seller's records"
if grep -rlaF "$PREIMAGE" "$T" | grep -vE "^$T/seller/(\.local/share/capsule-deal/|deals/$CONV/outgoing/ln-transaction\.json$)" | grep -q .; then
  grep -rlaF "$PREIMAGE" "$T"; fail "a preimage was kept outside the seller's transaction file and deal store"
fi
if grep -rlaF "$bolt11" "$T" | grep -vE "/deals/$CONV/(invoice\.txt|outgoing/invoice\.json)$" | grep -q .; then
  grep -rlaF "$bolt11" "$T"; fail "the invoice was kept outside its own files"
fi
echo "ok   lightning on x-deal-v1: pay check paused, payer leg sealed on the check, payee leg sealed by payment hash with its preimage, none printed or shared, no invoice kept"
