#!/usr/bin/env bash
# sim-payment.sh: one simulated x402 sticker sale on x-deal-v1, both sides, scripted with the commands the agents run
# (dealv1, pay-x402, capsulectl deal), each side in its own throwaway HOME, the files crossing as the mailbox carries them:
# offer -> buyer's agreement -> seller's agreement -> pay check -> payer leg -> payee leg -> delivery. Fails if a sealed record
# names a mainnet network, if a tampered offer is agreed to, or if the payment can leave twice.
# Run inside the image: docker run --rm IMAGE /opt/devcon8/tests/sim-payment.sh
# shellcheck disable=SC2016  # the dollar signs of the deals lines are literal text
set -euo pipefail
D=/opt/devcon8
T=$(mktemp -d /tmp/sp-XXXXXX); mkdir "$T/seller" "$T/buyer"
unset CAPSULE_PROFILE CAPSULECTL_PLUGIN_ROOTS CAPSULE_DEAL_CHECK_URL XDG_DATA_HOME XDG_CONFIG_HOME
fail() { echo "FAIL $*" >&2; exit 1; }
as() { local who=$1; shift; HOME=$T/$who "$@"; }
deal() { local who=$1; shift; as "$who" capsulectl --profile deal deal "$@"; }
for who in seller buyer; do
  as $who capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
  as $who capsulectl plugin install "$D/bin/capsulectl-book" >/dev/null
  as $who capsulectl plugin install "$D/bin/capsulectl-presentation" >/dev/null
  deal $who init --dir "$T/$who/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null
done
SHOP=shop@agentboxnanda.org
STICKER=$D/agent/fixtures/sticker.png
DIGEST=$(sha256sum "$STICKER" | cut -d' ' -f1)
SELLER_SAYS="Sell my digital fox sticker for 50 cents to any workshop participant who asks. Not under 50 cents."
BUYER_SAYS="Buy me one digital fox sticker from $SHOP, 50 cents at most, paid by the simulated x402 payment. Ask me before anything else."

# --- the sale: conversation conv-1 -------------------------------------------------------------
bkey=$(as buyer dealv1 key)
[[ $bkey =~ ^[0-9a-f]{64}$ ]] || fail "dealv1 key printed no key"
as seller dealv1 offer conv-1 "$bkey" 50 USD --verbatim "$SELLER_SAYS" > "$T/offered.json"
offer=$(jq -r .offer "$T/offered.json")
cp "$T/seller/deals/conv-1/outgoing/offer.sent.json" "$T/offer.sent.json"

# A tampered ask is refused before anything is agreed: the wrong price, the wrong currency, someone else's key.
refused() { # who args...: the command must fail because the offer is not the one asked for, not for any other reason
  local err; if err=$(as "$@" 2>&1 >/dev/null); then return 1; fi
  grep -q "is not the one asked for" <<<"$err"
}
refused buyer dealv1 agree-buyer conv-bad "$T/offer.sent.json" 40 USD --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail simulated || fail "the buyer agreed to an offer at another price"
refused buyer dealv1 agree-buyer conv-bad "$T/offer.sent.json" 50 BTC --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail lightning || fail "the buyer agreed to an offer in another currency"
# The currency fixes the rail: neither cross pairing is agreed.
for pair in "USD lightning" "BTC simulated"; do
  read -r cur rail <<<"$pair"
  err=$(as buyer dealv1 agree-buyer conv-bad "$T/offer.sent.json" 50 "$cur" --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail "$rail" 2>&1 >/dev/null) && fail "the buyer agreed to a $cur offer on rail $rail"
  grep -q "for a BTC offer" <<<"$err" || fail "$pair refused for another reason: $err"
done
refused seller dealv1 agree-buyer conv-bad "$T/offer.sent.json" 50 USD --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail simulated || fail "an offer addressed to the buyer was taken by another key"
[ ! -e "$T/buyer/deals/conv-bad/deal.json" ] || fail "a refused offer left a deal behind"
# A proposal `mbx wait` marked as not matching (a changed or missing digest, a price or rail that differs) is not agreed either,
# even though the offer file itself is exactly the one asked for.
mkdir -p "$T/buyer/deals/conv-mm"; echo '{"digests":"mismatch"}' >"$T/buyer/deals/conv-mm/offer-check.json"
if err=$(as buyer dealv1 agree-buyer conv-mm "$T/offer.sent.json" 50 USD --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail simulated 2>&1 >/dev/null); then fail "the buyer agreed to a proposal marked as not matching"; fi
grep -q "does not match the offer your user picked" <<<"$err" || fail "a proposal marked as not matching was refused for another reason: $err"
[ ! -e "$T/buyer/deals/conv-mm/deal.json" ] || fail "a refused proposal left a deal behind"

