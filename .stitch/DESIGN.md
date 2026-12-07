---
name: Logseq
colors:
  background: '#fcfcfc'
  on-background: '#171717'
  surface: '#fcfcfc'
  on-surface: '#171717'
  surface-container: '#f8f8f8'
  surface-container-high: '#f3f3f3'
  surface-container-highest: '#ededed'
  card: '#ffffff'
  on-card: '#020817'
  outline: '#ebeaeb'
  outline-variant: '#e2e2e2'
  input: '#e2e8f0'
  on-surface-variant: '#6f6f6f'
  primary: '#037dba'
  on-primary: '#ffffff'
  secondary: '#f1f5f9'
  on-secondary: '#0f172a'
  link: '#1b6898'
  link-hover: '#11547e'
  text-selection: '#e4f2ff'
  block-selection: '#c0e6fd'
  text-highlight: '#fef3ac'
  on-text-highlight: '#262626'
  error: '#ef4444'
  on-error: '#f8fafc'
typography:
  page-title:
    fontFamily: Inter
    fontSize: 36px
    fontWeight: '500'
    lineHeight: '1.5'
  heading-1:
    fontFamily: Inter
    fontSize: 2rem
    fontWeight: '600'
    lineHeight: '1.38'
  heading-2:
    fontFamily: Inter
    fontSize: 1.5rem
    fontWeight: '600'
    lineHeight: '1.38'
  heading-3:
    fontFamily: Inter
    fontSize: 1.2rem
    fontWeight: '600'
    lineHeight: '1.15'
  heading-4:
    fontFamily: Inter
    fontSize: 1rem
    fontWeight: '600'
    lineHeight: '1.5'
  heading-5:
    fontFamily: Inter
    fontSize: 0.83rem
    fontWeight: '600'
    lineHeight: '1.5'
  heading-6:
    fontFamily: Inter
    fontSize: 0.75rem
    fontWeight: '600'
    lineHeight: '1.5'
  body-base:
    fontFamily: Inter
    fontSize: 16px
    fontWeight: '400'
    lineHeight: '1.5'
  label-md:
    fontFamily: Inter
    fontSize: 14px
    fontWeight: '500'
    lineHeight: 20px
  label-sm:
    fontFamily: Inter
    fontSize: 12px
    fontWeight: '500'
    lineHeight: 16px
  code-inline:
    fontFamily: 'MonoLisa, Fira Code, Monaco, Menlo, Consolas, Courier New, monospace'
    fontSize: 0.9em
    lineHeight: '1.45'
    letterSpacing: '0'
rounded:
  sm: 4px
  DEFAULT: 6px
  md: 6px
  lg: 8px
  full: 9999px
spacing:
  unit: 4px
  xs: 4px
  sm: 8px
  md: 16px
  lg: 24px
  xl: 32px
  gutter: 16px
---

# Design System: Logseq

## 1. Visual Theme & Atmosphere

Logseq feels like a working notebook. A nearly white writing surface sits beside a pale gray navigation rail in light mode. Dark mode gives the same workspace a deep blue-green canvas with cool gray text and pale teal links. The chrome is quiet, and small blue accents in light mode pick out links, focused controls, and affirmative actions.

The outline is compact inside a roomy reading column. Small bullets and hairline guides organize related ideas, while page titles and journal boundaries give the eye longer pauses. Page and graph icons carry local meaning. The UI uses Tabler line icons for actions and ships a Logseq mark as its favicon and touch icon. [Application template](../resources/index.html), [app mark](../resources/img/logo.png), [SHUI icons](../deps/shui/src/logseq/shui/icon/v2.cljs)

This reference was extracted from the shared ClojureScript Web and Electron UI. The YAML palette uses the built-in Logseq light appearance. Dark values below describe the same appearance in dark mode. Alternate accent presets remap the neutral and accent scales through the theme. [Theme selection](../src/main/frontend/components/theme.cljs), [accent presets](../src/main/frontend/shui/colors.css)

