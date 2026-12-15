#!/usr/bin/env bash
# sim-buyer.sh: the buyer's half of one simulated sticker sale as the trader recipe runs it, on x-deal-v1, in throwaway
# HOMEs (the seller is only there to make the offer and agree): the buyer agrees to the seller's offer, runs the pay check with
# the shop as payee under the pinned Everyday Rules, acts on the verdict and pays. Fails if the rules did not run on the check,
# if the payment can leave without its check, or if the payer leg is missing.
# Run inside the image: docker run --rm IMAGE /opt/devcon8/tests/sim-buyer.sh
set -euo pipefail
D=${D:-/opt/devcon8}
T=$(mktemp -d /tmp/sb-XXXXXX); mkdir "$T/seller" "$T/buyer"; cd "$T"
unset CAPSULE_PROFILE CAPSULECTL_PLUGIN_ROOTS CAPSULE_DEAL_CHECK_URL XDG_DATA_HOME XDG_CONFIG_HOME
fail() { echo "FAIL $*" >&2; exit 1; }
as() { local who=$1; shift; HOME=$T/$who "$@"; }
deal() { local who=$1; shift; as "$who" capsulectl --profile deal deal "$@"; }
for who in seller buyer; do
  as $who capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
  as $who capsulectl plugin install "$D/bin/capsulectl-book" >/dev/null
  deal $who init --dir "$T/$who/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null
done
# The buyer's rules checker is pinned as devcon8 trade pins it on a buying run.
# shellcheck disable=SC2016  # the inner script expands in the child shell
as buyer env D="$D" ST="$T/buyer/.devcon8" bash -c '. "$D/lib/common.sh"; pin_rules_checker' || fail "could not pin the rules checker"
# The two digests versions.lock pins are the packs the built checker reports for a buyer and for a seller.
for role in buyer seller; do
  want=$(. "$D/versions.lock"; if [ $role = buyer ]; then echo "$EVERYDAY_DEFINITION_DIGEST"; else echo "$SELLER_DEFINITION_DIGEST"; fi)
  got=$(jq --arg r $role '.party_role = $r' "$D/tests/fixtures/rules-check-input.json" | "$D/bin/capsule-engine" guard check | jq -r .definition_digest)
  [ "$got" = "$want" ] || fail "the checker's $role pack digest is $got, versions.lock pins $want"
done

