# Theme Token System

## Problem

ADR `2026-12-03-cross-platform-plugin-system.md` requires themes to become
declarative semantic-token documents on every platform. The original theme
mechanism is arbitrary stylesheet injection, which is impossible in the portable
security model: it is code-adjacent host modification, depends on a DOM cascade,
and cannot render in the self-drawn native UI.

This document analyzes the three reference themes requested for the port and
designs the token format, package lifecycle, and activation semantics. It is a
design proposal only; no implementation is included.

Reference checkouts used for this analysis:

- `PaulNoth/logseq-night-owl-theme` at `b3adb9df823b4c0c046edd31b232bf8f7d2d3e93`,
  cloned read-only to `~/repos/theme-ref-night-owl`.
- `vivanotica/logseq-transparent` at `cf9e5031a72248ae93a4ed9b04aed8dc93124b2d`,
  cloned read-only to `~/repos/theme-ref-transparent`.
- `rsomani95/logseq-iawriter-theme` at `bc64a9002d8b40a1f4708b274f1b4c9db5e34043`,
  cloned read-only to `~/repos/theme-ref-iawriter`.

All three are marketplace-distributed as plugin packages with `logseq.themes`
entries. Night Owl registers the same `custom.css` separately for light and dark
(`theme-ref-night-owl/package.json:8-18`). Transparent does the same, but also
ships an `index.html`/JavaScript handshake whose only function is `logseq.ready`
(`theme-ref-transparent/package.json:15-33`, `index.js:1-5`). iA Writer registers
one universal stylesheet with no mode (`theme-ref-iawriter/package.json:28-33`);
its repository documentation explains that the no-entry/no-mode arrangement is a
deliberate way to avoid a sandbox handshake and follow the host light/dark
toggle. The empirical conclusion is important: none of the three themes needs a
runtime to express its theme.

The earlier port-gap note called these themes “tiny, pure token mappings”
(`2026-12-03-plugin-port-gap-analysis.md:79-80`). Source inspection does not
support that simplification. Night Owl's `custom.css` is 773 lines and contains
roughly 272 declarations across 72 distinct properties; Transparent is 1128
lines with roughly 455 declarations across 167 properties; iA Writer's active
theme partials are about 990 lines with roughly 318 declarations across 141
properties. The counts are approximate because they come from a lightweight
source scan rather than a CSS AST, but the order of magnitude is correct. The
themes are portable only if the host grows a real semantic theme model, not if
the existing handful of color variables is merely serialized.

Primary evidence locations:

- Night Owl: base mode variables `custom.css:17-67`, dark variables and editor
  rules `custom.css:131-407`, light variables and editor rules
  `custom.css:410-769`.
- Transparent: public tokens and mode variants `custom.css:11-137`, semantic
  bridge `custom.css:143-202`, wallpaper/scrollbars `custom.css:208-285`,
  sidebar/header glass `custom.css:291-510`, content typography and controls
  `custom.css:516-637`, DB properties/tables `custom.css:643-837`, floating
  materials `custom.css:948-1018`, motion/accessibility fallbacks
  `custom.css:1024-1128`.
- iA Writer: light palette `themes/ia-writer-light.css:30-214`, dark palette
  `themes/ia-writer-dark.css:30-202`, reading rhythm and editor parity
  `themes/shared.css:31-68`, code fonts `themes/shared.css:99-112`, metric
  alignment `themes/shared.css:146-218`, links/caret `themes/shared.css:227-308`,
  interaction states `themes/shared.css:323-376`, shui accent re-pinning
  `themes/shared.css:378-410`, property typography/captions
  `themes/shared.css:412-527`, bundled faces `themes/fonts.css`.

## Host baseline

`deps/ui/src/shared/ui_theme.ml` is the authoritative shared token structure
today:

- `colors` has semantic surface, text, border, accent, selection, focus, status
  and overlay slots (`ui_theme.ml:8-33`).
- `components` has `surface/foreground/border/hover/selected` for only five
  component families: dialog, panel, popup, menu and item row
  (`ui_theme.ml:35-49`).
- `typography` has one family/stack, a root and page size scale, one line
  height, and four weights (`ui_theme.ml:51-65`).
- `levels` is a six-step raised-surface ladder (`ui_theme.ml:67-74`).
- `canonical_vars` emits those values plus component tokens as `--lx-*` custom
  properties (`ui_theme.ml:241-277`).
- Legacy `--ls-*` names owned by the stylesheets are mirrored into `--lx-*`
  names (`ui_theme.ml:279-285`). The generated ownership list includes many
  useful content variables — links, tags, bullets, blockquotes, inline code,
  mark, selection, properties, scrollbars, content widths and radii — but they
  are stylesheet variables, not typed slots in the shared OCaml model.
- The Radix gray/accent scales and shadcn-style HSL channel variables are also
  generated from CSS (`resources/css/theme/colors.css`,
  `resources/css/theme/radix.css`). Themes in the wild depend on these scales
  directly, so the portable model cannot pretend they are implementation detail.

In the tables below, host status means:

- **typed**: a semantic slot already exists in `ui_theme.ml` even if the exact
  mapping needs refinement.
- **css-only**: a legacy/generated custom property exists, but it is not part of
  the typed portable token structure and must be promoted.
- **missing**: no meaningful host token or semantic style point exists.

Values use `light / dark` when a theme has distinct mode values. `inherit`
means the theme does not deliberately customize that role. Transparent often
derives from the user's selected Logseq accent rather than fixing one accent;
that is a semantic reference requirement, not an omission.

## Token gap analysis

### Core surfaces, text, and interaction colors

