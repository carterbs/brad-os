# iOS / Swift Conventions

## App Details

- **Bundle ID:** `com.bradcarter.brad-os`
- **Project:** `ios/BradOS/BradOS.xcodeproj` (use `-project`, NOT `-workspace`)
- **Scheme:** `BradOS`
- **Features:** Workouts, Stretching, Meditation, Calendar, Profile, Cycling, Meal Planning

## Shared APIClient

This project uses a shared APIClient with App Check for all HTTP requests. Never create separate HTTP layers or bypass the shared APIClient. When wiring new features, always use the existing APIClient pattern.

## UI / SwiftUI Conventions

Always use the app's shared Theme/color system for UI components. Never hardcode colors. Check for existing design tokens before creating new ones. The canonical app appearance is the light Daymark palette; the app and meal widget explicitly use light appearance.

Use `Theme.textPrimary`, `Theme.textSecondary`, and `Theme.textTertiary` for readable copy. The shared secondary and tertiary colors are tuned for at least 4.5:1 sRGB contrast on the canvas, inset surface, and the pilot's tinted surfaces. Reserve `Theme.textDisabled` for disabled controls. Keep activity colors, strokes, and dividers in their decorative roles instead of using them as small copy without checking their foreground/background pair.

### Daymark Surfaces and Compatibility Names

| Existing API | Current Daymark behavior |
| --- | --- |
| `AuroraBackground` | Solid `Theme.Background.base` canvas; no Aurora artwork. |
| `.auroraGlow(...)` / `AuroraGlowModifier` | No-op compatibility API. Do not use it to add new effects. |
| `GlassCardModifier` / `.glassCard(...)` | Solid 98–100% `Theme.Background.surface` inset treatment with a border; the `Material` is not applied. |
| `GlassPrimaryButtonStyle`, `GlassSecondaryButtonStyle` | Solid Daymark highlight and inset button treatments. |
| `GlassCircleButtonStyle`, `GlassPrimaryCircleButtonStyle` | Solid inset or tinted Daymark circle treatments with an outline; no material blur is applied. |
| `PrimaryButtonStyle`, `SecondaryButtonStyle` | Legacy wrappers around the corresponding Daymark button styles. |

### Supporting-Text Contrast Audit

Ratios use WCAG relative luminance on sRGB colors with the displayed alpha composited into the background before calculating contrast. Foreground text is fully opaque. The tinted sample is the neutral workout badge fill (`Theme.neutral.opacity(0.2)`): before it composited `#8A989A` over the canvas (`#F7F3EC`) to `#E1E1DC`; after it composites `#555B55` to `#D7D5CE`. This is the lowest-contrast text/tint pair in the 12% and 20% Today/Health tint audit. The inset and widget surfaces are `#FFFCF6`.

| Role / consumer | Foreground before → after | Canvas before → after | Inset before → after | Tinted sample before → after |
| --- | --- | ---: | ---: | ---: |
| App `textSecondary` | `#6F746D` → `#4F554F` | 4.32 → 6.92 | 4.67 → 7.47 | 3.64 → 5.21 |
| App `textTertiary` | `#8A989A` → `#555B55` | 2.70 → 6.30 | 2.91 → 6.80 | 2.27 → 4.74 |
| Widget supporting labels (`mutedInk` → `textSecondary`) | `#6F746D` → `#4F554F` | — | 4.67 → 7.47 | — |

The meal widget check covers the populated state's date and meal values (`textPrimary`), section and slot labels and missing-meal marker (`textSecondary`), plus the empty state's title (`textPrimary`) and prompt (`textSecondary`). Both states use the solid inset surface; the activity icon tint remains decorative. Widget text has no alpha modifier. Legacy `ink` and `mutedInk` aliases remain available to other shared consumers.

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