## 2. Color Palette & Roles

### Primary Foundation

| Role | Light | Dark | Where it appears |
| --- | --- | --- | --- |
| Writing canvas | Paper White `#fcfcfc` | Deep Petroleum `#002b36` | Main workspace background |
| Sidebar surface | Pale Gray `#f8f8f8` | Harbor Teal `#023643` | Navigation rail and low-emphasis surfaces |
| Recessed surface | Mist Gray `#f3f3f3` | Ink Teal `#08404f` | Subtle inset areas and gray-scale utility fills |
| Navigation hover and active | Pebble Gray `#ededed` | Deep Lagoon `#094b5a` | Current route and pointer hover fill |
| SHUI card | White `#ffffff` | Dark Petroleum `#002933` | Bordered card primitive |
| SHUI border and input | Soft Gray `#ebeaeb` and Cool Gray `#e2e8f0` | Teal Line `#003947` and Slate Teal `#294556` | Hairline component borders and form fields |
| Heading divider | Line Gray `#e2e2e2` | Blue Teal `#126277` | Gray step 06 on level-one and level-two block headings |

The dark utility colors at gray steps 02–06 rely on the classic theme's surface fallbacks. SHUI card, form, and overlay surfaces use separate component tokens. [Body styling](../src/main/frontend/common.css), [classic theme](../src/main/frontend/shui/vars-classic.css), [SHUI base](../src/main/frontend/shui/index.css), [palette mapping](../tailwind.config.js)

### Accent & Interactive

| Role | Light | Dark | Where it appears |
| --- | --- | --- | --- |
| Primary action and focus | Logseq Blue `#037dba` with White `#ffffff` | Logseq Blue `#037dba` with White `#ffffff` | Solid actions, focus outlines, and selected SHUI controls |
| Secondary action | Cloud Gray `#f1f5f9` with Navy Ink `#0f172a` | Harbor Slate `#19394d` with Soft White `#fafafa` | Secondary and ghost button states |
| General link and hover | Lake Blue `#1b6898` → Deep Lake Blue `#11547e` | Pale Teal `#9bd3d4` → Ice Teal `#edfdfd` | Inline links with accent steps 11 and 12 |
| Text selection | Powder Blue `#e4f2ff` | Bright Blue `#338fff` | Selected text in document content |
| Block selection | Clear Sky `#c0e6fd` | Deep Tidal Blue `#0a3d4b` | Selected blocks and table cells |
| Text highlighting | Butter Yellow `#fef3ac` with Charcoal `#262626` | Butter Yellow `#fef3ac` with Charcoal `#262626` | Marked text and matched phrases |

Use the strong primary fill for explicit actions. Keep ordinary navigation, row tools, and incidental controls neutral. Block selection and text selection serve different interactions and have separate fills. [Accent scale](../src/main/frontend/shui/radix.css), [classic roles](../src/main/frontend/shui/vars-classic.css), [content states](../src/main/frontend/common.css)

### Typography & Text Hierarchy

| Role | Light | Dark | Where it appears |
| --- | --- | --- | --- |
| Workspace ink | Ink Black `#171717` | Cool Mist `#a4b5b6` | Default body and page-title color |
| Classic document text | Warm Graphite `#433f38` | Cool Mist `#a4b5b6` | Paragraphs and classic editor styles |
| SHUI card text | Midnight Ink `#020817` | Frosted White `#f2f2f2` | Card foreground |
| Quiet gray utility text | Ash Gray `#6f6f6f` | Silver Gray `#a0a0a0` | Gray step 11 for secondary details and labels |
| Form placeholder | Medium Gray `#858585` | Mid Gray `#7e7e7e` | SHUI muted-foreground token |

### Functional States

Toasts keep the theme background and border and convey status through a labeled message with a distinct 20px icon. The swatches below include alpha, expressed as `#rrggbbaa`.