| Token needed | Host today | Night Owl | Transparent | iA Writer |
|---|---|---|---|---|
| Theme appearance / mode variants | typed `mode` | adaptive, separate light/dark registrations | adaptive, separate light/dark registrations | adaptive, one universal registration |
| Neutral 12-step scale | generated CSS scale, missing as typed token | inherit | translucent alpha ramp: dark begins black overlays 0.05/0.1/0.16 then white overlays 0.07-0.16, solids `#76877f` through `#eef4f1`; light analogous green-tinted overlays and `#a7b2ad` through `#22332c` | full calm neutral ramp `#F7F7F7` through `#222222` / `#1A1A1A` through `#D0D0D0` |
| Accent 12-step scale | generated CSS scale, missing as typed token | mostly inherit; explicit link/button hues | inherits the user's active accent and mixes it at many alpha ratios | deliberately neutralized cool-gray ramp: light `#F4F6F7` through `#3F484E`, dark `#1C1E1F` through `#C2CCD2` |
| Primary canvas / application background | typed `colors.background` | `#FBFBFB / #011627` | `#d6ebde / #151a13` canvas, but the application primary background is transparent so wallpaper shows through | `#F7F7F7 / #1A1A1A` |
| Raised/secondary surface | typed `background_raised` | `#F0F0F0 / #011627` sidebar; many panels use the same family | `rgba(255,255,255,0.16) / rgba(0,0,0,0.12)` panel | `#FFFFFF / #212121` |
| Sunken/control surface | typed `background_sunken` | `#F6F6F6 / #1d3b53` | `rgba(255,255,255,0.5) / rgba(0,0,0,0.24)` control | `#EFEFEF / #141414` |
| Selected/chosen surface | typed `background_selected` | `#d3e8f8 / #010d18` hover/chosen family | `rgba(255,255,255,0.7) / rgba(255,255,255,0.08)` control-hover | `#E6E6E6 / #262626` |
| Elevated floating surface | typed `surface_elevated` plus component slots | mostly `#FBFBFB` light; dark modals use `#011627` | `rgba(255,255,255,0.46) / rgba(8,10,7,0.54)` panel-strong, with blur and floating shadow | `#FFFFFF / about #212121` popover |
| Modal overlay/scrim | typed `overlay` | inherit | `rgba(2,8,6,0.3)` plus 4px backdrop blur | inherit |
| Primary text | typed `foreground` | `#403f53 / #d6deeb` | `#1d1d1f / #e2e0dc` | `#222222 / #D0D0D0` |
| Secondary text | typed muted/strong family, mapping needs clarification | `#93A1A1 / #89a4bb` | `#555a56 / #b7b8b1` | `#6E6E6E / #A0A0A0` |
| Muted/faint text | typed `foreground_muted/faint` | sidebar muted `#403f53 / #89a4bb` | `#7b817d / #858880` | uses secondary gray; no separate shouty accent |
| Title text | typed `foreground_faint`/title role only indirectly | `#403f53 / #d2dee7` | same as primary text | `#222222 / #D0D0D0` |
| Sidebar text | css-only `--ls-left-sidebar-text-color` | `#403f53 / #89a4bb`, hover `#403f53 / #d2dee7` | secondary text | `#6E6E6E / #A0A0A0` |
| Primary/secondary/tertiary borders | typed `border`, `border_soft`, `border_faint` | `#d9d9d9 / #5f7e97`; hairline family differs by mode | `rgba(24,44,34,0.063) / rgba(255,255,255,0.063)`; strong `.11` in both families | `#E6E6E6 / #2E2E2E`; secondary `#EDEDED / #262626`; tertiary alpha 0.05 |
| Indent guide/thread color | css-only `--ls-guideline-color` | `#d9d9d9 / #122d42` | border color | `rgba(34,34,34,0.07) / rgba(230,230,230,0.08)` |
| Primary accent/action color | typed `accent`, `active` | teal `#2AA298` light; purple `#7e57c2` dark for primary buttons/highlight | user-selected host accent | neutral `#5E696F / #9AA6AD`; azure is deliberately not an accent |
| Hover/rest/active interaction washes | component-local typed slots only; no global state ramp | sidebar hover `#d3e8f8 / #010d18` | control-hover plus accent mixes at 1%, 7.5%, 11%, 12%, 28%, etc. | exact state ramp `rgba(40,60,80,.05/.14/.22)` light and `rgba(180,200,215,.06/.16/.24)` dark |
| Text selection foreground/background | typed `selection`, `on_selection` | `#E0E0E0` with `#403f53` / `#1d3b53` with `#d6deeb` | accent mixed 28% over transparent, text primary | `#C5E4F4` with `#222222` / `#234E58` with `#E6E6E6` |
| Block highlight/selected-block background | css-only `--ls-block-highlight-color` | about `#F6F6F6` light; direct dark selected paint `#0b2942` | accent at 1% plus a 3px inset accent edge at 72% | `#A9D7EF / #1A3A42` |
| Focus ring | typed `focus_ring` | inherit | mostly removes outlines and uses borders/backgrounds | `rgba(40,60,80,0.30) / rgba(180,200,215,0.35)` |
| Menu hover/chosen row | css-only `--ls-menu-hover-color`, `--ls-a-chosen-bg`; typed menu component exists | `#F6F6F6` light / dark family | control-hover | `#ECECEC / #262626` |

### Editor/content colors

