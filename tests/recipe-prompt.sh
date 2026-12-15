#!/usr/bin/env bash
# recipe-prompt.sh: the trader recipe's protocol must reach the model, in the right payment mode.
# goose's ACP providers (claude-acp, codex-acp) send only the recipe `prompt` to the model and drop
# `instructions`, so a --pay lexe seller once never saw its Lightning branch and sent simulated
# proposals (devcon-workshop#27). Two checks:
#  1. the rendered recipe, both modes: the lexe prompt has the Lightning seller steps and no x402
#     payment tool; the simulated prompt the reverse; and the protocol is not in `instructions`.
#  2. what a claude-acp session actually sends: goose runs against a local stand-in for the Anthropic
#     API that records the requests, and the recorded text holds the lexe branch.
# Run inside the image: docker run --rm IMAGE /opt/devcon8/tests/recipe-prompt.sh
# shellcheck disable=SC2016  # backticks are literal text in the prompt
set -euo pipefail
D=${D:-/opt/devcon8}
R=$D/agent/recipes/trader.yaml
fail() { echo "FAIL $*" >&2; exit 1; }
render() { goose run --recipe "$R" --render-recipe --params "pay=$1" ${2:+--params "buy_from=$2"}; }
has() { tr -s " \n" "  " <<<"$1" | grep -qF -- "$2"; }  # whitespace-normalised: the prompt wraps lines

lexe=$(render lexe); sim=$(render simulated); buyer=$(render lexe shop@agentboxnanda.org)
if grep -q '^instructions:' <<<"$lexe"; then fail "the protocol is in 'instructions', which ACP providers drop"; fi
for s in 'payment is REAL' 'AS THE SELLER' 'lightning invoice <conversation>' 'with `--invoice`' 'lightning receive'; do
  has "$lexe" "$s" || fail "lexe prompt lacks: $s"
done
for s in 'pay-x402 <conversation>' 'x402.transaction' 'simulated x402 payment on a test network'; do
  has "$lexe" "$s" && fail "lexe prompt still has: $s"
done
for s in 'pay-x402 <conversation>' 'x402.transaction' 'simulated x402 payment on a test network'; do
  has "$sim" "$s" || fail "simulated prompt lacks: $s"
done
for s in 'payment is REAL' 'lightning invoice <conversation>' 'lightning receive <conversation>'; do
  has "$sim" "$s" && fail "simulated prompt has lexe text: $s"
done
# Prices and receipts are in msat in a lexe run (currency BTC: price_minor counts millisatoshi), in USD cents otherwise.
for s in 'price_msat' '"currency": "BTC"' 'Sell my digital fox sticker for PRICE msat'; do
  has "$lexe" "$s" || fail "lexe prompt lacks: $s"
done
for s in 'MAX msat at most' '`price_minor` equals `price_msat`'; do  # the buyer's side: a seller-only run carries no buyer text
  has "$buyer" "$s" || fail "lexe buyer prompt lacks: $s"
done
for s in '50 cents' 'price_cents' '"currency": "USD"'; do
  has "$lexe" "$s" && fail "lexe prompt still states USD cents: $s"
done
for s in '50 cents' 'price_cents' '"currency": "USD"'; do
  has "$sim" "$s" || fail "simulated prompt lacks: $s"
done
for s in 'price_msat' '"currency": "BTC"' 'PRICE msat'; do
  has "$sim" "$s" && fail "simulated prompt has msat text: $s"
