# ShadowNotes brand guide

ShadowNotes by Shadowfetch Studio. Understated, premium, calm: a graphite notebook with warm gold ink.

## Palette

| Role | Hex | Use |
|---|---|---|
| Background (dark) | `#101115` | Window background in Dark Mode |
| Graphite | `#1E2026` | Icon body, dark surfaces |
| Muted gold border | `#605136` | Icon border, hairlines on dark surfaces |
| Warm gold | `#E5BD76` | Brand colour; accent in Dark Mode; icon artwork |
| Ivory paper | `#FBF8F1` | Window/editor background in Light Mode |
| Bronze accent (light) | `#8A6420` | Accent, links and selected controls in Light Mode |
| Bronze accent (high contrast, light) | `#6B4C12` | Accent when Increase Contrast is on |
| Gold accent (high contrast, dark) | `#F2CF8E` | Accent in Dark Mode with Increase Contrast |

Measured contrast (WCAG 2 relative luminance, computed by `Scripts/render-icon.swift`):

- `#8A6420` on ivory `#FBF8F1`: **5.05 : 1** (passes 4.5 : 1 for text)
- `#6B4C12` on ivory: **7.42 : 1**
- `#E5BD76` on `#101115`: **10.67 : 1**
- `#E5BD76` on ivory: **1.67 : 1** — fails; never use warm gold for text or thin glyphs on light surfaces.

### Gold on light vs dark

- Dark surfaces: warm gold `#E5BD76` for accents, selected states and small highlights. Body text stays near-white, not gold.
- Light surfaces: use bronze `#8A6420` wherever the accent carries meaning (text, icons, focus rings). Warm gold may appear only as a fill behind dark text (e.g. a highlight) or as decoration.
- Gold is an accent. If more than roughly a tenth of a screen is gold, remove some.
- Status is never conveyed by colour alone; pair it with a symbol or label.

`AccentColor` in `App/Assets.xcassets` encodes these four variants (any/dark × normal/high contrast).

## App icon — Classic Notebook

Source: `Design/icon-classic-notebook.svg` (100 × 100 units). Renditions: `App/Assets.xcassets/AppIcon.appiconset`.
Regenerate everything with:

```bash
swift Scripts/render-icon.swift
```

Construction:

- Graphite rounded square with a subtle top-to-bottom gradient (`#24272E` → `#181A1F`) and a 1-unit muted gold inner border.
- Upright notebook outline, 46 × 56 units, 3-unit warm gold stroke, 6-unit corner radius.
- Three binding strokes crossing the left edge at y = 36, 50, 64.
- Three handwritten marks of decreasing length (24, 17, 14 units).
- A diagonal pencil at the lower right at 45°, 7 units wide, with a lighter wood tip, a dark lead point, a ferrule band and a thin graphite halo so it separates from the notebook outline.
- No lettering.

Packaging: each PNG is a square canvas with transparent corners. The body occupies 824 / 1024 of the canvas, centred (100 px margin at 1024), corner radius ≈ 185 px at that size. macOS does not mask asset-catalog icons, so the shape is baked in once and not masked again.

Small sizes are drawn separately, not downscaled:

- 32 px: thicker strokes (5.2 units), two marks, simplified pencil.
- 16 px: drawn on the pixel grid with a 14 px body, 1 px strokes, one mark and a plain pencil.

Preview on light and dark backgrounds: `Design/icon-preview.png`. 1024 px master: `Design/icon-master-1024.png`.

## Menu bar symbol

`MenuBarIcon` is a monochrome template image (18 pt, 1x/2x/3x): the notebook outline with three binding strokes and two marks, without the pencil. It is a template, so the system tints it for light, dark and highlighted menu bars. Do not use the colour app icon in the menu bar.

## Typography

- Interface: the system font (SF Pro) at standard macOS sizes; respect the user's text size settings.
- Note titles: New York (the system serif, `Font.Design.serif`) is suggested, to give pages a notebook feel.
- Note body: system font, generous line height; SF Mono for code.
- No custom or bundled fonts.

## Do

- Keep generous whitespace and quiet separators.
- Use SF Symbols for interface icons.
- Let Light Mode feel like ivory paper with dark ink, not a recoloured dark theme.

## Don't

- Don't put warm gold text on ivory.
- Don't add lettering, badges or glows to the icon, or change its silhouette.
- Don't recolour, rotate or stretch the icon, or place it on a second rounded-square plate.
- Don't use gold as the only indicator of state.
