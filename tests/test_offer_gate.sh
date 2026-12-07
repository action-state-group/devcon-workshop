#!/usr/bin/env bash
# test_offer_gate.sh: pay-x402 refuses to pay while the shop's proposal does not match the offer the user picked
# (mbx writes ~/deals/<conversation>/offer-check.json; lightning pay reads it too, tests/test_lightning.py).
# capsulectl is a stand-in that writes the payer leg, so the gate is the only thing under test.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/home/deals/c1" "$T/home/deals/c2"
for c in c1 c2; do echo '{"deal_id":"deal-0123456789abcdef"}' > "$T/home/deals/$c/deal.json"; done
# shellcheck disable=SC2016 # the stand-in script is meant to be literal
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = --out ] && echo "{}" > "$2"; shift; done\n' > "$T/bin/capsulectl"; chmod +x "$T/bin/capsulectl"
cp "$here/../agent/bin/pay-x402" "$T/pay-x402"; chmod +x "$T/pay-x402"
D=$(printf 'ab%.0s' $(seq 32))
C=$(printf 'cd%.0s' $(seq 32))
pay() { HOME=$T/home PATH=$T/bin:$PATH "$T/pay-x402" "$@" 2>&1; }
echo '{"item":"claimed","price":"mismatch","rail":"verified"}' > "$T/home/deals/c1/offer-check.json"
out=$(pay c1 50 "$D" "$C") && { echo "FAIL paid against a mismatch"; exit 1; }
grep -q 'price' <<<"$out" || { echo "FAIL no reason: $out"; exit 1; }
[ ! -e "$T/home/deals/c1/outgoing" ] || { echo "FAIL a refused payment left files"; exit 1; }
echo "ok   pay-x402 refuses while a field is a mismatch, and writes nothing"
echo 'not json' > "$T/home/deals/c1/offer-check.json"
pay c1 50 "$D" "$C" >/dev/null && { echo "FAIL paid with a damaged check"; exit 1; }
echo "ok   pay-x402 refuses on a damaged check"
: > "$T/home/deals/c1/offer-check.json"
pay c1 50 "$D" "$C" >/dev/null && { echo "FAIL paid with an empty check"; exit 1; }
echo "ok   pay-x402 refuses on an empty check"
echo '{"item":"claimed","price":"verified","rail":"verified","history":"claimed","amount":50,"unit":"usd_cent"}' > "$T/home/deals/c1/offer-check.json"
out=$(pay c1 50 "$D" "$C") && { echo "FAIL paid with the card not opened"; exit 1; }
grep -q 'card' <<<"$out" || { echo "FAIL no card reason: $out"; exit 1; }
echo "ok   pay-x402 refuses while the announced card is not opened"
echo '{"item":"claimed","price":"verified","rail":"verified","history":"verified","amount":50,"unit":"usd_cent"}' > "$T/home/deals/c1/offer-check.json"
if pay c1 50 "$D" "$C" >/dev/null; then echo "FAIL paid on a card an older image marked verified under one key"; exit 1; fi
echo "ok   pay-x402 refuses an older one-key 'verified'"
echo '{"item":"claimed","price":"verified","rail":"verified","amount":50,"unit":"usd_cent"}' > "$T/home/deals/c1/offer-check.json"
out=$(pay c1 5000 "$D" "$C") && { echo "FAIL paid another amount"; exit 1; }
grep -q '50 cents' <<<"$out" || { echo "FAIL no amount reason: $out"; exit 1; }
echo '{"item":"claimed","price":"verified","rail":"verified","amount":400,"unit":"msat"}' > "$T/home/deals/c1/offer-check.json"
pay c1 400 "$D" "$C" >/dev/null && { echo "FAIL paid x402 for a Lightning price"; exit 1; }
echo "ok   pay-x402 refuses any amount or rail but the one asked"
echo '{"item":"claimed","price":"verified","rail":"verified","history":"verified","history_checkpoint_key":"cc","amount":50,"unit":"usd_cent"}' > "$T/home/deals/c2/offer-check.json"
pay c2 50 "$D" "$C" >/dev/null || { echo "FAIL refused a proposal that matches"; exit 1; }
[ -s "$T/home/deals/c2/outgoing/payer-leg.json" ] || { echo "FAIL no payer leg after a match"; exit 1; }
echo "ok   pay-x402 pays when nothing mismatches"

# `dealv1 check --price` puts the price your user named into the commit check, as the amount and in the terms. A stand-in
# capsulectl keeps the JSON it was given.
mkdir -p "$T/check-bin"
# shellcheck disable=SC2016 # the stand-in script is meant to be literal
printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = --input ] && cp "$2" "$HOME/given.json"; shift; done\necho "{\\"proceed\\":true,\\"check_id\\":\\"c\\"}"\n' > "$T/check-bin/capsulectl"; chmod +x "$T/check-bin/capsulectl"
HOME="$T/home" PATH="$T/check-bin:$PATH" "$here/../agent/bin/dealv1" check c1 --price 60 USD >/dev/null || { echo "FAIL dealv1 check --price"; exit 1; }
jq -e '.action == "commit" and .amount_minor == 60 and .terms.price_minor == 60 and .terms.currency == "USD"' "$T/home/given.json" >/dev/null \
  || { echo "FAIL the commit check lacks the price named: $(cat "$T/home/given.json")"; exit 1; }
echo "ok   dealv1 check --price carries the price into the commit check"
jq -nc '{deal_id:"deal-0000000000000000", currency:"USD", price_minor:50}' >"$T/home/deals/c1/deal.json"
HOME="$T/home" PATH="$T/check-bin:$PATH" "$here/../agent/bin/dealv1" check c1 >/dev/null || { echo "FAIL dealv1 check"; exit 1; }
jq -e '.amount_minor == 50 and .terms.price_minor == 50 and .terms.currency == "USD"' "$T/home/given.json" >/dev/null \
  || { echo "FAIL the commit check lacks the offered price: $(cat "$T/home/given.json")"; exit 1; }
echo "ok   dealv1 check states the offered price when none is named"