done
has "$buyer" 'Then start the purchase from shop@agentboxnanda.org' || fail "buyer prompt lacks its start line"
has "$buyer" 'Your user asked you to buy from shop@agentboxnanda.org' || fail "buyer prompt lacks the shop address"
has "$buyer" 'rail: lightning' || fail "lexe buyer prompt lacks the Lightning pay check"
# The simulated buyer seals the rail `simulated` (the card then says no money moves), never a real rail.
sim_buyer=$(render simulated shop@agentboxnanda.org)
for s in '--rail simulated' '"recourse": {"rail": "simulated"'; do has "$sim_buyer" "$s" || fail "simulated buyer prompt lacks: $s"; done
for s in '--rail x402' '"rail": "x402"'; do has "$sim_buyer" "$s" && fail "simulated buyer prompt still names x402 as the rail: $s"; done
# A seller's turn re-reads its prompt and everything it read on every model call (devcon-workshop#147): a seller-only run reads only the deal
# skill's rules, carries no buyer text, and stays under a size ceiling; a buyer run keeps the purchase steps.
# The extraction the seller is told to run works on the image's skill and holds what binds every step; the purchase file is readable.
rules=$(awk '/^## What you say/,/^## Setup/' "$D/agent/skills/deal/SKILL.md")
case $rules in *'## What you say'*'## Rules (never break these)'*'## Points of no return'*) ;; *) fail "the extraction lacks What you say, Rules or Points of no return" ;; esac
[ "${#rules}" -gt 5000 ] || fail "the skill extraction is only ${#rules} characters"
[ -r "$D/agent/skills/deal/references/purchase.md" ] || fail "references/purchase.md is not readable"
for who in "$sim" "$lexe"; do
  has "$who" "awk '/^## What you say" || fail "a seller prompt does not read only the deal skill's rules"
  has "$who" 'This run only sells. To buy, start a new run with the seller'"'"'s address.' || fail "a seller-only prompt lacks the sentence for a user who asks to buy"
  has "$who" 'read no more of the skill' || fail "a seller prompt lets the agent read the whole deal skill"
  for s in 'AS THE BUYER' 'FINDING A SHOP' '`offers`: finds offers'; do has "$who" "$s" && fail "a seller-only prompt carries buyer text: $s"; done
  [ "${#who}" -le 19000 ] || fail "a seller prompt is ${#who} characters, over the 19000 ceiling (every model call re-reads it)"
done
for s in 'AS THE BUYER' 'references/purchase.md'; do has "$sim_buyer" "$s" || fail "a buyer prompt lacks: $s"; done
# The refusal sentence reaches the buyer in every pay mode (it once sat inside the simulated branch, so --pay lexe never got it).
for who in "$buyer" "$sim_buyer"; do
  has "$who" 'I declined the offer: <reason>. Nothing was paid.' || fail "a buyer prompt lacks the refusal sentence"
  has "$who" 'if `mismatch` lists `digests`' || fail "a buyer prompt does not cover a missing digest"
done
# The amount is said as the pay card words it (devcon-workshop#141): dollars from the pay-x402 output, never cents,
# and a purchase ends with one summary line before the wait. The lexe buyer keeps msat and has none of it.
for s in 'in the first person, in at most two short sentences, the sticker, the amount exactly as `pay-x402` printed it for this purchase' 'the amount you paid, never the 50-cent ceiling' 'with the words "(a simulated payment: no money moved)" after it' 'saved at ~/deals/<real folder>/sticker.png."' 'never print `<conversation>`' 'That line is your one finished-deal line for a purchase' 'say it exactly as the pay card words it, in the card'"'"'s own currency form ("$0.50"): never convert it and never say cents for a dollar amount'; do
  has "$sim_buyer" "$s" || fail "simulated buyer prompt lacks: $s"
  has "$buyer" "$s" && fail "lexe buyer prompt has simulated wording: $s"
done
has "$sim_buyer" 'Then, before you go back to waiting, tell your user in the first person' || fail "the simulated buyer's summary is not before the wait"
has "$buyer" 'paid by Lightning from your wallet. It arrived and is saved at <the real path>' || fail "lexe buyer prompt lost its closing sentence"
for s in 'the path `mbx wait` listed for the sticker in `files`' 'It arrived and is saved at <the real path>' 'I can'"'"'t find the sticker file at <that path>.'; do
  has "$sim_buyer" "$s" || fail "simulated buyer prompt lacks: $s"
  has "$buyer" "$s" || fail "lexe buyer prompt lacks: $s"
