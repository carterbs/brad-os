# Stereo visual system

Stereo 1.0 is the canonical light appearance for the BradOS iPhone app and its Meal Plan widget. It is a presentation-only system: preserve the current screens, data, bindings, routes, gestures, states, accessibility identifiers, and feature decisions when applying it.

The source of truth is [stereo.tokens.json](stereo.tokens.json). The personal B mark is defined by [stereo-b.svg](stereo-b.svg) and is rendered for the iPhone and Watch app icons. Watch screens and complications follow the watchOS appearance.

## Implementation map

- `ThemeColors` in `ios/BradOS/BradOSCore/Sources/BradOSCore/Extensions/ThemeColors.swift` contains the canonical Stereo sRGB values and compatibility aliases.
- `StereoFont` in BradOSCore defines the scalable Avenir Next text roles used by the meal widget and exposed as `Theme.Font` in the app.
- `Theme` in `ios/BradOS/BradOS/Theme/Theme.swift` exposes semantic colors, spacing, radii, control metrics, the rest-tuner geometry, surface modifiers, field styles, and button styles. `Theme.configureAppearance()` applies the same typography and canvas to UIKit navigation bars.
- The Meal Plan widget uses the Stereo canvas, ink, meal accent, and divider. Its SF Symbols opt into system tinting, following the same WidgetKit pattern as the Watch complications.
- `ExtensionThemeColors` preserves the Daymark palette for the lifting Live Activity.
- `AppBackground` is the cool canvas. `stereoPanel` is reserved for an existing focus such as recovery score, the expanded rest timer, or a selected day. `stereoSection` and `stereoListGroup` render Stereo editorial hairlines.
- `StereoTextTabButton` is the shared text-only tab control: active weight, ink text, and a centered 6 pt orange marker with its dark edge. It is used by the main, lifting, and meal-plan tab bars.
- `RestTimerOverlay.swift` owns the compact bar, expanded overlay, elapsed-position tuner, and `RestTimerPresentation` calculations.
- `WorkoutSetViews.swift` keeps the exact Set · optional Previous · Weight · Reps · action layout. Pending fields use the inset surface and `controlEdge`; completed values use plain ink; the action header stays empty and there is no Status column.

## Typography

Use `StereoFont` roles (`Theme.Font` in the app) so text scales with Dynamic Type. Do not cap Dynamic Type sizes. SF Symbols keep system fonts; Avenir Next is for text.

| Role | Avenir Next face | Base size | Relative style |
| --- | --- | ---: | --- |
| Expanded timer | Medium | 68 | `largeTitle` |
| Recovery score | Medium | 60 | `largeTitle` |
| Screen title | Bold | 34 | `largeTitle` |
| Compact timer | Demi Bold | 24 | `title2` |
| Section | Demi Bold | 20 | `title3` |
| Body / button | Regular / Demi Bold | 17 | `body` / `headline` |
| Field entry | Medium, tabular | 17 | `body` |
| Detail / tabs | Medium / Medium or Bold | 15 / 14 | `subheadline` / `footnote` |
| Caption / badge | Medium / Demi Bold | 13 / 12 | `caption` / `caption2` |

## Color and surface rules

- Use the cool canvas (`canvas`) for pages, `inset` for fields and restrained surfaces, and `panel` for one existing focus per visible region.
- Use `ink`, `secondary`, and `muted` for copy. Use `onPanel` for copy on a pale blue panel. Do not use `decorative` for small text.
- Use `action` and `onAction` for primary actions. Use `marker` only for selection or an existing scale position, with `markerEdge` when its position needs a contrast boundary.
- Use named opaque semantic fills (`successFill`, `warningFill`, `dangerFill`, `infoFill`, `neutralFill`) for badges and state rows. Do not composite old foreground alpha blends.
- Keep perspective flat: no material blur, gradients, nested cards, decorative section pictograms, or ornamental shadows. Hairlines use `divider`; meaningful control boundaries use `controlEdge`.
- Activity colors are compatibility roles only where the app already distinguishes activities. Do not turn them into decorative surfaces.

## Interaction and accessibility

- Preserve all existing states, including loading, empty, cached, stale, unavailable, permission, error, retry, offline, skip, and dismissal paths.
- Preserve labels, values, units, screen order, enabled states, routes, long presses, confirmation dialogs, and identifiers. Never fill a missing value with zero.
- Keep a minimum 44 pt hit target and allow controls to grow vertically at accessibility sizes.
- Selected tabs carry the selected accessibility trait; the orange dot is decorative and hidden from assistive technologies.
- The rest tuner is decorative for accessibility and never draggable. Digits and controls remain the accessible content.

## Maintenance and checks

1. Update `stereo.tokens.json` and the corresponding shared tokens in `ThemeColors` or `StereoFont` together when values change.
2. Run `ThemeColorsContrastTests` in `BradOSCoreTests`; it verifies every declared Stereo text and shape contrast pair plus the frozen extension palette.
3. Keep the lifting Live Activity on `ExtensionThemeColors`.
4. Regenerate the shared `AppIcon.png` locally from `stereo-b.svg`. The iPhone and Watch entries in `AppIcon.appiconset/Contents.json` both reference it.
5. Verify native simulator and device behavior separately. Token checks do not replace visual QA.

## Verification checklist

- [ ] Compare the same baseline and candidate data at compact and regular widths and at default and accessibility Dynamic Type sizes, including AX5; confirm labels, digits, and fields do not clip or overlap.
- [ ] Confirm actions, destinations, data, order, focus, keyboard behavior, enabled states, long presses, and accessibility identifiers match the baseline; do not add or revive features.
- [ ] Verify lifting set editing, comparison, skip, undo, correction, and completion. Inspect compact and expanded rest states at early and late progress, target reached, overtime, dismiss, background, and return; keep the action header empty and do not add a Status column.
- [ ] Inspect rendered text, disabled treatments, meaningful icons, meal fills, charts, stale and unavailable states, meal changes, and pinned controls. Confirm VoiceOver order, selected tab announcements, the decorative hidden marker, Reduced Motion, increased contrast, and 44 pt hit targets.
- [ ] Exercise `ThemeColorsContrastTests` in `BradOSCoreTests`, including final rendered combinations.
- [ ] Run target-branch validation and native builds. Record simulator, physical device, widget, and Watch evidence separately; token or specimen checks do not prove behavior.

## Related docs

- [iOS/Swift conventions](../conventions/ios-swift.md)
- [Native iOS screenshot capture](../guides/ios-screenshot-capture.md)
