# Native iOS screenshot capture

This guide refreshes the README gallery from the native SwiftUI app. Use a disposable simulator and the local loopback API with synthetic data; never point captures at shared development Firestore or a hosted API. Keep the captured screens in the app's existing visual style.

## Reviewed baseline and screen decisions

The capture checkout is `2ac4e763a6010015173a416f33a3e846a456886b`. The requested app reference `2f5cc727125b1d87d222d684ae2d0e7361dad0c1` is an ancestor of that checkout. The disposable VM built the native app from the assigned capture checkout so the screenshots reflect its current native views.

Protected history and visible source were checked at that capture SHA. The Today Coach replacement merge `3bea90b02509a0e356aafa6066c945a87bc2cf3e` is an ancestor of the assigned SHA, although the assignment note said it was absent. `TodayDashboardView` on this tree shows factual activities, meals, and workout content. The tracked `docs/today.png` still showed the old Today Coach prompt, so Today is deferred as directed and that stale image is omitted from the gallery.

The Daymark primary-tab pass `c05176a65756d208b97a6b328bdad02893fc0e7b`, content surface sweep `b248def3c21cf41910cdb89bcd044527e6eef62c`, meal pass `badfe55dccb7830a05d8d4c1b2977ed9f12aef60`, lifting pass `de791b62bc41cc7270370ed0f7b53e43c4feedbe`, Profile pass `bf52f779548a1cea9b71add9d2b87b1661d338ac`, and final light-control cleanup `3c80728b46435201a8799980d29ec7cf2e1f56d1` are all ancestors of the capture SHA. `MainTabView` renders the anchored Daymark navigation rail. The five gallery candidates use the corresponding current surfaces:

| Surface | Decision | Evidence shown |
| --- | --- | --- |
| Health | Capture | Seeded recent stretch activity and the Health activity and metric sections; Daymark content sweep is present. |
| Meals | Capture | Generated weekly plan from the synthetic meal catalog; Daymark meal pass is present. |
| Lifting | Capture Plans tab | Show the synthetic Foundation Strength plan and Full Body schedule; the Meso tab was inspected, but its Scheduled badge has weak contrast. Daymark lifting pass is present. |
| Stretching | Capture | Loaded region list and duration controls; Daymark content sweep is present. |
| Profile | Capture | Scroll to Health and Settings rows so the image does not include the stale Strava subtitle mentioning Today Coach; Profile pass is present. |
| Today | Defer | Remove the stale Today Coach image and gallery link as directed. |

## Disposable simulator and fixture setup

Use Node 22 and an isolated Mac QA runner. A session ID beginning with `factory-` starts a fresh local API and Firestore emulator with synthetic Firebase configuration. Do not use a normal `qa:start` session for capture because it connects to shared development Firestore. The VM-backed worker flow uses its own disposable simulator and loopback emulator instead of these host commands.

```sh
session="factory-capture-$(date -u +%Y%m%d%H%M%S)"
scripts/factory-worker-test npm run qa:start -- --id "$session" --device "iPhone 17 Pro"
```

Read only the API port and simulator UDID from the new session's state file. The published PNGs are 552 × 1200; normalize the iPhone 17 Pro simulator capture to that size for consistent gallery dimensions. This refresh was inspected in the disposable Xcode 26.5 / iOS 26.5 simulator run.

Read only the API port from that session's generated state file, then seed the local emulator. Do not print or copy the rest of the session state:

```sh
state_file="${QA_STATE_ROOT:-/tmp/brad-os-qa}/sessions/$session/state.env"
api_port="$(awk -F= '$1 == "API_PORT" {print $2}' "$state_file")"
simulator_udid="$(awk -F= '$1 == "SIMULATOR_UDID" {print $2}' "$state_file")"
api_base="http://127.0.0.1:$api_port/api/dev"
fixture="docs/screenshots/fixtures.json"

while IFS= read -r meal; do
  meal_id="$(curl --fail-with-body --silent --show-error \
    --request POST "$api_base/meals" \
    --header 'Content-Type: application/json' --data "$meal" | jq -r '.data.id')"
  meal_name="$(jq -r '.name' <<<"$meal")"
  ingredient_id="$(curl --fail-with-body --silent --show-error \
    --request POST "$api_base/ingredients" --header 'Content-Type: application/json' \
    --data "$(jq -nc --arg name "$meal_name ingredients" '{name:$name,store_section:"Pantry Staples"}')" | jq -r '.data.id')"
  curl --fail-with-body --silent --show-error \
    --request POST "$api_base/recipes" --header 'Content-Type: application/json' \
    --data "$(jq -nc --arg meal "$meal_id" --arg ingredient "$ingredient_id" \
      '{meal_id:$meal,ingredients:[{ingredient_id:$ingredient,quantity:1,unit:"serving"}],steps:[{step_number:0,instruction:"Prepare the synthetic meal ingredients."}]}')" >/dev/null
done < <(jq -c '.meals[]' "$fixture")

while IFS= read -r stretch; do
  curl --fail-with-body --silent --show-error \
    --request POST "$api_base/stretches" \
    --header 'Content-Type: application/json' --data "$stretch" >/dev/null
done < <(jq -c '.stretches[]' "$fixture")

session_time="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
session_payload="$(jq -c --arg now "$session_time" '.stretchSession + {completedAt:$now}' "$fixture")"
curl --fail-with-body --silent --show-error \
  --request POST "$api_base/stretch-sessions" \
  --header 'Content-Type: application/json' --data "$session_payload" >/dev/null

exercise_id="$(curl --fail-with-body --silent --show-error \
  --request POST "$api_base/exercises" --header 'Content-Type: application/json' \
  --data '{"name":"Goblet Squat","weight_increment":2.5}' | jq -r '.data.id')"
plan_id="$(curl --fail-with-body --silent --show-error \
  --request POST "$api_base/plans" --header 'Content-Type: application/json' \
  --data '{"name":"Foundation Strength","duration_weeks":6}' | jq -r '.data.id')"
weekday="$(date -u +%w)"
day_id="$(curl --fail-with-body --silent --show-error \
  --request POST "$api_base/plans/$plan_id/days" --header 'Content-Type: application/json' \
  --data "$(jq -nc --argjson weekday "$weekday" '{day_of_week:$weekday,name:"Full Body",sort_order:0}')" | jq -r '.data.id')"
curl --fail-with-body --silent --show-error \
  --request POST "$api_base/plans/$plan_id/days/$day_id/exercises" \
  --header 'Content-Type: application/json' \
  --data "$(jq -nc --arg exercise "$exercise_id" '{exercise_id:$exercise,sets:3,reps:8,weight:40,rest_seconds:90,sort_order:0}')" >/dev/null
mesocycle_id="$(curl --fail-with-body --silent --show-error \
  --request POST "$api_base/mesocycles" --header 'Content-Type: application/json' \
  --data "$(jq -nc --arg plan "$plan_id" --arg start "$(date -u +%Y-%m-%d)" '{plan_id:$plan,start_date:$start,duration_weeks:6}')" | jq -r '.data.id')"
curl --fail-with-body --silent --show-error \
  --request PUT "$api_base/mesocycles/$mesocycle_id/start" >/dev/null
curl --fail-with-body --silent --show-error \
  --request POST "$api_base/mealplans/generate" --header 'Content-Type: application/json' \
  --data '{}' >/dev/null
```

The fixtures are documentation-local and contain no user records, URLs, or credentials. Each capture starts with a fresh session. The generator may place the supplied meal names in a different weekday order; weekday labels stay in Monday-to-Sunday order. The stretch activity timestamp and lifting start date use the capture day, and the seeded lifting workout follows the capture weekday, so those displayed dates and weekdays change on a later run.

## Navigate and capture

Launch the installed app against that session's loopback API. On an authorized manual simulator, capture the current screen with this repeatable command (change the output filename for each approved surface):

```sh
surface=health
raw_capture="/tmp/brad-os-${surface}-full.png"
xcrun simctl io "$simulator_udid" screenshot "$raw_capture"
sips -z 1200 552 "$raw_capture" --out "docs/${surface}.png"
```

Use the normal app navigation and wait until each screen shows loaded synthetic content before capture:

1. Health: select **Health**; confirm the recent stretch activity and metric links are loaded.
2. Lifting: from Health, open **Lifting** and verify **Active Mesocycle**; then select **Plans** and capture the **Foundation Strength** card with its **Full Body** schedule. The Scheduled badge in Meso is low contrast, so the Plans tab is the gallery surface.
3. Stretching: return to Health, open **Stretch**, and confirm the region list and duration controls are loaded.
4. Meals: select **Meals**; confirm the generated weekly plan shows fixture meal names and not a loading, empty, or error state.
5. Profile: select **Profile**, scroll to the Health and Settings rows, and capture that area without the Strava row.
6. Do not capture Today for this gallery refresh. Keep it out of the gallery until the deferred decision is revisited.

On a turn assigned with `local_vm`, follow its `factory-vm` instructions instead of running host simulator commands. Attach named screenshots in the XCTest journey, inspect each PNG, and keep journey evidence outside the staged tree. If a screenshot is copied into `docs/`, stage it and repeat the VM run into a fresh evidence directory so `source.txt` matches `git write-tree` for the final staged tree.

For Meals, use `surface=meal-plan`; for the other surfaces use `lifting`, `stretching`, and `profile`. Capture each screen after the listed content is visible. Compare the five output names and 552 × 1200 dimensions with the published PNGs. The meal generator can assign fixture names to different weekdays on another run; the Health activity date, lifting schedule weekday, and Today heading also follow the capture date.

After checking the screenshots, stop only the session you created:

```sh
scripts/factory-worker-test npm run qa:stop -- --id "$session" --shutdown-simulator
```

## Review checklist

- The gallery references only tracked, populated screenshots and the capture guide.
- Each PNG is a native simulator capture at the same recorded dimensions; no device, account, or real health data appears in visible content or metadata.
- The Health, Meals, Lifting, Stretching, and Profile images show their named loaded states. No stale Today Coach or superseded Daymark image is published.
- The simulator runtime, capture SHA, screen decisions, and any date-dependent output differences are recorded above or in the task commit evidence.
