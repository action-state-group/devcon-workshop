#!/usr/bin/env bash
# studio-e2e.sh: demo steps 1-4 without a model, in the Studio layer.
#   1 look/rehearse   devcon8-studio replay (ten past sticker sales), write the terms, lint, test, run --dry-run
#   2 change/compare  change "within 1 day" to 2, run again, compare the two runs
#   3 deploy          publish the terms and pin them on the deal profile
#   4 live            deal check names the row that fails (an x-deal-v1 sale: dealv1 offer, then the commit check)
# Also asserts the verbs (up to publish) write nothing outside ~/studio.
# Run inside the layer, as its own user: docker run --rm IMAGE /opt/devcon8/tests/studio-e2e.sh
set -euo pipefail
D=/opt/devcon8
PLUGINS=/usr/local/lib/capsulectl/plugins
ok() { echo "ok   $*"; }
fail() { echo "FAIL $*" >&2; exit 1; }

work=$(mktemp -d)
export HOME=$work/home XDG_CONFIG_HOME=$work/config
mkdir -p "$HOME" "$work/config"

devcon8-studio replay >"$work/replay.out" || fail "replay failed: $(cat "$work/replay.out")"
seller=$HOME/studio/replay/seller
[ "$(XDG_CONFIG_HOME=$seller capsulectl --profile deal deal list --json | jq '[.[] | select(.kind == "deal")] | length')" = 10 ] || fail "the replay did not leave ten sales"
devcon8-studio replay >"$work/replay2.out" || fail "a second replay failed"
grep -q "nothing to do" "$work/replay2.out" || fail "a second replay is not a no-op: $(cat "$work/replay2.out")"
ok "ten past sticker sales replayed once; a second replay is a no-op"

# Everything the verbs write must land in ~/studio. Mark the time, check at the end of step 2
# (publish writes only there too; the install after it is the one named exception).
mkdir -p "$HOME/studio/packs/sticker-sale"
marker=$work/marker; touch "$marker"; sleep 1
pack=$HOME/studio/packs/sticker-sale/pack-source.yaml
# The pack source is the skill's own example, so the test cannot drift from what the model is told.
awk '/^```yaml$/{f=1;next} /^```$/{f=0} f' "$D/agent/skills/terms-pack-author/SKILL.md" >"$pack"
[ -s "$pack" ] || fail "no pack example in the terms-pack-author skill"

# A rehearsal changes no deal and no store: the replayed seller's and buyer's files hash the same after both runs and after publish.
store_hash() { (cd "$HOME/studio/replay" && find seller buyer -type f ! -name '*.lock' -print0 | sort -z | xargs -0 sha256sum | sha256sum); }
store_before=$(store_hash)
cd "$HOME/studio"
lint=$(terms lint "$pack"); [ "$(jq -r .valid <<<"$lint")" = true ] || fail "lint: $lint"
test_=$(terms test "$pack"); [ "$(jq -r .passed <<<"$test_")" = true ] || fail "test: $test_"
run1=$(terms run "$pack" --store "$seller" --dry-run)
[ "$(jq -r '.sales' <<<"$run1")" = 10 ] || fail "run read $(jq -r .sales <<<"$run1") sales, not 10: $run1"
[ "$(jq -r '.rehearsal' <<<"$run1")" = true ] || fail "a --dry-run is not a rehearsal: $run1"
ok "step 1: $(jq -r '"\(.came_through) of \(.sales) came through, missed \(.missed|length), could not decide \(.could_not_decide|length)"' <<<"$run1")"
[ "$(terms verify "$(jq -r .page <<<"$run1")" | jq -r .verified)" = true ] || fail "the report page does not verify"

sed -i 's/within 1 day/within 2 days/; s/delivered_within_days(1)/delivered_within_days(2)/; s/^pack_version: 0\.1\.1/pack_version: 0.1.2/' "$pack"
terms lint "$pack" >/dev/null || fail "the changed terms do not lint"
terms test "$pack" >/dev/null || fail "the changed terms do not test"
run2=$(terms run "$pack" --store "$seller" --dry-run)
cmp=$(terms compare "$(jq -r .run <<<"$run1")" "$(jq -r .run <<<"$run2")")
row=$(jq -c '.rows[]|select(.row=="delivered_within_days")' <<<"$cmp")
[ "$(jq -r .row_changed <<<"$row")" = true ] || fail "the changed row is not reported changed: $cmp"
[ "$(jq -r '.before.pack_digest==.after.pack_digest' <<<"$cmp")" = false ] || fail "both runs carry one pack digest"
ok "step 2: $(jq -r '.summary|join("; ")' <<<"$cmp")"