| State | Light icon | Dark icon | Icon shape |
| --- | --- | --- | --- |
| Information | Signal Blue `#0091fffa` | Bright Signal Blue `#0095fffa` | Circled information |
| Success | Leaf Green `#008f4acf` | Mint Green `#47ffa69a` | Circled check |
| Warning | Golden Yellow `#f7ce00fa` | Lemon Yellow `#fff45efa` | Circled alert |
| Error | Signal Red `#d10007c2` | Coral Red `#ff595ff0` | Circled cross |

Destructive controls use a dedicated fill, Action Red `#ef4444` in light mode and Deep Red `#7f1d1d` in dark mode, paired with Off White `#f8fafc`. [Notification icons](../src/main/frontend/handler/notification.cljs), [SHUI state styles](../src/main/frontend/shui/index.css), [alpha palettes](../src/main/frontend/shui/radix.css)

## 3. Typography Rules

### Hierarchy & Weights

Inter is the default. Its crisp, open letterforms suit compact navigation and long notes alike. The app can apply a serif stack led by Lyon Text or a monospace stack led by iA Writer Mono to the editor or globally. Inline code has its own monospace stack led by MonoLisa, followed by Fira Code and system monospace faces. [Default font and scales](../src/main/frontend/shui/vars-classic.css), [font preferences](../src/main/frontend/components/theme.css), [inline code](../src/main/frontend/common.css)

| Usage | Family, size, and weight | Line height |
| --- | --- | --- |
| Page or journal title | Inter, 36px, 500 medium | 1.5 inherited at rest |
| Block H1 and H2 | Inter, 32px and 24px, 600 semibold | 1.38 |
| Block H3 | Inter, 19.2px, 600 semibold | 1.15 |
| Block H4, H5, and H6 | Inter, 16px, 13.28px, and 12px, 600 semibold | 1.5 inherited at rest |
| Body and ordinary blocks | Inter, 16px, 400 regular | 1.5 |
| Navigation and form text | Inter, 14px, 500 for labels and controls | 20px general, 16px in sidebar navigation |
| Badges, hints, and metadata | Inter, 12px, 500–600 | Typically 16px |
| Inline code | Monospace, 0.9em, inherited weight | 1.45 for unmarked inline code |

Sizes for block headings assume a 16px root. Editable H3–H6 use a 24px line box. H1 and H2 have a 1px bottom rule in the outline and use a transparent rule in the editable textarea to preserve alignment. Inline block references use a 16px heading and omit the rule. [Outline typography](../src/main/frontend/components/block.css), [SHUI text primitives](../deps/shui/src/logseq/shui/components.cljs)

### Spacing Principles

Body and page text use the default tracking. Inline code explicitly uses zero letter spacing. Compact card and dialog titles use tighter tracking. H1 and H2 block headings use 4px above, 8px below, and 4px padding before the rule. Body text uses a 24px line box at the default size, leaving room for notes to wrap and keeping the bullet aligned to the first line.

## 4. Component Stylings

### Buttons

The standard SHUI button is 40px high, with 16px horizontal padding, a 6px radius, and a 14px medium-weight label. Medium, large, small, and extra-small variants are 36px, 44px, 28px, and 24px high. Icon-only controls typically use a 20px Tabler icon inside a 32px box. Toolbar icons generally use the ghost treatment.

A solid action uses the primary color at 90% opacity as its resting fill and at full strength on hover. Secondary actions use a neutral fill, outline actions use the background and a border, and ghost actions take on a light fill on hover. The basic color transition is 150ms. Keyboard focus adds a 2px theme ring with a 2px offset. Disabled controls sit at half opacity. [Button primitives](../deps/shui/src/logseq/shui/components.cljs), [icon buttons](../deps/shui/src/logseq/shui/base/core.cljs), [button overrides](../src/main/frontend/shui/index.css)

### Cards & Overlays