| Token needed | Host today | Night Owl | Transparent | iA Writer |
|---|---|---|---|---|
| Link text and hover | css-only `--ls-link-text-*` | `#4876d6 / #82AAFF` | inherits semantic text/accent; custom underline metrics | neutral ink `#222222 / #D0D0D0`, hover same ink |
| Link/ref decoration style | missing | 1px dashed bottom border, muted at rest and accent on hover | underline offset `.18em`, thickness `.08em` | single muted gray underline, offset 2px; external-link border removed |
| Page-ref/bracket color | css-only link-ref variables; bracket role missing | same as link | hover wash at accent 11%, radius 5px | bracket secondary gray; page ref ink |
| Block-ref text/underline | css-only `--ls-block-ref-link-text-color` | `#d6deeb` dark ref text | same wash/radius treatment | ink text; underline `#C2C2C2 / #555555`, hover gray-11 |
| Tag text/hover | css-only `--ls-tag-text-*` | `#994cc3 / #c792ea` | generally inherits text treatment | muted `#6E6E6E / #A0A0A0`, hover stronger gray |
| Tag container fill/border | missing | light `#F0F0F0` fill + `#d9d9d9` border; dark `#0b2942` fill + `#122d42` border | no capsule-specific token; general control/border language | deliberately no filled capsule; text-only muted tags |
| Heading color | missing | `#4876d6 / #82AAFF` | primary text | primary ink; no colored headings |
| Bullet color/border | css-only `--ls-block-bullet-*` | `#403f53 / #d6deeb`; dark border `#4b6479` | muted text at rest; accent + halo on hover | `#C2C2C2 / #555555`; border alpha `.20/.18`; hover `#9B9B9B / #888888` |
| Bullet active/hover states | missing | mostly inherit state behavior | accent hover + scale halo | explicit quiet mid-gray hover; active neutral tokens |
| Blockquote foreground/background/border | css-only `--ls-page-blockquote-*` | light `#403f53/#F6F6F6/#2AA298`; dark `#d6deeb/#01111d/#5f7e97` | secondary text, control fill, accent-mixed 58-65% border | secondary text, paper fill, `#D0D0D0 / #3A3A3A` border |
| Inline code foreground/background | css-only `--ls-page-inline-code-*` | light `#994cc3` on `#F0F0F0`; dark `#c5e478` on `#0b2942` | foreground inherits, control fill | same ink on `#ECECEC / #262626` |
| Inline code padding/radius/border | missing | `2px 6px`, radius 3px, 1px border | radius 6px, border color | quiet token-driven fill; no decorative border emphasis |
| Code block foreground/background/border | missing as host semantic slots | light `#403f53` on `#F6F6F6`, border `#d9d9d9`; dark `#d6deeb` on `#01111d`, border `#122d42` | translucent white/dark fill, border, inset top highlight | font family is the main customization; colors otherwise inherit code-neutral values |
| Code line number/active line/language badge | missing | dark `#4b6479` line numbers, `#010d18` active line; light `#90A7B2`, `#F0F0F0` | not customized | not customized except font and selection/caret |
| Mark/highlight foreground/background | css-only `--ls-page-mark-*` | inherit | inherit | `#222222` on `#FFF1A8` / `#D0D0D0` on `#5C5326` |
| Checkbox/check color/border/checked fill | css-only `--ls-page-checkbox-*` | border `#2AA298 / #5f7e97`; checked fill follows border | border-strong unchecked; accent checked; radius 5px | `#9B9B9B / #6E6E6E`, border `#C2C2C2 / #555555` |
| Priority marker color | missing | `#de3d3b / #c792ea` | inherit | inherit |
| Timestamp color | missing | `#0c969b / #7fdbca` | inherit | inherit |
| Property key color/size/weight | css-only background variables; typography role missing | primary text keys | muted, `.84em`, weight 620 | secondary gray, 15px, weight 400, line box 28px |
| Property value color/size | missing | inherit | primary/secondary hierarchy | ink, 15px |
| Property container/pill style | css-only backgrounds; semantic variant missing | filled/property background `#F6F6F6 / #0b2942` | transparent containers, outlined pill/control surfaces | filled capsules removed; quiet caption with hover wash |
| Table stripe/header/hover/resize | css-only stripe; other roles missing | stripe `#F6F6F6 / #010b14`; header border guideline | transparent rows, bg-soft sticky/header/stripe, accent hover/resize | stripe `#FFFFFF / #1F1F1F`; otherwise quiet neutral |
| Scrollbar foreground/background/hover/width | css-only color/width variables | dark `#084d8180` on `#010b14`; width inherited | thin 8px translucent white scrollbar, transparent track | inherit |
| Editor caret | missing | inherit | inherit | azure `#00C5FF`; 2px CodeMirror caret |
| Notification surface/text | missing typed roles; theme invents legacy variables | inherit | panel-strong surface, primary text | inherit |
| Icon/search-icon colors | css-only `--ls-icon-color`, search variants | light `#403f53`; dark base `#d6deeb`, sidebar `#5f7e97` | secondary text with opacity states | neutral scale inheritance |

### Typography, layout, shape, and spacing

| Token needed | Host today | Night Owl | Transparent | iA Writer |
|---|---|---|---|---|
| Body font family | typed `font_family/font_stack` | inherit host default | Inter plus platform/system fallbacks | iA Writer Duo primary, Quattro/system monospace fallbacks |
| Code font family | missing | inherit | inherit | iA Writer Mono / `iawriter-mono`, monospace fallback |
| Bundled font assets | missing | none | none | 14 `@font-face` declarations backed by 12 WOFF2 files for Quattro, Duo, Mono plus license files |
| Body/page text size | typed `page_text_size` | `1em` | inherit | 18px |
| Page title size | typed `page_title_size` | inherit | inherit | 30px |
| Body line height | typed single `line_height` | inherit host | inherit host | 1.7 unitless |
| Editing/preview line-height parity | missing; host correctness issue | not applicable | not applicable | same 1.7 must apply to editor textarea and rendered block |
| Heading line height | missing | inherit | inherit | 1.3 |
| Font weights | typed four generic weights | body 400; title 500 light | title 650, property key 620, sidebar items 400 | body inherited regular; headings 700; property keys 400 |
| Letter spacing | missing | content `.002em`; sidebar uses default | title/headings `-0.025em` | tags/block refs `.02em`; body normal |
| Content width regular/wide | css-only `--ls-main-content-max-width*` | inherit | regular 780px; table pages conditionally up to 900px; responsive 760px cap | regular 920px, wide 1280px |
| Left sidebar width | css-only `--ls-left-sidebar-width` | inherit | 252px | inherit |
| Sidebar item font size | missing | 13px | inherit | inherit |
| Radius scale | css-only low/medium radius only | checkbox 2px, inline code 3px, buttons inherited | xs 4px, small 6px, medium 9px, pill 999px, mobile medium 13px | quiet controls 6px |
| Border widths | missing | blockquote 3px; hairlines mostly 1px | mostly 1px; blockquote 3px; checkbox/scrollbar-specific widths | quote/property widths mostly inherited; no arbitrary width scale |
| Block/page/property spacing | missing | blocks container padding 10px; color-level content `5px 0`; hr margin `.7em` | page top `clamp(1.5rem,4vh,3rem)`; properties `.65rem .8rem` / `.45rem .6rem` | alignment geometry derived from line height rather than hand padding |
| Scrollbar width | css-only `--ls-scrollbar-width` | inherit | 8px/thin | inherit |

