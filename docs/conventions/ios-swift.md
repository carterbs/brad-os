# iOS / Swift Conventions

## App Details

- **Bundle ID:** `com.bradcarter.brad-os`
- **Project:** `ios/BradOS/BradOS.xcodeproj` (use `-project`, NOT `-workspace`)
- **Scheme:** `BradOS`
- **Features:** Workouts, Stretching, Meditation, Calendar, Profile, Cycling, Meal Planning

## Shared APIClient

This project uses a shared APIClient with App Check for all HTTP requests. Never create separate HTTP layers or bypass the shared APIClient. When wiring new features, always use the existing APIClient pattern.

OTLP export uses an uninstrumented session constructed by `APIClient.makeTelemetrySession` to avoid exporting telemetry about its own requests. The transport attaches App Check for hosted intake, accepts explicit loopback configuration for local QA, and refuses redirects.

## UI / SwiftUI Conventions

Always use the shared `Theme` and `ThemeColors` system for UI components. Never hardcode colors. Check for existing semantic tokens before creating new ones.

### Daymark light theme

Daymark is the canonical appearance for the app, Today, Health, and the meal widget. The app root, Today and Health screens, and widget use light appearance. Some older feature previews still pin dark appearance; those preview overrides are legacy examples, not the product's default palette.

Use the semantic text roles for copy:

- `textPrimary` is the strongest ink for titles and values.
- `textSecondary` is readable supporting copy and neutral status text.
- `textTertiary` is readable lower-priority copy.
- `decorativeMuted` is for nonessential decoration. Do not use it for small text.
- `mutedInk` remains a compatibility alias for `textSecondary`; new code should use the semantic name.

The canvas is `bgBase` (`#F7F3EC`), inset content uses `bgSurface` (`#FFFCF6`), and the meal widget uses that same `bgSurface` as its container background. The status badge and changed-meal row use tinted fills; keep their text on a semantic text token.

Normal-size supporting text must reach 4.5:1 contrast. These sRGB ratios use the rendered foreground and background after the stated opacity is composited over the canvas:

| Surface and text role | Before | After |
| --- | ---: | ---: |
| Canvas `#F7F3EC`, secondary `#6F746D` → `#555B55` | 4.32:1 | 6.30:1 |
| Canvas `#F7F3EC`, tertiary `#8A989A` → `#606660` | 2.70:1 | 5.32:1 |
| Inset and widget `#FFFCF6`, secondary | 4.67:1 | 6.80:1 |
| Inset and widget `#FFFCF6`, tertiary | 2.91:1 | 5.75:1 |
| Changed-meal fill `#34D399` at 15% over canvas (`#DAEEE0`), secondary | 3.93:1 | 5.74:1 |
| Changed-meal fill `#34D399` at 15% over canvas (`#DAEEE0`), tertiary | 2.46:1 | 4.85:1 |
| Neutral status badge: `#8A989A` over `#E1E1DC` → `#555B55` over `#D7D5CE` | 2.27:1 | 4.74:1 |

### Legacy Aurora and glass names

Some existing helpers retain Aurora or glass names for source compatibility. Their current appearance follows Daymark:

- `AuroraBackground` fills with the solid `Theme.Background.base`; it does not draw an aurora gradient.
- `auroraGlow` is a compatibility no-op. Do not rely on it for visible decoration.
- `glassCard` and `GlassCardModifier` use the solid `Theme.Background.surface` fill and a Daymark stroke. `GlassLevel` changes the fill opacity and stroke; the card modifier does not apply its stored material.
- Glass primary and secondary button styles use solid Daymark highlight and surface fills.

Use the Daymark names and surface tokens in new code, while preserving these mappings when maintaining existing call sites.

## SwiftLint Rules

SwiftLint is configured in `ios/BradOS/.swiftlint.yml`. All rules are errors — there are no warnings. Key rules enforced:

- `file_length` (max 600 lines) — split large files using Swift extensions
- `type_body_length` (max 500 lines) — move methods to `+Extension.swift` files
- `function_body_length` (max 60 lines) — extract helper methods
- `force_unwrapping` — use `guard let` or `?? default` instead of `!`
- `identifier_name` — no `SCREAMING_CASE`; use `camelCase` for constants
- `discouraged_optional_boolean` — use explicit `Bool` (not `Bool?`); for Codable structs, use `decodeIfPresent ?? false`

**NEVER write `swiftlint:disable` comments.** Fix the underlying code instead. If a rule fires, either the code needs to change or the rule should be turned off globally in `.swiftlint.yml` — never silenced inline.

When splitting files, remember to remove `private` from properties/methods that need cross-file access within the same module.

## XcodeGen

Project is generated from `ios/BradOS/project.yml`:

```bash
cd ios/BradOS && xcodegen generate
```
