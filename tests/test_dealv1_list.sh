#!/usr/bin/env bash
# dealv1 list: "show my deals" is written from `deal list --json` by a tool, not by the model. x-deal-v1 deals carry
# no `say` there (evidencebook#732), so the line comes from summary.what, summary.amount, own_legs and state.
# A fake capsulectl returns one deal per row of the table plus an empty list. Run: bash tests/test_dealv1_list.sh
# shellcheck disable=SC2016  # the dollar signs are literal text
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }
mkdir "$T/bin"
printf '#!/bin/sh\ncat "$FAKE_LIST"\n' > "$T/bin/capsulectl"; chmod +x "$T/bin/capsulectl"
list() { PATH=$T/bin:$PATH FAKE_LIST=$1 D=$PWD bash agent/bin/dealv1 list; }
deal() { # state currency amount legs-json
  jq -nc --arg st "$1" --arg cur "$2" --argjson amt "$3" --argjson legs "$4" \
    '{deal_id:"deal-x",state:$st,summary:{what:"digital fox sticker",amount:{amount_minor:$amt,currency:$cur}},version:"x-deal-v1"} + (if $legs == null then {} else {own_legs:$legs} end)'
}
want() { local name=$1 expect=$2 json=$3 got; echo "[$json]" > "$T/l.json"; got=$(list "$T/l.json")
  [ "$got" = "$expect" ] || fail "$name: got '$got', want '$expect'"; echo "ok   dealv1 list: $name"; }
want "payee leg settled (x402)" 'digital fox sticker: payment of $0.50 received (a simulated payment: no money moved).' \
  "$(deal not_checkpointed USD 50 '[{"leg":"payee","status":"settled","payment_ref_type":"x402.transaction"}]')"
want "payer leg settled (x402)" 'digital fox sticker: I paid $0.50 (a simulated payment: no money moved).' \
  "$(deal open USD 50 '[{"leg":"payer","status":"settled","payment_ref_type":"x402.transaction"}]')"
want "payee leg settled (Lightning, nothing simulated)" 'digital fox sticker: payment of 400 msat received.' \
  "$(deal open BTC 400 '[{"leg":"payee","status":"settled","payment_ref_type":"ln.payment_hash"}]')"
want "declined" 'digital fox sticker: called off.' "$(deal declined USD 50 null)"
want "cancelled" 'digital fox sticker: called off.' "$(deal cancelled USD 5 '[]')"
want "offered, no payment" 'digital fox sticker: offered at $0.50, no payment recorded.' "$(deal offered USD 50 null)"
want "a pending leg is not a payment" 'digital fox sticker: offered at $0.05, no payment recorded.' \
  "$(deal open USD 5 '[{"leg":"payee","status":"pending","payment_ref_type":"x402.transaction"}]')"
want "a settled leg wins over a called-off state" 'digital fox sticker: payment of $12.34 received (a simulated payment: no money moved).' \
  "$(deal cancelled USD 1234 '[{"leg":"payee","status":"settled","payment_ref_type":"x402.transaction"}]')"
echo '[]' > "$T/e.json"
[ "$(list "$T/e.json")" = "There are no deals on record yet." ] || fail "an empty list is not the fixed sentence"
echo "ok   dealv1 list: no deals"
printf '[%s,%s]\n' "$(deal offered USD 50 null)" "$(deal declined USD 50 null)" > "$T/two.json"
[ "$(list "$T/two.json" | wc -l | tr -d ' ')" = 2 ] || fail "two deals are not two lines"
for w in sold delivered 'deal-x' 'next' 'reason'; do list "$T/two.json" | grep -qi "$w" && fail "a deals line says '$w'"; done
echo "ok   dealv1 list: one line a deal, no id, no sold or delivered"