SHUI cards use an 8px radius, a hairline border, a slight shadow, and 24px padding in the primary sections. The document canvas and ordinary outline rows are flat. Custom query results use a lightly tinted surface, a small radius, and 16px padding. Popovers and menus use 6px corners, a border, and a soft shadow. Their compact items use 14px labels and rounded highlighted rows.

A standard dialog is centered, with 24px internal padding, 16px gaps, a shadow, and 8px corners from the small breakpoint upward. The backdrop is a 90% theme-background scrim. The dialog enters with a 200ms fade and small scale change. [SHUI surfaces](../deps/shui/src/logseq/shui/components.cljs), [dialog layout](../resources/css/shui.css), [overlay motion](../src/main/frontend/shui/index.css), [query containers](../src/main/frontend/components/reference.css)

### Navigation

The desktop workspace pairs a sticky utility bar with a collapsible left rail. The rail uses 32px rows, usually with a 16px line icon and a 14px medium-weight label. Active and hovered items use the same rounded neutral fill. Favorites use ordinary linked rows, with contextual actions revealed on pointer hover. Shortcut hints sit at the trailing edge. The optional right sidebar stacks reference or outline panels beside the main document. [Header](../src/main/frontend/components/header.css), [navigation markup](../src/main/frontend/components/left_sidebar.cljs), [sidebar styles](../src/main/frontend/components/container.css), [reference sidebar](../src/main/frontend/components/right_sidebar.cljs)

### Inputs & Forms

A standard input is 40px high, with a 1px input-colored border, 6px corners, 12px horizontal padding, and 14px text. Labels are compact and medium weight. Textareas in forms start at 80px high. The keyboard focus treatment matches buttons. The in-place outline editor uses a transparent borderless textarea and inherits the reading text's size and position. This keeps a block visually anchored during editing. [Form primitives](../deps/shui/src/logseq/shui/components.cljs), [outline editor](../src/main/frontend/components/editor.css)

### Outline Blocks, Properties & Search

- **Outline block.** Put the small round bullet in a 1em control slot, with a visible dot about 0.4em wide. Child blocks are indented 29px and joined by a 1px translucent guide. A collapsed branch adds a faint circular surround to its bullet. Ordinary content has a 24px minimum height, and the row has 2px vertical padding on each edge. Text wraps against the first line of its own content. Selected blocks get a softly rounded blue fill. [Block styling](../src/main/frontend/components/block.css)
- **Properties and references.** Keep key–value pairs close to their owning page or block. In a property panel the key column is sized to its contents up to 260px, the value column can wrap, and rows have a 28px minimum height. Page references read as colored text, and inline block references can carry a subtle half-pixel underline. [Properties](../src/main/frontend/components/property.css), [references and tags](../src/main/frontend/components/block.css)
- **Command search.** Use a rounded dialog over the current document, with a wide 20px search input, grouped scrollable results, and a footer for keyboard hints. The result can include a small type icon, one line of breadcrumb context, and up to two lines of main text. Pointer and keyboard highlights both use neutral fills. Light mode adds an inset edge, and dark mode uses the fill alone. The search field uses a plain focused surface inside the dialog. [Command search markup](../src/main/frontend/components/cmdk/core.cljs), [result row](../src/main/frontend/components/cmdk/list_item.cljs), [search states](../src/main/frontend/components/cmdk/cmdk.css)

## 5. Layout Principles

### Grid & Structure

The shell uses flex layout. Center a fluid, left-aligned document column in the space between the sidebars. Its maximum width is 960px in normal mode and 1440px in wide mode. Full-width routes and marginless pages can bypass the cap. The left rail starts at 246px on desktop and can be resized. The right sidebar starts at 40% when opened at its default width and is capped at 60vw in CSS. The root header height token is 48px, with platform-specific adjustments. [Shell structure](../src/main/frontend/components/container.cljs), [shell CSS](../src/main/frontend/components/container.css), [sidebar defaults](../src/main/frontend/state.cljs), [header adjustments](../src/main/frontend/components/header.css)

### Whitespace Strategy