### Compositor and motion tokens

| Token needed | Host today | Night Owl | Transparent | iA Writer |
|---|---|---|---|---|
| Alpha-bearing surface colors | color fields accept strings today, but no typed alpha/material semantics | limited transparent backgrounds | central design feature: most surfaces are translucent | limited alpha washes |
| Scene/wallpaper paint | missing | none | dark multi-layer radial+linear gradient; light linear gradient; cover, center | none |
| Wallpaper blur/overscan/scale | missing | none | wallpaper blurred 24px, inset negatively, scale 1.02 | none |
| Veil/dimming layer over wallpaper | missing | none | fixed full-window overlay using `--lt-bg` | none |
| Backdrop blur/saturation/brightness | missing | none | floating surfaces blur 18px + saturate 130%; overlay blur 4px; header blur 2px; sidebars brightness .96 | none |
| Floating shadow | missing as typed token | inherit | `0 18px 54px` black alpha .28 dark, green alpha .16 light | mostly removes shadows/rings |
| Control/button shadow | missing | inherit | primary button colored shadow; bullet hover halo | calm inset focus ring only |
| Transition duration/easing | missing | none | 420ms cubic-bezier(.16,1,.3,1), mobile 180ms; some header controls fixed 180ms | none |
| Entrance animation | missing | none | modal/cmdk translate+scale+fade keyframes | none |
| Hover/press transforms | missing | none | press scale .94/.98, card hover translateY(-1px), bullet hover scale 1.08 | none |
| Responsive token variation | missing | none | width/blur/radius/motion change at 900px/600px | no media query; geometry derives from type metrics |
| Accessibility adaptation | missing | none | reduced-motion override; high-contrast border/text overrides | relies on simple contrast and host behavior |

## What the host must add

The gap is not one flat list of extra color strings. The reference themes require
five structural additions.

### 1. First-class color scales and controlled derivations

Add neutral and accent ramps as typed twelve-step arrays, including their alpha
variants. This is mandatory because iA Writer neutralizes the entire accent ramp
and Transparent replaces the gray ramp with translucent overlay steps. Semantic
roles should default to scale positions, but an explicit semantic value must be
able to override the derived default.

Add a closed color-expression type. Transparent is not representable as only
literal hex colors because it intentionally follows the user's accent and uses
ratios such as 1%, 7.5%, 11%, 28% and 72% over transparent. The format needs
only three forms:

```json
{ "type": "literal", "value": "#011627" }
{ "type": "ref", "token": "accent.9" }
{ "type": "mix", "color": { "type": "ref", "token": "accent.9" }, "with": "transparent", "ratio": 0.11 }
```

References are restricted to known token paths, cycles are validation errors,
and the host resolves everything before rendering. Raw CSS strings such as
`var(...)`, `calc(...)`, `color-mix(...)`, `url(...)` or `!important` are never
accepted. This preserves the useful expressive power without admitting CSS.

For implementation planning, the proposed token tree is:

```text
scales
  neutral[12], neutralAlpha[12], accent[12], accentAlpha[12]
colors
  surface: canvas, raised, sunken, selected, elevated, overlay
  text: primary, secondary, muted, title, onAccent, onActive, sidebar
  border: primary, secondary, tertiary, guide, focus
  accent: primary, hover, active, onAccent, onActive
  interaction: rest, hover, active, selectionBackground, selectionText,
               blockHighlight, focusRing
  chrome: menuHover, menuChosen, icon, searchIcon,
          notificationBackground, notificationText,
          scrollbarForeground, scrollbarBackground, scrollbarHover
  editor: link, linkHover, linkRef, linkRefHover, blockRef, bracket,
          decoration, decorationHover, heading,
          tagText, tagHover, tagBackground, tagBorder,
          bullet, bulletBorder, bulletHover, bulletActive, thread,
          quoteText, quoteBackground, quoteBorder, quoteBorderWidth,
          inlineCodeText, inlineCodeBackground, inlineCodePadding,
          codeText, codeBackground, codeBorder, codeLineNumber,
          codeActiveLine, codeLanguageBadge, codeCaretWidth,
          markText, markBackground,
          checkboxCheck, checkboxBorder, checkboxFill,
          priority, timestamp, caret
  property: keyText, valueText, background, pageBackground, border,
            pillText, pillBackground, pillBorder
  table: stripe, headerText, headerBackground, rowHover, resizeHandle
typography
  body: family, size, lineHeight, weight, letterSpacing
  title: size, lineHeight, weight, letterSpacing
  heading: lineHeight, weight, letterSpacing
  code: family
  property: keySize, valueSize, lineHeight, keyWeight
  sidebarItem: size
layout
  contentWidth.regular, contentWidth.wide, leftSidebarWidth,
  blockPadding, pageTopPadding, propertyPadding
shape
  radius.xs, radius.sm, radius.md, radius.pill,
  borderWidth.hairline, borderWidth.emphasis, scrollbarWidth
scene
  canvas, wallpaper.paint, wallpaper.position, wallpaper.size,
  wallpaper.blur, wallpaper.overscan, veil
materials
  app, header, sidebar, card, table, input, button, menu, popup,
  dialog, commandPalette, notification, overlay
motion
  duration.fast, duration.normal, duration.slow, easing, entrance
variants
  linkDecoration, propertyPill, tableSurface, headerSidebarBlend
```

A theme document is sparse: omitted tokens inherit the built-in theme's value.
That is intentional overlay semantics, not validation of incomplete input. Any
token present in the document must be complete and valid for its type.

### 2. Editor/content semantic roles

Promote the existing stylesheet-owned roles into typed slots and add the missing
state/detail roles:

- links, external links, page refs, brackets, block refs, tags;
- link/ref decoration color, style, thickness and underline offset;
- headings as a content role distinct from body text;
- bullet rest/hover/active colors, border/halo and thread/guide color;
- blockquote text/fill/bar width/color/radius;
- inline code and fenced code foreground/background/border, language badge,
  line number and active line;
- mark foreground/background;
- checkbox border/check/fill, priority-marker color and timestamp color;
- property key/value typography and colors, plus property container state;
- table stripe/header/hover/resize-handle colors;
- scrollbar colors and width;
- caret color and code-caret width;
- notification and icon roles.

Many of these already exist as `--ls-*` CSS variables, so the web implementation
can often be a promotion rather than a visual rewrite. Native needs the same
semantic roles in the typed snapshot rather than ad hoc lookups.

### 3. Component materials and interaction states

The existing five component records are too narrow and too opaque. Introduce a
`material` concept for host surfaces:

```json
{
  "color": { "type": "literal", "value": "#0810078a" },
  "backdrop": { "blur": { "px": 18 }, "saturate": 1.3 },
  "fallbackColor": { "type": "literal", "value": "#122b1cf5" },
  "shadow": { "x": 0, "y": 18, "blur": 54, "color": "#00000047" },
  "border": { "width": 1, "color": { "type": "ref", "token": "border.subtle" } },
  "radius": { "type": "ref", "token": "radius.md" }
}
```

Use materials for the application canvas, sidebar, header, content card, table,
menu, popup, dialog, command palette, notification and overlay. Keep the state
roles `rest/hover/active/selected/disabled` uniform across components.

Transparency is therefore not a special boolean. It is the combination of:

1. alpha-bearing colors on materials;
2. a host-owned scene layer behind the application;
3. typed backdrop-compositor operations;
4. explicit fallback colors where a platform cannot or should not perform the
   effect.

`backdrop-filter` itself must never appear as a string. `blur`, `saturate` and
`brightness` are bounded numeric fields. The host owns compositing order. A
theme cannot create arbitrary pseudo-elements or stack independent layers inside
a component.

### 4. Typography roles, font assets, and metric-derived alignment

Typography must grow beyond one family and one line height:

- body, title, heading, code, property-key/value and UI-control font roles;
- bundled font assets with weight/style metadata;
- body/title/heading line heights;
- letter spacing for title/headings and small metadata;
- weight roles rather than only four global numbers;
- content measure regular/wide and sidebar width;
- radius/spacing scales, blockquote/control border widths, and a small number
  of semantic spacing slots.

iA Writer exposes an important boundary. Its bullet and task-marker alignment
rules are not really theme taste; they compensate for the host's fixed 24px
control boxes while the theme legitimately changes line height. The correct
portable design is for the host to derive control-row height and optical center
from the active type metrics. That logic belongs in the host renderer for every
theme, not in a token. The theme supplies `fontSize` and `lineHeight`; the host
must align bullets and status markers correctly.

### 5. Scene, motion, and accessibility policy

Transparent needs typed scene and motion concepts:

- `scene.canvas`, `scene.wallpaper`, `scene.veil`;
- wallpaper paint as a typed solid/gradient/image-asset union, plus position,
  size, blur and overscan;
- interaction duration and easing tokens;
- optional entrance emphasis for floating surfaces.

Motion must respect platform reduced-motion settings automatically. A theme may
suggest duration/easing, but the host clamps durations and disables nonessential
animation when the user requests reduced motion. Universal `* { animation: ... }`
behavior is not a theme capability.

High-contrast adaptation likewise should be host policy over typed tokens: the
host may raise border alpha/contrast or reject insufficient contrast, but themes
do not write media queries. The long-term question of strict contrast enforcement
is left open below.

## Proposal

Package a portable theme as a declarative document with typed values, explicit assets and host-managed activation.

### Manifest kind

Extend the portable manifest with a first-class theme kind:

```json
{
  "id": "logseq-transparent",
  "name": "Logseq Transparent",
  "version": "0.4.2",
  "kind": "theme",
  "entry": "theme.json",
  "description": "A calm, translucent glass theme designed for Logseq DB."
}
```

The current validator admits only `headless` and `webview` kinds and defaults
`main` to `main.js` (`deps/ui/src/contracts/plugin_manifest.ml:24-40`,
`157-179`). For `kind: "theme"`:

- `entry` is optional, defaults to `theme.json`, and must pass the existing
  safe package-path validation;
- `main` is forbidden rather than defaulted;
- `capabilities` is forbidden or must be empty;
- unknown keys remain hard errors, matching the existing fail-closed manifest
  policy (`plugin_manifest.ml:7-10`);
- fonts/images are package assets referenced only by relative paths inside the
  theme document.

The package still uses the marketplace/plugin distribution pipeline, signing,
versioning, install/uninstall storage, icons and review metadata. It is a plugin
package by distribution, but not a code plugin by execution.

### Theme document shape

```json
{
  "specVersion": 1,
  "appearance": "adaptive",
  "assets": {
    "fonts": [
      {
        "id": "ia-writer-duo",
        "family": "iA Writer Duo",
        "path": "fonts/iAWriterDuoS-Regular.woff2",
        "weight": 400,
        "style": "normal"
      }
    ],
    "images": []
  },
  "shared": {
    "typography": {
      "body": { "font": { "asset": "ia-writer-duo", "fallback": "system-monospace" }, "size": { "px": 18 }, "lineHeight": 1.7 },
      "code": { "font": { "asset": "ia-writer-mono", "fallback": "system-monospace" } },
      "title": { "size": { "px": 30 }, "lineHeight": 1.3 }
    },
    "layout": {
      "contentWidth": { "regular": { "px": 920 }, "wide": { "px": 1280 } }
    }
  },
  "modes": {
    "light": {
      "scales": {
        "neutral": [
          "#F7F7F7", "#F2F2F2", "#ECECEC", "#E6E6E6",
          "#DEDEDE", "#D6D6D6", "#CCCCCC", "#C2C2C2",
          "#9B9B9B", "#838383", "#6E6E6E", "#222222"
        ],
        "accent": [
          "#F4F6F7", "#EDF0F2", "#E6EAEC", "#DEE3E6",
          "#D5DBDF", "#CBD2D7", "#BDC6CC", "#AAB4BB",
          "#8A949B", "#78838A", "#5E696F", "#3F484E"
        ]
      },
      "colors": {
        "text": { "primary": "#222222", "secondary": "#6E6E6E" },
        "editor": { "caret": "#00C5FF", "selectionBackground": "#C5E4F4" }
      }
    },
    "dark": {
      "colors": {
        "text": { "primary": "#D0D0D0", "secondary": "#A0A0A0" },
        "editor": { "caret": "#00C5FF", "selectionBackground": "#234E58" }
      }
    }
  }
}
```