as buyer dealv1 agree-buyer conv-1 "$T/offer.sent.json" 50 USD --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail simulated --digest "$offer" > "$T/bagree.json"
id=$(jq -r .deal_id "$T/bagree.json"); [ "$id" = "$(jq -r .deal_id "$T/offered.json")" ] || fail "the two sides name different deals"
as seller dealv1 agree-seller conv-1 "$T/buyer/deals/conv-1/outgoing/buyer-agreement.json" >/dev/null
as buyer dealv1 keep conv-1 "$T/seller/deals/conv-1/outgoing/seller-agreement.json" >/dev/null

# The pay check: the exact offer with the shop as payee, the payment reference fixed first, Everyday Rules not pinned here (sim-buyer.sh).
ref=$(as buyer pay-x402 ref conv-1)
jq -n --arg s "$SHOP" --arg r "$ref" '{action: "pay", description: "one digital fox sticker", amount_minor: 50, authorized_max_minor: 50,
  terms: {item: "digital fox sticker", quantity: 1, price_minor: 50, currency: "USD"}, who: {relay_address: $s, payee: $s},
  recourse: {rail: "simulated", refundable: false}, payment_ref: $r}' > "$T/check-pay.json"
deal buyer check --deal "$id" --input "$T/check-pay.json" > "$T/pay.check.json"
cid=$(jq -r .check_id "$T/pay.check.json")
# The buyer's opening named the shop's address as payee, so the pay check does not say the payee changed.
jq -e 'all(.differences[]?; .rule != "payee_or_contact_changed")' "$T/pay.check.json" >/dev/null \
  || fail "the pay check says the payee changed: $(jq -c .differences "$T/pay.check.json")"
echo "== pay check verdict: $(jq -r .verdict "$T/pay.check.json")"
jq -r .approval_text "$T/pay.check.json" | grep -qF "\$0.50 · a simulated payment: no money moves" || fail "the pay card does not say the payment is simulated: $(jq -r .approval_text "$T/pay.check.json")"
jq -e 'all(.differences[]?; .rule != "recourse_changed")' "$T/pay.check.json" >/dev/null || fail "the pay check says the rail changed"
case $(jq -r .verdict "$T/pay.check.json") in
  pass) ;;
  pause) jq -r .approval_text "$T/pay.check.json" > "$T/card.txt"
         r=$(deal buyer note --deal "$id" --kind approval --check "$cid" --choice proceed --said "yes, pay" --shown-card "$T/card.txt")
         [ "$(jq -r .proceed <<<"$r")" = true ] || fail "the approval did not proceed: $r" ;;
  *) jq . "$T/pay.check.json"; fail "pay check: $(jq -r .verdict "$T/pay.check.json")" ;;
esac
paid=$(as buyer pay-x402 conv-1 50 "$DIGEST" "$cid")
grep -qF "Payment sent: \$0.50 (a simulated payment: no money moved)." <<<"$paid" || fail "pay-x402 does not word the amount as the pay card does: $paid"
leg=$T/buyer/deals/conv-1/outgoing/payer-leg.json
[ -s "$leg" ] || fail "pay-x402 wrote no payer leg"
if as buyer pay-x402 conv-1 50 "$DIGEST" "$cid" 2>/dev/null; then fail "pay-x402 paid twice in one conversation"; fi
if as buyer pay-x402 conv-2 050 "$DIGEST" "$cid" 2>/dev/null; then fail "pay-x402 took a leading zero"; fi

# The seller keeps the leg, seals what it received, then (after the sticker is sent) the delivery.
said=$(as seller dealv1 received conv-1 "$leg" 50 0 x402.transaction "$ref" eip155:84532 | jq -r .say)
[ "$said" = "Payment received: \$0.50 (a simulated payment: no money moved)." ] || fail "the seller's received line: $said"
for l in "$leg" "$T/seller/deals/conv-1/outgoing/payee-leg.json"; do
  jq -e '[.. | objects | select(has("rail")) | .rail] == ["simulated"]' "$l" >/dev/null || fail "$l is not sealed as simulated"