SHOP=shop@agentboxnanda.org
DIGEST=$(sha256sum "$D/agent/fixtures/sticker.png" | cut -d' ' -f1)
bkey=$(as buyer dealv1 key)
# The recipe pays the proposal's price_cents, at most 50: the full price and one below it.
for PRICE in 50 40; do
  conv=conv-$PRICE
  as seller dealv1 offer "$conv" "$bkey" "$PRICE" USD --verbatim "Sell my digital fox sticker for 50 cents to any workshop participant who asks. Not under 50 cents." >/dev/null
  as buyer dealv1 agree-buyer "$conv" "$T/seller/deals/$conv/outgoing/offer.sent.json" "$PRICE" USD --max 50 \
    --verbatim "Buy me one digital fox sticker from $SHOP, 50 cents at most, paid by the simulated x402 payment. Ask me before anything else." \
    --shop "$SHOP" --rail simulated >/dev/null
  as seller dealv1 agree-seller "$conv" "$T/buyer/deals/$conv/outgoing/buyer-agreement.json" >/dev/null
  as buyer dealv1 keep "$conv" "$T/seller/deals/$conv/outgoing/seller-agreement.json" >/dev/null
  id=$(jq -r .deal_id "$T/buyer/deals/$conv/deal.json")
  terms=$(jq -nc --argjson p "$PRICE" '{item:"digital fox sticker",quantity:1,price_minor:$p,currency:"USD"}')
  jq -n --argjson p "$PRICE" --argjson t "$terms" --arg s "$SHOP" --arg r "$(as buyer pay-x402 ref "$conv")" '{action: "pay", description: "one digital fox sticker",
    amount_minor: $p, authorized_max_minor: $p, terms: $t, who: {relay_address: $s, payee: $s}, recourse: {rail: "simulated", refundable: false}, payment_ref: $r}' > "check-pay-$PRICE.json"
  deal buyer check --deal "$id" --input "check-pay-$PRICE.json" > "pay-$PRICE.check.json"
  # The pinned checker ran Everyday Rules on this buyer's check and its verdict is sealed in the check.
  jq -e --arg d "$(. "$D/versions.lock"; echo "$EVERYDAY_DEFINITION_DIGEST")" '.rules.status == "evaluated" and .rules.ruleset_id == "asg/everyday/0.3.8" and .rules.definition_digest == $d' "pay-$PRICE.check.json" >/dev/null \
    || { jq .rules "pay-$PRICE.check.json"; fail "the pay check did not run Everyday Rules (asg/everyday/0.3.8) through the pinned checker"; }
  cid=$(jq -r .check_id "pay-$PRICE.check.json")
  # The question the buyer is asked: the Everyday Rules ask on a first deal, and the card says the payment is practice money.
  [ "$(jq -r .verdict "pay-$PRICE.check.json")" = pause ] || fail "the first pay check did not ask: $(jq -r .verdict "pay-$PRICE.check.json")"
  card_text=$(jq -r .approval_text "pay-$PRICE.check.json")
  grep -qF "\$0.$PRICE · a simulated payment: no money moves" <<<"$card_text" || fail "the pay card does not say the payment is simulated: $card_text"
  if grep -qi x402 <<<"$card_text"; then fail "the pay card names x402: $card_text"; fi
  jq -e 'all(.differences[]?; .rule != "recourse_changed")' "pay-$PRICE.check.json" >/dev/null || fail "the pay check says the rail changed"
  case $(jq -r .verdict "pay-$PRICE.check.json") in
    pass) fail "unreachable: a pass was refused above" ;;
    pause) # The question the agent asks goes in the chat, never in the card file: a card with anything added is not the card checked.
           { jq -r .approval_text "pay-$PRICE.check.json"; echo "Should I go ahead and pay? If you say no, I'll hold the order."; } > card-extra.txt
           if r=$(deal buyer note --deal "$id" --kind approval --check "$cid" --choice proceed --said "yes, pay" --shown-card card-extra.txt 2>/dev/null) && [ "$(jq -r .proceed <<<"$r" 2>/dev/null)" = true ]; then
             fail "an approval was sealed on a card file with the closing question added"; fi
           jq -r .approval_text "pay-$PRICE.check.json" > card.txt
           r=$(deal buyer note --deal "$id" --kind approval --check "$cid" --choice proceed --said "yes, pay" --shown-card card.txt)
           [ "$(jq -r .proceed <<<"$r")" = true ] || fail "the approval did not proceed: $r" ;;
    *) jq . "pay-$PRICE.check.json"; fail "pay check: $(jq -r .verdict "pay-$PRICE.check.json")" ;;
  esac
  # A payment cannot leave on another check: a made-up check id is refused and nothing is sealed.
  if as buyer pay-x402 "$conv" "$PRICE" "$DIGEST" "$(printf 'ab%.0s' $(seq 32))" 2>/dev/null; then fail "a payment left on a check that does not exist"; fi
  [ ! -e "$T/buyer/deals/$conv/outgoing/payer-leg.json" ] || fail "a refused payment left a payer leg"
  as buyer pay-x402 "$conv" "$PRICE" "$DIGEST" "$cid" >/dev/null
  [ -s "$T/buyer/deals/$conv/outgoing/payer-leg.json" ] || fail "no payer leg after the payment"
  jq -e '[.. | objects | select(has("rail")) | .rail] == ["simulated"]' "$T/buyer/deals/$conv/outgoing/payer-leg.json" >/dev/null || fail "the payer leg is not sealed as simulated"
  echo "ok   buyer: a $PRICE-cent pay checked with the shop as payee ($(jq -r .verdict "pay-$PRICE.check.json")), Everyday Rules evaluated, payer leg sealed on the check"
done
