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
printf '#!/bin/sh\ncat "$FAKE_LIST"\nexit "${FAKE_EXIT:-0}"\n' > "$T/bin/capsulectl"; chmod +x "$T/bin/capsulectl"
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
want "offered, no payment" 'digital fox sticker: offered at $0.50, no confirmed payment.' "$(deal offered USD 50 null)"
want "a pending leg is not a payment" 'digital fox sticker: offered at $0.05, no confirmed payment.' \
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

# An older (v0) deal has a `say` and no own_legs: its own line is kept, not "no confirmed payment".
want "an older deal keeps its own say" 'Sold the sticker for $0.50 on 3 Dec.' '{"deal_id":"deal-old","state":"open","say":"Sold the sticker  for $0.50 on 3 Dec.","summary":{"what":"digital fox sticker"}}'
# An offer with no single payment row has no amount: the line says so by leaving it out, not "null msat" or a crash.
want "no amount, offered" 'digital fox sticker: offered, no confirmed payment.' '{"deal_id":"d","state":"offered","summary":{"what":"digital fox sticker"}}'
want "no amount, cancelled" 'digital fox sticker: called off.' '{"deal_id":"d","state":"cancelled","summary":{"what":"digital fox sticker","amount":{"currency":"USD"}}}'
want "no amount, payment received" 'digital fox sticker: payment received (a simulated payment: no money moved).' \
  "$(deal open USD 1 '[{"leg":"payee","status":"settled","payment_ref_type":"x402.transaction"}]' | jq -c 'del(.summary.amount)')"
# Exact integer money: a float would print ...94 here, and 10**312 would overflow it.
want "a very large amount is exact" 'digital fox sticker: offered at $90071992547409.93, no confirmed payment.' "$(deal offered USD 9007199254740993 null)"
# Both legs present (a deal this agent was on both sides of in a test): the received payment wins, in either order.
for legs in '[{"leg":"payee","status":"settled"},{"leg":"payer","status":"settled"}]' '[{"leg":"payer","status":"settled"},{"leg":"payee","status":"settled"}]'; do
  want "payee beats payer ($legs)" 'digital fox sticker: payment of $0.50 received.' "$(deal open USD 50 "$legs")"
done
# Several deals: one line each, in the order listed.
printf '[%s,%s,%s]\n' "$(deal declined USD 50 null)" "$(deal open USD 50 '[{"leg":"payer","status":"settled"}]')" "$(deal offered BTC 400 null)" > "$T/m.json"
[ "$(list "$T/m.json")" = "$(printf 'digital fox sticker: called off.\ndigital fox sticker: I paid $0.50.\ndigital fox sticker: offered at 400 msat, no confirmed payment.')" ] || fail "several deals are not their lines in order"
echo "ok   dealv1 list: several deals in order"
# A failed listing, even one that printed `[]` first, prints no "no deals" sentence; neither does a listing that is not a list.
echo '[]' > "$T/e.json"
out=$(PATH=$T/bin:$PATH FAKE_LIST=$T/e.json FAKE_EXIT=1 D=$PWD bash agent/bin/dealv1 list 2>/dev/null) && fail "a failed listing exited 0"
[ -z "$out" ] || fail "a failed listing printed '$out'"
echo '{"error":"x"}' > "$T/x.json"
out=$(list "$T/x.json" 2>/dev/null) && fail "a listing that is not a list exited 0"
[ -z "$out" ] || fail "a listing that is not a list printed '$out'"
echo "ok   dealv1 list: a failed or malformed listing prints nothing and fails"