done
if as seller dealv1 deliver conv-1 >/dev/null 2>&1; then fail "the delivery was sealed before any commit check"; fi
# A commit at a lower price pauses for the user: one short output with the id, the card file and the card, and sealing the answer against
# that file (which holds only the card) is accepted, so the seller needs no second check and no file of its own.
set +e; cc=$(as seller dealv1 check conv-1 --price 40 USD 2>/dev/null); crc=$?; set -e
[ "$crc" != 0 ] || fail "a commit at 40 cents passed: $cc"
[ "$(jq -r .verdict <<<"$cc")" = pause ] || fail "a commit at 40 cents did not pause: $cc"
ccid=$(jq -re .check_id <<<"$cc") || fail "the paused check printed no check_id: $cc"
cfile=$(jq -re .card_file <<<"$cc") || fail "the paused check printed no card_file: $cc"
[ "$(jq -r .approval_text <<<"$cc")"$'\n' = "$(cat "$cfile")"$'\n' ] || fail "the card file does not hold exactly the card"
[ "$(wc -l <<<"$cc" | tr -d ' ')" = 1 ] || fail "the paused check printed more than one line"
r=$(deal seller note --deal "$id" --kind approval --check "$ccid" --choice hold --said "no" --shown-card "$cfile" 2>&1) \
  || fail "sealing the answer against the card file was refused: $r"
as seller dealv1 check conv-1 >/dev/null
as seller dealv1 deliver conv-1 >/dev/null
as buyer dealv1 keep conv-1 "$T/seller/deals/conv-1/outgoing/payee-leg.json" >/dev/null

# Both sides' stores name the test network and never Base mainnet; the seller's does not hold the buyer's key material.
for who in seller buyer; do
  db=$T/$who/.local/share/capsule-deal/deal.db
  grep -aq 'eip155:84532' "$db" || fail "$who: the sealed records do not name the test network"
  if grep -aEq 'eip155:8453([^0-9]|$)' "$db"; then fail "$who: a sealed record names Base mainnet (eip155:8453)"; fi
done

# A live deal names no adjudicator, so no dispute can be recorded on it (what the Studio recipe tells the agent).
if said=$(deal buyer dispute --deal "$id" --row paid_as_agreed --out "$T/dispute.json" 2>&1); then fail "a deal with no adjudicator took a dispute"; fi
grep -q 'names no adjudicator' <<<"$said" || fail "the dispute was refused for another reason: $said"

# The receipt page the README writes.
deal buyer tick --now >/dev/null
deal buyer report --deal "$id" --html "$T/receipt.html" >/dev/null || fail "the receipt page was not written"
grep -q "$id" "$T/receipt.html" || fail "the receipt page does not name the deal"

# The History card page, as the README makes it.
deal buyer standard-history declare --holder-kind person >/dev/null
deal buyer tick --now >/dev/null
deal buyer standard-history card --out "$T/card.bundle" >/dev/null || fail "the History card was not built"
as buyer capsulectl presentation build --bundle "$T/card.bundle" --out "$T/card.html" >/dev/null || fail "the History card page was not drawn"

# The offer states its price in the terms, which a terms checker reads at the commit.
jq -e '.agent_input.body.terms.price_minor == 50' "$T/seller/deals/conv-1/outgoing/offer.sent.json" >/dev/null || fail "the offer's terms state no price"

# A second sale on the same stores: nothing carries over (a fresh offer, admission, check and payment reference).
as seller dealv1 offer conv-3 "$bkey" 50 USD --verbatim "$SELLER_SAYS" > "$T/offered3.json"
[ "$(jq -r .deal_id "$T/offered3.json")" != "$id" ] || fail "a second sale reused the first deal"
as buyer dealv1 agree-buyer conv-3 "$T/seller/deals/conv-3/outgoing/offer.sent.json" 50 USD --verbatim "$BUYER_SAYS" --shop "$SHOP" --rail simulated >/dev/null
[ "$(as buyer pay-x402 ref conv-3)" != "$ref" ] || fail "two conversations share one payment reference"
# A valid record of another deal is not kept for this conversation: conv-1's seller agreement is refused in conv-3.
if as buyer dealv1 keep conv-3 "$T/seller/deals/conv-1/outgoing/seller-agreement.json" >/dev/null 2>&1; then fail "a record of another deal was kept for conv-3"; fi
# "Show my deals" is written by `dealv1 list` from the real record (x-deal-v1 deals carry no `say`): both sides name the payment, never an id.
as seller dealv1 list | grep -qxF 'digital fox sticker: payment of $0.50 received (a simulated payment: no money moved).' || fail "the seller's deals list lacks the received-payment line"
as buyer dealv1 list | grep -qxF 'digital fox sticker: I paid $0.50 (a simulated payment: no money moved).' || fail "the buyer's deals list lacks the paid line"
as seller dealv1 list | grep -q 'deal-' && fail "a deals line names a deal id"
echo "ok   simulated x402 sale on x-deal-v1: offer, both agreements, pay check, payer leg, payee leg, delivery; tampered offers refused; sealed on eip155:84532, no mainnet named"