`shared` is the base document; mode objects are sparse overrides. The validator
merges them deterministically and then checks the complete effective document.
Unknown token paths, malformed values, duplicate asset ids, asset path escape,
cycles, unsupported units and missing asset files are hard errors.

`appearance` is one of:

- `adaptive`: both light and dark token sets exist, or a single shared set is
  intentionally mode-independent; the user's light/dark/system mode chooses the
  effective set;
- `light`: the theme is deliberately light-only and forces light appearance;
- `dark`: the theme is deliberately dark-only and forces dark appearance.

Requiring every theme to author both modes would exclude valid single-appearance
themes such as many dark-only editor themes. Forcing appearance is preferable to
silently applying a dark token set in a light host mode without declaring that
intention.

### Typed value grammar

The document is data, not CSS. Initial scalar types:

- color: sRGB hex with optional alpha, or `{h,s,l,alpha}` object, or a closed
  reference/mix expression;
- length: `{px:n}`, `{rem:n}`, `{em:n}` in bounded ranges; viewport units only
  in host-approved layout slots;
- number: bounded unitless values such as line height and opacity;
- duration: milliseconds or seconds in a bounded range;
- easing: a small enum such as `linear`, `ease`, `ease-out`, `emphasized`;
- paint: solid color, linear/radial gradient stops, or package image asset;
- font reference: bundled asset id plus a host fallback role;
- enum variants only where the host has a real semantic alternative.

No arbitrary strings are interpreted as CSS. This is the central security and
portability invariant.

### Data-only execution model — recommended

Themes should be **data-only packages**. Installing or selecting one must not
create a QuickJS runtime, evaluate JavaScript, open a WebView, request broker
capabilities, or consume plugin runtime memory. The host performs this pipeline:

1. verify package integrity/signature;
2. parse `manifest.json` and validate `kind: "theme"`;
3. parse and validate the immutable theme document and referenced assets;
4. compile shared + mode token sets into the host's canonical token snapshot;
5. atomically swap one generation of the theme snapshot;
6. notify renderers that the theme generation changed.

A normal plugin-facing `logseq.Theme.apply(tokenMap)` operation should **not**
exist in v1. The reference themes prove runtime code is unnecessary: iA Writer
already goes out of its way to have no entry point, and Transparent's JavaScript
is only a handshake side effect of the legacy packaging model. A runtime apply
API would reintroduce execution, lifecycle, revocation, race and capability
questions for no expressive benefit.

If a future product need genuinely requires computed themes, treat that as a
separate capability proposal (`theme-write`) for code plugins, with explicit
consent and generation conflict rules. Do not weaken the static theme path.

### Activation and persistence

- Exactly one theme package is active at a time. There is no stacking or
  priority ordering between theme packages.
- Theme choice is orthogonal to light/dark/system mode for adaptive themes.
  Static light/dark themes force their declared appearance while active.
- Activation is user-switchable from settings and the command palette. Selecting
  a new theme atomically replaces the old one; disabling or uninstalling the
  active package returns to the built-in theme.
- Theme selection is host user preference, not graph data and not plugin-owned
  storage. A package must not be required to remain installed merely because it
  wrote the setting that selected it. Recommended keys are conceptual
  `ui.theme.id` and `ui.theme.mode`; exact storage naming follows the host
  preferences system.
- Mode flipping does not reload or reactivate the package. Both effective mode
  token sets are compiled/validated up front; only the resolved snapshot changes.
- Updates are immutable generations. If a new version is invalid, the host keeps
  the last valid installed generation visible, marks the update failed, and does
  not partially apply tokens. This is not a compatibility fallback for malformed
  input; it is transactional update semantics.
- Asset unloading is deterministic because fonts/images are immutable package
  files tied to the theme generation. There are no callbacks or subscriptions to
  invalidate.

Whether the active theme preference synchronizes across a user's devices is a
product decision. The recommendation is device-local by default because readable
contrast, font availability, performance and transparency quality are
hardware-dependent, but this needs explicit user input.

### Security posture

A data-only theme has no meaningful runtime attack surface beyond parsing and
rendering. The validator must still enforce:

- maximum document size, token count, nesting depth and string length;
- strict numeric ranges for alpha, blur, font sizes, widths, spacing and motion;
- whitelisted asset extensions/formats, magic-byte validation and size caps;
- package-local asset paths only; no remote URLs and no ambient network;
- no executable content in fonts/images beyond their format decoders;
- closed references and acyclic derivations;
- strict rejection of unknown keys/token paths.

The security win is substantial: no consent prompt is needed for capabilities
because there are no capabilities, and marketplace review can focus on visual
quality, licensing and malformed-content abuse rather than behavior.

## Special cases and honest limits

### Transparency and backdrop filtering

Transparency is representable, but only by designing compositing as part of the
token model. Alpha colors alone are insufficient: Transparent depends on a
host-owned wallpaper scene, a veil layer, non-painting intermediate containers,
and per-surface backdrop operations. The portable model should therefore expose
`scene` and `material` tokens as described above.

Exact cross-platform visual identity is still not guaranteed. Blur radius,
saturation and native material interpolation are compositor-dependent, and very
large blurs can be expensive on mobile GPUs. The format should require fallback
colors for translucent materials and allow the host to reduce blur cost while
preserving legibility. The theme author controls the fallback; unsupported input
is never silently reinterpreted.