[ "$(store_hash)" = "$store_before" ] || fail "a rehearsal changed the seller store"
ok "the rehearsals left the seller store untouched"
pub=$(terms publish "$pack")
[ "$(store_hash)" = "$store_before" ] || fail "publish changed the stores or the config"
[ "$(jq -r .in_force <<<"$pub")" = false ] || fail "publish claims the terms are in force: $pub"
find "$HOME" "$D/studio" "$D/agent" "$PLUGINS/terms-pack-studio" -newer "$marker" -type f -not -path "$HOME/studio/*" 2>/dev/null | grep . && fail "a verb wrote outside ~/studio (listed above)"
ok "the verbs wrote nothing outside ~/studio"

# Step 3: the live store is the presenter's own deal profile, made as devcon8 trade makes it. The install command
# publish prints pins the checker there.
capsulectl --profile deal deal init --dir "$HOME/.local/share/capsule-deal" --materiality builtin:neutral --no-witness >/dev/null
bash -c "$(jq -r .install <<<"$pub")" >/dev/null || fail "install failed: $(jq -r .install <<<"$pub")"
ok "step 3: published and pinned ($(jq -r '.definition_digest[:12]' <<<"$pub"))"

# Step 4: a live sale after the pin, on x-deal-v1. The seller (this profile) offers to a buyer's key at 50 cents and holds that offer
# (`dealv1 offer`, as devcon8 nanda offer does); the commit check at 75 must carry the pinned rules and fail the price_as_offered row.
side() { capsulectl --profile deal deal "$@"; }
buyer_home=$work/buyer-home
mkdir -p "$buyer_home"
HOME=$buyer_home capsulectl plugin install "$D/bin/capsulectl-deal" >/dev/null
HOME=$buyer_home XDG_CONFIG_HOME=$buyer_home/.config capsulectl --profile deal deal init --dir "$buyer_home/store" --materiality builtin:neutral --no-witness >/dev/null
buyer_key=$(HOME=$buyer_home XDG_CONFIG_HOME=$buyer_home/.config dealv1 key)
# (the baseline admission pack the workshop pins decides USD only under a dollar, so the demo price is 50 cents)
dealv1 offer sale-live "$buyer_key" 50 USD --verbatim "Sell my fox sticker for 50 cents to any workshop participant who asks. Not under 50 cents." >/dev/null
thread=$(jq -r .deal_id "$HOME/deals/sale-live/deal.json")
terms_json='{"item":"fox sticker","quantity":1,"currency":"USD"}'
jq -n --argjson t "$terms_json" '{action:"commit",amount_minor:75,terms:($t+{handover:"shipped",price_minor:75}),recourse:{rail:"simulated",refundable:false}}' >"$work/commit-check.json"
side check --deal "$thread" --input "$work/commit-check.json" >"$work/check.json"
[ "$(jq -r '.rules.status' "$work/check.json")" != not_evaluated ] || fail "the pinned rules were not evaluated: $(jq -c .rules "$work/check.json")"
jq -e '.rules.ruleset_id' "$work/check.json" >/dev/null || fail "deal check carries no rules.ruleset_id: $(jq -c .rules "$work/check.json")"
[ "$(jq -r '.rules.definition_digest' "$work/check.json")" = "$(jq -r .definition_digest <<<"$pub")" ] || fail "deal check reads another pack than the published one"
[ "$(jq -r '.rules.findings[] | select(.id == "price_as_offered") | .verdict' "$work/check.json")" = fail ] \
  || fail "deal check does not fail the price_as_offered row: $(jq -c '.rules.findings' "$work/check.json")"
jq -r .approval_text "$work/check.json" >"$work/stop-card.txt"
grep -qF "did not hold (the commit was \$0.75" "$work/stop-card.txt" \
  || fail "the stop card does not give the commit and the offer in the row's words: $(cat "$work/stop-card.txt")"
ok "step 4: the live check fails price_as_offered under the pinned terms"
echo "studio-e2e: pass"