done
for s in 'Then start the purchase from' 'Your user asked you to buy from'; do
  has "$lexe" "$s" && fail "seller prompt has the buyer text: $s"
done
has "$lexe" 'Then wait for buyers with `mbx wait`' || fail "seller prompt lacks its start line"
has "$buyer" 'Then wait for buyers with' && fail "buyer prompt has the seller start line"
# Offer discovery (devcon-workshop#81): with `want` and no shop, the buyer finds offers and stops for the user's pick.
finder=$(goose run --recipe "$R" --render-recipe --params "pay=simulated" --params "want=one fox sticker")
for s in 'FINDING A SHOP' 'offers find' 'offers pick' 'STOP and let them answer' 'Then find a shop for "one fox sticker"' 'THE PICKED ADDRESS'; do
  has "$finder" "$s" || fail "finder prompt lacks: $s"
done
has "$finder" 'Then start the purchase from' && fail "finder prompt starts a purchase before a pick"
has "$finder" 'Then wait for buyers' && fail "finder prompt has the seller start line"
has "$sim" 'Then find a shop' && fail "seller prompt has the finder start line"
has "$buyer" 'mbx send THE PICKED ADDRESS' && fail "typed-address buyer prompt names the picked address"
has "$buyer" 'mbx send shop@agentboxnanda.org' || fail "typed-address buyer does not send to its shop"
has "$buyer" '"payee": "shop@agentboxnanda.org"' || fail "typed-address buyer lacks its payee"
has "$buyer" 'Then find a shop' && fail "typed-address buyer prompt has the finder start line"
# The prompt teaches the x-deal-v1 sale and none of the removed x-deal-v0 commands (evidencebook#1281).
for mode in "$lexe" "$sim" "$buyer"; do
  for s in 'deal open' 'deal sale' '--records typed' 'payment_received' 'buyer-terms.json' 'settle.json' 'x-deal-v0'; do
    has "$mode" "$s" && fail "a prompt still teaches the x-deal-v0 flow: $s"
  done
  for s in 'dealv1 offer' 'dealv1 agree-buyer' 'dealv1 received' 'dealv1 check' 'dealv1 deliver' 'payer-leg.json' 'payee-leg.json' 'seller-agreement.json'; do
    has "$mode" "$s" || fail "a prompt lacks the x-deal-v1 step: $s"
  done
done
echo "ok   rendered recipe: lexe and simulated prompts carry their own payment branch, on x-deal-v1"

# What the model is sent through claude-acp (needs the non-root user: Claude Code refuses
# bypassPermissions as root). Skipped where the image has no claude-acp adapter.
command -v claude-agent-acp >/dev/null 2>&1 || { echo "skip claude-acp: no claude-agent-acp in this image"; exit 0; }
T=$(mktemp -d)
cat > "$T/cap.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_POST(s):
        open(sys.argv[2], "ab").write(s.rfile.read(int(s.headers.get("content-length", 0))) + b"\n")
        s.send_response(500); s.end_headers()
    def log_message(s, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -I "$T/cap.py" "$port" "$T/req.log" & srv=$!
trap 'kill $srv 2>/dev/null || true' EXIT
sleep 1
HOME=$T GOOSE_MODE=approve GOOSE_PROVIDER=claude-acp GOOSE_MODEL=sonnet ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=x \
  timeout 120 goose run --no-session --recipe "$R" --params pay=lexe >/dev/null 2>&1 || true
[ -s "$T/req.log" ] || fail "goose sent nothing to the model API"
grep -q 'AS THE SELLER' "$T/req.log" || fail "the recipe's protocol did not reach the model through claude-acp"
grep -q 'lightning invoice <conversation>' "$T/req.log" || fail "the lexe seller's invoice step did not reach the model"
echo "ok   claude-acp sends the lexe seller's Lightning branch to the model"