### Night Owl

Night Owl is the closest to a conventional token theme. Most of its palette,
selection, code, blockquote, checkbox, tag, table and scrollbar customizations
fit semantic tokens once content roles exist. Its main non-palette expressions
are dashed link underlines, external-link icon changes, per-plugin/settings-page
touchups, padding changes and selector-specific button behavior. The first two
can become bounded decoration tokens; most of the rest should either be dropped
or solved by consistent host components.

### iA Writer

iA Writer is typography-heavy but not only typography. The full neutral and
accent ramps, interaction-state washes, neutral link/tag treatment, property
typography, caret, selection and mark colors are tokenizable. Bundled fonts are
a required package-asset feature, not an optional extra.

The bullet/task-marker alignment rules should be host metric correctness. The
quiet-caption treatment of block-below properties is a semantic component
variant at most, not a color token. The detailed specificity warfare in the CSS
disappears entirely because host rendering owns the component tree.

### Transparent

Transparent validates the compositor design. Core glass surfaces, wallpaper,
overlay, shadows, radii and state washes are representable. Several details are
not portable theme semantics:

- header gradients whose stops are computed from sidebar width;
- `:has()` conditional content width when tables are present;
- arbitrary mobile media-query restructuring;
- per-element scale/translate micro-interactions;
- browser scrollbar pseudo-element behavior;
- `body::before`/`body::after` as author-controlled pseudo-elements.

Some can be replaced by host semantics: a `headerSidebarBlend` material variant,
a table-aware layout owned by the host, responsive host layout, reduced-motion
policy and native scrollbar tokens. If a visual detail cannot be named as a
semantic host behavior, it is outside the theme system rather than a reason to
re-admit CSS.

### Fundamental non-tokenizable behavior

The following must remain outside the theme model:

- selectors, pseudo-elements, DOM structure, `!important`, cascading rules;
- arbitrary layout properties such as display, position, flex direction,
  overflow, z-index, transforms attached to individual elements;
- conditional logic, media queries, feature queries and element queries;
- changing icons or injecting textual/glyph content;
- modifying interaction behavior beyond bounded visual states;
- per-element animation keyframes and compositing order;
- hiding or disabling host controls;
- application/plugin marketplace page implementation details.

This is the honest fidelity limit. The ports should preserve identity, legibility
and the major visual language of the three themes, not byte-for-byte CSS side
effects. If pixel-identical reproduction of every selector hack is the acceptance
bar, the token model fails by construction; the correct bar is semantic parity
on host-owned surfaces.

## Porting acceptance plan

1. **Night Owl first** — validates broad conventional color coverage: dual
   appearance, links, headings, bullets, blockquotes, inline/fenced code, tags,
   checkboxes, tables, selection, properties, scrollbars and sidebar states.
2. **iA Writer second** — validates font assets, typography metrics, neutralized
   scales, interaction-state ramps, caret/selection/mark roles, content measure,
   property typography and host metric alignment.
3. **Transparent last** — validates alpha colors, closed accent derivations,
   scene/wallpaper, backdrop materials, shadows, radii, motion policy and
   high-contrast/reduced-motion behavior.
4. For each theme produce side-by-side light/dark native and web captures of the
   journal, a page with nested blocks/properties/tags/code/blockquote/mark, the
   command palette, menus/dialogs, sidebars, tables/cards, and editing selection.
5. Contract tests must prove unknown token rejection, cycle rejection, asset
   escape rejection, one-active-theme replacement, mode switching, static
   appearance forcing, update rollback generation behavior and uninstall revert.

## Alternatives considered

### Keep CSS only on web

Rejected by the existing single-track ADR and by the user. It would preserve the
insecure injection model, fork theme behavior by platform, and make native the
permanent second-class renderer.

### Serialize the current CSS variables as one flat string map

Rejected. It would be easy to implement but would freeze legacy accidents,
permit invalid CSS strings, provide no type safety or validation, fail to model
materials/scenes/fonts, and leave the native host guessing at semantics. The
reference themes show why scales, derivations, assets and compositor operations
must be typed.

### Runtime `logseq.Theme.apply(tokenMap)`

Rejected for v1. It has no advantage for the reference themes and creates code
execution, revocation and lifecycle complexity. Static theme documents are
safer, previewable, cacheable, testable and hot-swappable. A future dynamic
theme capability can be considered independently without compromising the static
path.

### Fully semantic but fixed host materials with no transparency tokens

Rejected because Transparent is one of the required reference themes. Ignoring
compositor effects would make the port cosmetic rather than faithful.

### Unlimited semantic variants for every component

Rejected as a design boundary. Enumerating every observed CSS hack recreates CSS
with worse ergonomics. Variants are allowed only for durable host semantics
(for example link decoration or property-pill presentation), while typography,
color, material, spacing and shape tokens carry most theme identity.

## Acceptance criteria

- Complete the light and dark comparisons for all three reference themes using the surfaces listed in the porting plan.
- Verify token validation, font registration, mode changes, rollback and uninstall behavior on both renderers.

## Risks

- Missing font metrics or unsupported compositing effects can make the same token values render differently on web and native.
- Theme replacement can leave stale resources if activation and rollback use different generations.

## Questions requiring user input

1. Should the active theme selection be device-local, account-synced, or a
   per-device value inside synced preferences? Recommendation: device-local by
   default.
2. What is the acceptance fidelity bar for structural details: semantic parity
   on host surfaces, or closer visual replication requiring more component
   variants? Recommendation: semantic parity; fix host metric/alignment bugs
   globally.
3. Do we need a user-level token override mechanism replacing `custom.css`?
   Transparent currently documents local wallpaper/content-width overrides
   through `custom.css`; the theme-package design does not cover user overrides.
4. May static dark-only/light-only themes force host appearance, or should the
   picker hide themes that do not support the current mode? Recommendation:
   allow forced appearance because it preserves author intent and enables
   dark-only themes.