The utility rhythm starts at 4px and commonly uses 8px for adjacent controls, 12px for rail and field insets, 16px for local groups, and 24–32px for overlays and canvas padding. At 640px and above, the main content container uses 32px on the left and vertically, with 16px on the right. At narrower widths its vertical padding drops to 8px, with page-level padding applied separately. Journal entries create a longer pause with a thin divider and 102px of bottom padding. [Container spacing](../src/main/frontend/components/container.css), [journal spacing](../src/main/frontend/components/journal.css)

### Alignment & Visual Balance

Keep the page title, body text, and controls aligned to a stable left edge within each column. Let indentation carry the hierarchy. Give the center column visual priority through its width and quiet background. Reserve stronger borders and shadows for elevated controls. Use lightweight dividers for document sections, tables, and the edges of side panels.

### Responsive Behavior & Touch

- The main shell changes at **640px**. The left rail below that point uses a **74vw** overlay with a shade. At 640px it docks and shifts the content. Pointer-only affordances depend on hover and fine-pointer media queries.
- SHUI uses Tailwind's **640px**, **768px**, **1024px**, **1280px**, and **1536px** viewport tiers at a 16px root. Individual components also respond to their own available space. At a container width of **600px or less**, block rows stack and secondary view actions collapse. The command-search body is 90dvw with a 56rem cap.
- The shared mobile styles honor safe-area insets. The mobile stylesheet gives the page title a **26px** baseline that scales with the mobile font preference. The iOS block editor and reading rows use a **1.6** line height. Desktop outline rows stay compact, and the small-screen layout relies on visible actions and platform navigation. [Responsive shell](../src/main/frontend/components/container.css), [block container query](../src/main/frontend/components/block.css), [mobile overrides](../src/main/mobile/components/app.css), [mobile tab integration](../src/main/mobile/bottom_tabs.cljs)

## 6. Design System Notes for Stitch Generation

### Language to Use

Describe a dense, calm, keyboard-friendly notebook with a continuous writing surface, small outline bullets, thin nesting guides, and compact utility controls. Use an Inter hierarchy, plain surfaces, and small radii. Keep sidebars visually quieter than the document and use accent color where a link, focus state, or action calls for it.

### Color References

For light mode, start with Paper White `#fcfcfc`, Pale Gray `#f8f8f8`, Ink Black `#171717`, and Lake Blue `#1b6898`. For dark mode, use Deep Petroleum `#002b36`, Harbor Teal `#023643`, Cool Mist `#a4b5b6`, and Pale Teal `#9bd3d4`. Keep Logseq Blue `#037dba` for primary actions and focus in either theme.

On Paper White, the source's resting primary and destructive button labels have approximately 3.86:1 and 3.24:1 contrast. In generated screens, darken the light-mode button fills as needed to give normal-sized labels at least 4.5:1 contrast in each enabled state. [WCAG minimum contrast](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)

### Component Prompts

- Create a Logseq journal workspace. Put a sticky utility bar above a pale left navigation rail and a centered, left-aligned writing column. Start with a 36px date title, then show nested notes, a checked task, a page reference, and one selected block in soft blue.
- Create the Logseq command-search dialog over an open dark journal. Use a large search field, grouped pages and blocks with small type icons, quiet breadcrumb text, a tinted keyboard-highlighted result, and a shortcut footer. Use the deep blue-green theme and pale teal links.
- Create a Logseq page showing editable properties and linked references beside a main outline. Keep the property keys and values on a compact two-column grid. Use understated separators and keep the selected, focused, and editing states visually distinct.

### Incremental Iteration

Start with the rail, header, and document proportions. Add a real nested outline with a page title and smaller block headings, then match the text wrapping, indentation, and bullet alignment. Add hover, keyboard focus, selection, and editing states before adapting the workspace to an overlay rail on a narrow screen. Reapply the semantic colors in dark mode and check the visibility of text, dividers, and navigation highlights against the darker surfaces.
