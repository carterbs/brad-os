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

### Stereo light theme

Stereo is the canonical appearance for the iPhone app. Use light appearance, the shared semantic roles, and scalable Avenir Next text styles. The complete token reference and component rules live in [Stereo iPhone visual system](../design/stereo.md), with exact values in [stereo.tokens.json](../design/stereo.tokens.json).

Use the semantic roles for copy:

- `textPrimary` is the strongest ink for titles and values.
- `textSecondary` is readable supporting copy and neutral status text.
- `textTertiary` is readable lower-priority copy.
- `onPanel` is supporting copy on the pale blue panel. Do not use `textSecondary` on a panel.
- `decorativeMuted` is for nonessential decoration. Do not use it for small text.
- `mutedInk` remains a compatibility alias for `textSecondary`; new code should use the semantic name.

Use named opaque fills (`successFill`, `warningFill`, `dangerFill`, `infoFill`, `neutralFill`) for badges and state rows. Reserve `marker` for tab or scale selection, and pair it with `markerEdge` when its position needs a contrast boundary. Use `AppBackground` for the canvas, `stereoPanel` for an existing focus, and shared field/button styles instead of local surface styling.

`ExtensionThemeColors` freezes the Daymark palette used by the meal widget and lifting Live Activity. Do not point extension views at `ThemeColors`; extension appearance is intentionally decoupled from the iPhone reskin. Watch appearance is also outside the iPhone theme system.

Normal text must reach 4.5:1 contrast and essential shapes 3:1. `ThemeColorsContrastTests` verifies every Stereo text and shape pair declared in the token file, plus the frozen extension palette. Do not add ad hoc alpha blends when a named fill exists.

### Compatibility names

Keep these source-compatible entry points while applying Stereo:

- `daymarkSection` and `daymarkListGroup` render Stereo editorial hairlines; the names are retained for existing call sites.
- `glassCard` and `GlassCardModifier` render solid Stereo surfaces and strokes without material blur.
- `PrimaryButtonStyle` and `SecondaryButtonStyle` wrap the solid Stereo action and surface button treatments. `GlassPrimaryButtonStyle` and `GlassSecondaryButtonStyle` remain compatibility wrappers.
- `AppBackground` replaces the removed `AuroraBackground`; `auroraGlow` was removed because it had no rendered effect.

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