5. Should the host enforce minimum contrast ratios when applying theme tokens,
   or only warn in validation/marketplace review? Enforcement improves
   accessibility but can reject intentional artistic themes.


## Implementation status (2026-12-05)

Implemented for the first end-to-end port:

- `kind: "theme"` manifests with default `theme.json` entries, forbidden
  `main`, and forbidden non-empty capabilities.
- Strict data-only document validation, including typed colors, bounded
  lengths and numbers, enums, duplicate/unknown-key rejection, asset path
  validation, sparse shared+mode merging, reference resolution and cycle
  detection. Themes never create a QuickJS runtime.
- Compilation into mode-specific host token snapshots, explicit palette
  overrides, atomic generation swaps, settings and theme-picker activation,
  persistence in `plugins/preferences.json`, startup restoration, and
  disable/uninstall rollback to the built-in generation.
- The Night Owl package in `plugin-demos/night-owl`, mirrored as a validator
  fixture in the repository test suite.

Deferred v1 gaps remain asset downloading/registration, compositor scene,
paint, material and motion application, and the deeper scale-generation
model. Invalid replacement documents retain the last valid active generation
by design, but multi-file marketplace asset installation is not yet complete.

## Status update (2026-12-05, pipeline gap fixes)

Device verification on the first port exposed four pipeline gaps, plus three
validator/compiler defects in review. All seven are now fixed:

- The LUI dependency pin matches the value-type adaptation the branch
  carries (`PaintOpsValue`/frame events from the measure-feedback line).
- The plugins manager enumerates theme packages: the Installed tab lists
  every package in the store with kind badge, validation-error state,
  enable/disable switch, activate action for themes and uninstall with
  confirmation; the category chip counts include portable packages. Themes
  never had a QuickJS instance, so the runner-based enumeration used before
  was structurally blind to them.
- Validation failures are no longer silent: a malformed `theme.json`
  produces a host log entry with the precise validation failure (stable
  machine-readable code plus the structured error detail), the manager card
  shows the error, and the settings theme row shows an error line per
  rejected package instead of only a disabled button.
- Uninstall semantics are complete: removing the package directory while
  running is detected by the hot-reload scan and treated as an uninstall —
  the active theme reverts to built-in and the preference is cleared.
  Startup restoration clears the preference when the active theme package
  is missing, so restoring the directory cannot silently reactivate it. A
  present-but-broken package keeps its preference so fixing the document
  hot-reloads into activation.
- Cyclic scale references through the short step alias (`accent.1` for
  `scales.accent.1`) are hard validation errors; previously they passed
  validation and looped the compiler on the UI thread.
- Mode overrides replace leaf values atomically instead of deep-merging
  them, so a mode changing a shared length's unit no longer produces an
  invalid two-unit chimera.
- References to omitted built-in color roles resolve through the host
  defaults for every schema color path, including `rgb()`/`rgba()` host
  strings (focus rings, faint borders); previously they raised out of
  compilation.

## Status update (2026-12-05, font registration and scene compositor)

The two fidelity-defining host runtime gaps are now implemented for the SDL
native host:

- **Plugin font registration.** Theme font assets are no longer merely
  existence-checked during validation: the compiled generation carries its
  font asset list, and the package store registers the files with the
  platform font system exactly while the generation is active. Registration
  precedes snapshot installation so the first paint of a new generation
  already resolves the theme families through the same named-family lookup
  the built-in fonts use; switching or clearing the theme unregisters the
  previous generation's files. On macOS this is exact process-scoped
  CoreText registration and unregistration per file
  (`CTFontManagerRegisterFontsForURL`/`CTFontManagerUnregisterFontsForURL`).
  On Linux registration goes through fontconfig per file, and on Windows
  through the DirectWrite custom font collection; neither platform API
  offers removal, so there the files stay resolvable for the process
  lifetime — invisible in practice because an inactive generation's
  typography never references those families, unless two themes pin the
  same family name to different files. Asset installation over HTTP still
  rejects font-bearing packages (`theme:asset-install-unsupported`); the
  registration path covers packages present in the store directory.

- **Scene/compositor tokens.** Snapshots now carry a typed scene:
  `wallpaper` (solid / linear-gradient / radial-gradient / image) and
  `veil`, compiled from `scene.wallpaper.paint` and `scene.veil` with full
  reference/mix resolution. In the native compositor the scene paints at
  the bottom of the display list — below every application op — once per
  frame inside the render pipeline, so every renderer (Metal, GL, CPU,
  Cocoa tiles) composites it identically: the wallpaper fills the window,
  the alpha-carrying veil dims it, and the application canvas and surfaces
  composite on top with whatever alpha the theme gives them. Alpha
  compositing of surface colors needed no new machinery: the scene graph's
  fills already blend over what was painted before, and the canvas token
  flows through the existing color pipeline as an alpha-carrying hex.
  Linear multi-stop gradients paint exactly as piecewise two-stop bands
  along the vertical axis (the document model carries no direction token).
  The overlay/caret cache keys on the theme generation, so generation and
  mode swaps repaint the scene.

Honest deferrals, with the exact primitive each one needs:

- **Radial-gradient and image wallpapers** compile into their typed slots
  but paint nothing in the SDL compositor: `Lui_scene.paint` has no radial
  or bitmap primitive for fills (`Solid`/`Linear`/`Oklab`/`Stripes` only).
  They are never approximated by a flatter paint; adding them means a new
  radial/bitmap fill kind in lui's scene model.
- **Backdrop blur/saturate/brightness on materials** remains deferred. The
  primitive exists — `lui_plugin_glass` ships a backdrop-blur scene effect
  with GPU shaders and a CPU twin — but materials are per-surface scene
  effects that must be emitted interleaved in the display list by lui's
  paint pipeline when a surface declares the material, which is a lui-side
  paint-layer hook, not something the host can inject from outside the
  op stream. Translucent material colors already composite correctly
  without it.
- **Wallpaper blur/overscan/scale and position/size for image paints** are
  deferred with the image primitive. `materials.*` tokens and `motion.*`
  tokens still validate but do not drive rendering yet.
