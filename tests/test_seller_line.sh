#!/usr/bin/env bash
# test_seller_line.sh: a finished sale is one plain sentence on the seller's screen (devcon-workshop#145), and
# dealv1's help and its error are short. Host test on the recipe text and the script; no goose or container.
# shellcheck disable=SC2016  # backticks are literal text in the recipe
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fail() { echo "FAIL $*" >&2; exit 1; }
for f in trader studio; do
  r=$(tr -s ' \n' '  ' <"$here/../agent/recipes/$f.yaml")
  for s in 'ONE first-person sentence and nothing else' 'exactly as the `say` line wrote it' \
    'When both `mbx deliver` and `dealv1 deliver` succeeded' 'and sent it to the buyer; the deal'"'"'s files are in' 'Payment was received, but I couldn'"'"'t send the sticker: <reason>.' 'I sent the sticker to the buyer, but couldn'"'"'t record the delivery: <reason>.' 'paid by Lightning from your wallet. It arrived and is saved at <the real path>' 'no tool or command names, no file names, no JSON' \
    'I didn'"'"'t send the sticker, and I told the buyer. Their payment of' 'or "I couldn'"'"'t tell the buyer." if the cancel failed' 'I didn'"'"'t send the sticker: <reason>. I told the buyer.' 'was received.' '`sticker_matches_proposal`: say something only if it is `false`' 'I can'"'"'t confirm that the seller'"'"'s second offer matches its first, so I declined and paid nothing.' 'I paid <amount>, but I can'"'"'t confirm the delivery contains the sticker I was promised, so I haven'"'"'t accepted it.' 'and `mbx wait` shows `same_as_first_proposal`' '`mbx wait` never shows you a request without a `deal_key`' '`dealv1 check` printed `check_id`, `card_file`' 'run no second `deal check`' 'you say only what this recipe tells you to say or ask (the History card lines and its question, a card with its question and any line shown with it, a note that an earlier card expired) and any problem;' 'I can'"'"'t confirm that the seller'"'"'s proposal matches the offer you picked (<price, payment method, item or History card, whichever differs>), so I declined and paid nothing.' 'Say nothing about a check that passes.' 'Between tool calls say nothing about what you are doing' 'without describing the interrupted call' 'run `dealv1 list` and say its lines exactly as printed, and nothing else (if it fails, say only: "I couldn'"'"'t read my deals just now, so I can'"'"'t tell you what'"'"'s on record.")' 'no "Note messages (...)"' 'then, if you were waiting for buyers, go back to `mbx wait`' 'between `mbx resolve` and `mbx send` the one sentence about whether the address is listed is the only line you say' 'if it finds none, say only its "No offers found" line' 'Which one do you want? Tell me its number, or I'"'"'ll buy nothing.' 'the one exception: a failed delivery whose cancel also failed has two sentences' 'if `mismatch` lists `digests`, or if you decline for any other reason before a pay command has run' 'I declined the offer: <reason>. Nothing was paid." Keep <reason> to a few plain words' 'Never name a command, a flag or a file to your user, on either side of a deal' 'add as a second sentence: "I couldn'"'"'t tell the buyer either."' 'never narrate a check you run' 'never send a test, a probe or a second request outside the deal' '`mbx wait` never shows you a request without a `deal_key`' 'you still show its card and ask the approval question in the chat before anything else' 'for a pay check, save only that text to a file (never add anything to the file; a delivery check'"'"'s `dealv1 check` already saved it as `card_file`)' 'send nothing, tell the buyer with `mbx reply <conversation> cancel' 'Should I go ahead and pay <the amount as the card words it>? If you say no, I'"'"'ll hold the order.' 'Should I send the sticker now? The buyer has already paid. If you say no, I won'"'"'t send it.' 'mbx reply <conversation> cancel "the sticker was not sent"' 'Payment was received, but I can'"'"'t tell whether the sticker was sent.' 'If a `kind: cancel` arrives instead of the delivery' 'but the sticker hasn'"'"'t arrived: the seller'"'"'s agent says it wasn'"'"'t sent.' 'say it once, never again for the same sale' 'no address, no word about waiting' 'no paths, digests, times or tracebacks' 'Say nothing to your user about the confirm or about empty waits' 'say it only in the sentence given above for a sale, for a purchase or for a failed delivery'; do
    grep -qF -- "$s" <<<"$r" || fail "$f.yaml lacks the one-line sale rule: $s"
  done
  # The ruled received line (Sherlock2 u815/u827) is still said as printed when payment arrives.
  grep -qF 'Then tell your user the `say` line `dealv1 received` printed, exactly as printed' <<<"$r" || fail "$f.yaml lost the received line"
  grep -qF '(`dealv1 help`)' <<<"$r" && fail "$f.yaml still points agents at dealv1 help"
done
grep -qF 'Say the address as exactly "My address is <address>." Then start' <(tr -s ' \n' '  ' <"$here/../agent/recipes/trader.yaml") || fail "trader.yaml lacks the fixed purchase start line"
grep -qF 'Tell me the address in exactly these words: "My address is <address>. Waiting for buyers."' <(tr -s ' \n' '  ' <"$here/../agent/recipes/trader.yaml") || fail "trader.yaml lacks the fixed seller start line"
grep -qF 'My address is <address>. Waiting for buyers.' "$here/../agent/recipes/studio.yaml" && fail "studio.yaml starts the seller wait at start-up"
echo "ok   both recipes: the seller keeps the received line and ends with one sentence after a successful delivery"

d=$here/../agent/bin/dealv1
n=$(bash "$d" help 2>&1 | wc -l | tr -d ' ')
[ "$n" -le 5 ] || fail "dealv1 help is $n lines"
bash "$d" help | grep -q '^seller: offer ' || fail "dealv1 help lacks the seller commands"
bash "$d" help | grep -q '^buyer: agree-buyer ' || fail "dealv1 help lacks the buyer commands"
for args in "<none>" "nonsense" $'bad\nsecond'; do
  set +e; if [ "$args" = "<none>" ]; then out=$(bash "$d" 2>&1); else out=$(bash "$d" "$args" 2>&1); fi; rc=$?; set -e
  [ "$rc" = 2 ] || fail "dealv1 '$args' exits $rc, not 2"
  [ "$(wc -l <<<"$out" | tr -d ' ')" = 1 ] || fail "dealv1 '$args' printed more than one line: $out"
  grep -q 'run dealv1 help' <<<"$out" || fail "dealv1 '$args' does not point at dealv1 help"
done
echo "ok   dealv1: help is a short list, a bad or missing command is one line"
