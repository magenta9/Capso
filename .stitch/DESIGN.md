---
name: Capso
colors:
  primary: '#007aff'
  on-primary: '#ffffff'
  background: '#f6f6f6'
  on-background: '#1f1f1f'
  surface: '#ffffff'
  on-surface: '#000000'
  surface-container: '#f1f1f1'
  surface-container-high: '#dddddd'
  ocr-paper-base: '#edeff2'
  ocr-paper-ink: '#1c1c1e'
  ocr-paper-dark: '#333538'
  ocr-paper-base-dark: '#26272a'
  on-surface-variant: '#494949'
  secondary: '#727272'
  outline: '#d8d8d8'
  outline-variant: '#e6e6e6'
  tertiary: '#b1b1b1'
  inverse-surface: '#1f1f1f'
  inverse-on-surface: '#ffffff'
  inverse-primary: '#0a84ff'
  capture-material: '#181c24'
  studio-chrome: '#26272b'
  start-capture: '#30d158'
  warning: '#ff9400'
  warning-on-light: '#c76600'
  panel-close-ink: '#363c44'
  error: '#ff3b30'
  annotation-yellow: '#ffcc00'
  annotation-green: '#33c759'
  annotation-purple: '#b052de'
  settings-surface: '#eef1f6'
  record-action: '#c92633'
  record-status: '#ff7373'
  marker: '#ffd60a'
  video-preview: '#1f1f1f'
  video-timeline: '#2c2e33'
  on-video-muted: '#b3b4bb'
  waveform: '#53dbff'
  trim: '#ff9f0a'
  subtitle-guide: '#00d6ff'
typography:
  toolbar-action:
    fontFamily: SF Pro
    fontSize: 12px
    fontWeight: '600'
    lineHeight: 16px
  tool-value:
    fontFamily: SF Mono
    fontSize: 11px
    fontWeight: '500'
    lineHeight: 14px
  shortcut:
    fontFamily: SF Mono
    fontSize: 9px
    fontWeight: '700'
    lineHeight: 14px
  countdown:
    fontFamily: SF Pro Rounded
    fontSize: 40px
    fontWeight: '600'
    lineHeight: 48px
  empty-title:
    fontFamily: SF Pro
    fontSize: 26px
    fontWeight: '700'
    lineHeight: 32px
  window-title:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '700'
    lineHeight: 16px
  transcript:
    fontFamily: SF Pro
    fontSize: 14px
    fontWeight: '400'
    lineHeight: 24px
  body:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '400'
    lineHeight: 16px
  button:
    fontFamily: SF Pro
    fontSize: 13px
    fontWeight: '500'
    lineHeight: 16px
  callout:
    fontFamily: SF Pro
    fontSize: 12px
    fontWeight: '400'
    lineHeight: 15px
  caption:
    fontFamily: SF Pro
    fontSize: 10px
    fontWeight: '400'
    lineHeight: 13px
  settings-title:
    fontFamily: SF Pro
    fontSize: 20px
    fontWeight: '700'
    lineHeight: 24px
  settings-group:
    fontFamily: SF Pro
    fontSize: 11px
    fontWeight: '600'
    lineHeight: 14px
  settings-detail:
    fontFamily: SF Pro
    fontSize: 11px
    fontWeight: '400'
    lineHeight: 14px
  setup-title:
    fontFamily: SF Pro
    fontSize: 22px
    fontWeight: '700'
    lineHeight: 26px
  script:
    fontFamily: SF Pro
    fontSize: 23px
    fontWeight: '400'
    lineHeight: 29px
  record-time:
    fontFamily: SF Mono
    fontSize: 13px
    fontWeight: '600'
    lineHeight: 16px
  key-display:
    fontFamily: SF Pro
    fontSize: 28px
    fontWeight: '600'
    lineHeight: 34px
  inspector-label:
    fontFamily: SF Pro
    fontSize: 12.5px
    fontWeight: '400'
    lineHeight: 16px
  inspector-tab:
    fontFamily: SF Pro
    fontSize: 9.5px
    fontWeight: '500'
    lineHeight: 12px
  track-label:
    fontFamily: SF Pro Rounded
    fontSize: 9.5px
    fontWeight: '600'
    lineHeight: 12px
  translation:
    fontFamily: SF Pro
    fontSize: 15px
    fontWeight: '500'
    lineHeight: 20px
rounded:
  sm: 3px
  DEFAULT: 6px
  md: 8px
  lg: 13px
  xl: 16px
  result: 14px
  ocr-paper: 12px
  close-control: 12px
  pinned-control: 16px
  options: 11px
  timer: 18px
  full: 9999px
  provider: 10px
  wizard-action: 7px
  key-display: 12px
  track: 4px
spacing:
  unit: 4px
  xs: 4px
  sm: 8px
  md: 12px
  lg: 16px
  xl: 24px
  paper-inset-x: 18px
  paper-inset-y: 17px
---

# Capso design system

## 1. Visual Theme & Atmosphere

### Boundary 2 — Three-Tier Material Architecture (Locked)

Capso enforces a strict **three-tier material architecture** (Boundary 2: *Dark Media Overlays + Unified Dark Studio + Adaptive Text & Settings*) so capture, preview, editing, and pinning never bounce `Dark → White → Dark`, while sustained reading and system preferences stay native and adaptive:

1. **Always Dark Translucent HUD Glass (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` specular rim + `#0A84FF`)**: C1 Smart Screenshot Stage, C2 Smart Recording Cockpit & **Recording Preview Card**, C5 **Quick Access Card** (`288 × 200` / `180 × 101` / Counter Pill / `DeliveryFailureBar` / `⋯` menu) AND **Floating Pin** (both unpinned and pinned circular chrome unified to dark glass `ctrl-dark`). Zero `Dark → White → Dark` material bounce across capture-to-edit-to-pin workflows.
2. **Unified Locked `.darkAqua` Dark Studio Ramp (shared by C3 Image/Subtitle Studio & C4 Video Recording Editor)**:
   - Canvas / Preview surround: `#1F1F1F` (unifying C4 preview surround with C3).
   - Topbar / Titlebar / Inspector chrome: **flat `#26272B`** (zero gradient inspector in C4).
   - C4 5-lane Timeline surface: `#2C2E33` (1 subtle step up from `#26272B` for track legibility).
   - Hairline dividers: `rgba(255,255,255,0.09)`.
   - Inspector section anatomy: **uppercase kicker OUTSIDE/ABOVE grouped `8 px` cards** in BOTH C3 and C4.
   - Secondary inspector segmented controls use **macOS-native neutral elevated thumbs (`rgba(255,255,255,0.20)`)**, reserving `#0A84FF` strictly for top-level mode switchers, toggles, sliders, and primary CTAs (`Save` / `Save PNG` / `Copy`).
3. **Adaptive Light/Dark Text & System Utilities**:
   - C5 `OCR Window` (`900 × 550`) & `TranslationPanel` (`420 px`) remain **Adaptive Light/Dark** (`#FFFFFF` on `#EDEFF2` light, `#333538` on `#26272A` dark) for sustained reading comfort and direct `Translate Text…` / pinned reference workflows, with tightened Light-Mode edge separation (`1 px solid rgba(24,34,48,0.16)` + elevated shadow) on `TranslationPanel`.
   - C6 `Settings` & `Cloud Share` remain **Adaptive Light/Dark**, using standard adaptive `#007AFF` (Light) / `#0A84FF` (Dark) with all retired Cloud gradient tokens removed.

Capso is organized around **six spatial product container rows** in the canvas index (plus Row 0 for `DESIGN.md` and the flat, single-level 11-item default menu bar with optional user-enabled `OCR / Scroll / Self-Timer` and documented contextual items, zero submenus):

1. **Smart Screenshot Stage (`Still | Scroll | Subtitles`)**: One selection box stays in place as the user switches modes. A B1 leading-anchored single-row `44 px` Always Dark HUD Glass dock (`rgba(24,28,36,0.90)`, `0.5 px rgba(255,255,255,0.20)` rim) sits below its leading edge using the measured localized width of the three-mode well (`142–244 pt`, never hardcoded `166 px`). In `.staging` / `.ready`, both Scroll and Subtitles show green `#30D158` `Start Capture`; when `.capturing` begins, a locked status pill clamped to the 3-mode rail width replaces the switcher with `0 pt` drift. Scroll and Subtitles share a Stitched Preview placed right-preferred → left → auto-collapse.
2. **Smart Recording Cockpit & Minimal PiP**: **Two-Panel Docked Architecture** on Always Dark HUD Glass pairing a compact (`≤ 560 px` setup / `≤ 400 px` active) display-aware, notch-safe `RecordingCockpitPanel` (`canBecomeKey = false` once active, pre-registered with ScreenCaptureKit exclusion before stream start) with a flush-docked detachable `TeleprompterWindow` child panel, a minimal floating `CameraPiPWindow` whose hover quick pill flips above the PiP near the bottom screen edge, an outside top-left selection dimension badge matching C1 (`26 px` height, `6 px` radius, `pt · px`), and an Always Dark HUD Glass **Recording Preview Card**.
3. **Image & Subtitle Studio**: Unified locked `.darkAqua` Dark Studio ramp (`#1F1F1F` canvas surround, flat `#26272B` topbar & `286 px` inspector, `rgba(255,255,255,0.09)` hairlines, uppercase kickers outside/above `8 px` cards, neutral elevated segmented thumbs `rgba(255,255,255,0.20)`) with a single-row `48 px` zero-scroll topbar holding the inline 8-slot tool group (explicitly no `44 px` left vertical tool rail) and a collapsible `286 px` right-hand inspector (`⌘I`) for `Annotate | Crop | Beautify`, alongside an independent `SubtitleCaptureWindow` sharing the same Dark Studio ramp (not a 4th tab inside Image Studio).
4. **Video Recording Editor**: Dedicated locked `.darkAqua` editor sharing the exact Dark Studio ramp (`#1F1F1F` preview surround, flat `#26272B` titlebar & persistent `310 px` single-source inspector with zero gradient, `#2C2E33` `ownsSourceFile`-independent `<= 294 px` 5-lane timeline with cross-lane `#FFD60A` playhead, `rgba(255,255,255,0.09)` hairlines, uppercase kickers outside/above `8 px` cards, neutral elevated segmented thumbs), a non-blocking timeline-anchored `Smart Cut…` popover (Locked Decision `2B`), consistent `⌘S` = Save Project, and honest transport-exclusive export.
5. **Post-Capture: Quick Access, Floating Pin, OCR & Translation**: Always Dark HUD Glass `Quick Access` cards (`rgba(24,28,36,0.90)`) with `DeliveryFailureBar` and edge-aware trackpad swipe gestures (Locked Decision `1A`: `80 pt` drag or qualifying velocity flick toward anchored edge — either horizontal direction when centered — to dismiss, plus downward swipe to collapse stack; failed/uploading cards locked against eviction and swipe dismissal), unpinned/pinned `FloatingScreenshotWindow` (unified dark glass `ctrl-dark` circular chrome with `Pin` beside `Lock` in top-left `32 px` chrome), adaptive Light/Dark dual-pane OCR Window, and the adaptive Light/Dark `420 px` `.floating` `TranslationPanel` (reused by `Translate Text…` without a capture box, with tightened Light-Mode edge separation `1 px solid rgba(24,34,48,0.16)`).
6. **Settings (7-Tab), Adaptive Cloud Share (3-Step) & 3-Tier Feedback**: Vertically resizable `720 × 560` adaptive Light/Dark translucent Settings with seven sidebar destinations and flexible bounded sheets (`minHeight 480` safe), a strictly native Light/Dark adaptive `600 × 520 px` default (flexible `440–520 px` bounded height) three-step Cloud Share sheet using standard adaptive `#007AFF` / `#0A84FF`, and a strict Toast / Inline Recovery / Window-Attached Sheet feedback contract.

Redundant intermediate shells (the standalone inline editor, live fallback toolbar, bare preview window, pre-flight guide modals, and separate typed-translation dialog) are retired. The illustrated workshop, desktop, presenter, water, and sunset are sample content.

## 2. Color Palette & Roles

### Primary Foundation

| Role | Light appearance | Use |
| --- | --- | --- |
| Paper white | #FFFFFF | Title bar, editor and action labels |
| Preview gray | #F6F6F6 | Space around the capture |
| Material gray | #F1F1F1 | OCR progress, empty and failure panels |
| Paper surround | #EDEFF2 | Ready OCR pane and typed translation window |
| Editing surface | #FFFFFF | OCR transcript and original text for translation, 12 px corners |
| Dark paper | #333538 on #26272A | Editing surface and surround in dark mode |
| Chip gray | #DDDDDD | Link capsule |
| Fine gray | #D8D8D8 | Dividers in grouped controls |
| Pale gray | #E6E6E6 | Title bar edge and central divider |
| Dark Studio canvas & preview | #1F1F1F | Unified locked `.darkAqua` canvas & preview surround across C3 Image/Subtitle Studio and C4 Video Editor |
| Dark Studio chrome | #26272B | Flat topbar, titlebar, and inspector chrome in C3 and C4 (zero gradient inspector in C4) |
| Timeline charcoal | #2C2E33 | C4 5-lane playback and effect timeline surface (1 subtle step above `#26272B`) |
| Dark Studio hairline | rgba(255,255,255,0.09) | Unified structural dividers across C3 and C4 |
| Dark HUD glass | rgba(24,28,36,0.90) | Always-dark translucent HUD chrome (`#181C24` base) with `0.5 px rgba(255,255,255,0.20)` specular rim across C1, C2, and C5 media overlays |
| Settings material | #EEF1F6 | Light reference for adaptive Settings chrome |
| Muted silver | #B3B4BB | Supporting text on the dark inspector |

### Accent & Interactive

Enforce strict surface-scoped accent polarity across the entire app:

- **Light surfaces (`OCR`, `TranslationPanel`, `C6 Settings & Cloud Share` Light Mode)**: use `#007AFF` strictly for primary CTAs (`Copy`, `Retry`, `Re-test`, active toggles, and insertion point) and `#C76600` strictly for warning amber. Paint OCR region outlines in `#007AFF` at 55% opacity. Window buttons follow macOS close red `#FF5C60`, minimize yellow `#FAC800`, and zoom green `#35C759`.
- **Dark surfaces (ALL `C1–C4`, Always Dark HUD `Quick Access` / `Recording Preview` / `Floating Pin`, and Dark Mode `OCR` / `TranslationPanel` / `C6`)**: use `#0A84FF` strictly for top-level mode switchers, active toggles, sliders, selections, and primary CTAs (`Save`, `Save PNG`, `Copy`, `Retry`). Give a selected HUD tool 45% `#0A84FF` fill and 75% `#0A84FF` stroke. Secondary inspector segmented controls in C3 and C4 use **macOS-native neutral elevated thumbs (`rgba(255,255,255,0.20)`)** rather than blue fills.
- **Semantic warning, destructive & trim colors**: use start green `#30D158` for `Start Capture` with dark lettering. Use warning amber **`#FF9400`** on dark surfaces and **`#C76600`** on light surfaces for recoverable issues and discard warnings — **`#FF9F0A` is reserved exclusively for video trim handles and is never used for warnings or discard states**. Reserve red `#FF3B30` for destructive actions (`Discard`). Keep an icon or label beside each state.

The annotation palette follows the app's eight swatches in order. Use tomato red `#FF3B30`, orange `#FF9400`, yellow `#FFCC00`, leaf green `#33C759`, blue `#007AFF`, violet `#B052DE`, white `#FFFFFF`, and black `#000000`. A white ring marks the selected swatch. The color wheel opens the custom color, eyedropper, and hexadecimal controls.

Cloud Share uses strictly native Light/Dark adaptive macOS surfaces (`600 × 520 px` default, flexible `440–520 px` bounded height, with all retired dark wizard gradient tokens removed), using standard adaptive `#007AFF` (Light) / `#0A84FF` (Dark) for active step and action highlights. Recording starts and stops with cranberry `#C92633`. Coral `#FF7373` indicates an active recording. Use yellow `#FFD60A` for paused status, markers, and the video playhead, cyan `#53DBFF` for the waveform, and `#FF9F0A` exclusively for video trim handles. The subtitle strip guide uses bright cyan `#00D6FF`.

### Typography & Text Hierarchy

Use #1C1C1E for the ready transcript and its heading, #68686B for the counts and #33343A for links on #E3E3E5. Use near black #1F1F1F for the window title. In other states use charcoal #494949 for messages and #727272 for secondary text.

### Functional States

An eight-spoke gray progress indicator signals recognition. A soft gray #B1B1B1 viewfinder accompanies the empty state. An amber warning triangle and a short explanation identify recoverable failures. Retry is the sole action in the failed OCR pane. The native controls use the current macOS appearance and accent. These values describe the light reference.

Use a solid white edge for a still selection, blue dashes for long capture, and a cyan strip with two handles for subtitle adjustment. A visible outline, cursor or selection handle communicates each mode even when the capture beneath it has the same hue.

## 3. Typography Rules

### Hierarchy & Weights

Use the system sans serif, SF Pro on macOS, with Helvetica Neue and Arial as fallbacks. Its compact letter shapes keep the editor legible at 14 px. Use 13 px bold for both headings, 13 px medium for actions and 13 px regular for status copy. Reserve 26 px bold for the empty message.

### Spacing Principles

Set SF Pro Regular at 14 px with 24 px line height for both the OCR transcript and typed translation input. Set letter spacing to 0.005 em (0.07 px at 14 px). Use 12 px callouts for links and the shortcut. Use tabular digits at 11.5 px for the count and a 13 px semibold heading.

Use SF Mono for dimensions, zoom and color values. Set the magnifier readout at 10.5 px, its hint at 9.5 px, toolbar chips at 11 px and the live size at 12 px. Keep shortcut badges at 9 px bold. Display a 40 px semibold rounded numeral in the self-timer. Use 13 px medium for long capture actions and 12 px semibold for the selection's Copy button.

Use 20 px bold for a settings title. Group headings use 11 px semibold uppercase lettering with 0.8 px tracking. Pair 13 px labels with 11 px descriptions. Cloud Share steps use 22 px bold headings, with 24 px on the welcome page. The recording clock uses 13 px semibold SF Mono and the key overlay uses 28 px semibold SF Pro. The teleprompter illustration uses a 23 px script. Inspector controls use 12.5 px text with compact labels down to 9.5 px for tabs and segments.

## 4. Component Stylings

### 2-Tier macOS Control Geometry, Radii & Iconography

| Tier / Surface | Height | Corner Radius | Scope |
| --- | --- | --- | --- |
| Recovery (HUD cards) | `23 px` | `6 px` | `DeliveryFailureBar` (`Retry`, `Save As…`, `Back`) on dark HUD Quick Access & Recording Preview |
| Compact / Transport | `24 px` | `6 px` | C4 Video Editor transport `Copy` / `Save`, OCR & Translation `Retry`, compact Settings controls |
| Studio output | `28 px` | `6 px` | C3 Image & Subtitle Studio topbar outputs (`Copy`, `Pin`, `Upload ⌘U`, `Save`) |
| HUD primary / Cloud CTA | `30–32 px` | `6–8 px` (`7 px` Cloud) | C1/C2 HUD toolbar slots (`30–32 px`), Cloud Share `Re-test` / `Configure…` (`32 px`) |

- **Clean radius ramp**: `6 px` controls, `8 px` grouped inspector & form cards, `13–14 px` HUD docks, cards, and window shells, `999 px` Toast pill.
- **Uniform UI icon stroke**: `1.85 px` stroke weight across Capso's custom SVG and SF Symbol-matched toolbar/inspector icons.
- **Standardized `⌘U` discovery**: expose `⌘U` via tooltip and menu (`Upload to Cloud (⌘U)`) in dense icon slots (`C1` / `C2` / `C5`) — never overlay a floating superscript micro-badge on `30–32 px` icon slots; reserve inline `⌘U` keycaps exclusively for labeled Studio buttons (`C3`).

### Action icons

| Action | Symbol | Usage |
| --- | --- | --- |
| Copy | Two overlapping pages, doc.on.doc | Smart Screenshot, Image Studio, OCR, quick actions, translation, Copy All and editors |
| Done | Checkmark | Finish a capture, confirm an edit or complete a sheet |
| Save | Down arrow into a tray, square.and.arrow.down | Save the selection, media, project, PNG or configuration |

Keep the symbol stable through hover, selection and upload progress. Use 12–16 px symbols for compact actions. Pair a symbol with its label where there is room. Preserve standard text-only menu items, system dialogs and recovery actions. A checkmark can also acknowledge a completed operation. Keep the primary action specific to the task.

### Floating close controls

Put Close in the upper right of custom floating results, sheets and panels. Draw a 12 px cross centered on a 24 px circle. On Always Dark HUD Glass surfaces (Quick Access, Recording Preview, Floating Pin, and capture/recording overlays), use unified dark glass circular chrome (`ctrl-dark`: `rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim) with white glyphs; reserve `#363C44` on translucent white strictly for Light-Mode adaptive utilities. Keep the larger toolbar hit areas around the same circle. Preserve native window traffic lights and independent Cancel and Stop actions.

On a pinned or unpinned screenshot (`FloatingScreenshotWindow`), retain `32 px` circular `ctrl-dark` chrome and a `16 px` cross across both states so promoting an inspection window to a pin causes zero chrome polarity flash. Place `Pin` beside `Lock` in the top-left `32 px` chrome (so Unpin remains reachable even while locked) and `Close` on the top-right; support `Space` to close, expose `Lock / Unlock` in the context menu, and respect `75%` opacity when locked. Use `#0A84FF` for a filled pin or a closed lock. Keep the outline pin and the open lock neutral white on dark glass. Give Pin, Lock and Close the same hover background and keyboard focus ring. A closed lock stays `#0A84FF` on hover. A nested dismissal only clears its own message. Give the dismissal and the panel separate labels and non-overlapping targets.

### Errors and recovery

Use one amber warning triangle and a readable reason. Use **`#C76600`** on light surfaces (Light-Mode Settings / OCR / Translation) and **`#FF9400`** on dark surfaces (C1–C4, Dark HUD `Quick Access` / `Recording Preview`, Dark Mode utilities) — never `#FF9F0A` (reserved exclusively for video trim handles). Reserve red `#FF3B30` for destructive actions, recording indicators and critical states. Use one primary blue Retry action (`#0A84FF` on dark surfaces, `#007AFF` on light surfaces) with white type and `6 px` corners. Keep Open Settings, Save As…, Back and dismissal controls neutral. Give a failed connection test the same primary treatment for Re-test (`32 px`, `7 px` radius, `#007AFF` in Light Mode / `#0A84FF` in Dark Mode). Never add a retry action to a passive notification.

| Recovery action | Height | Corners | Spacing |
| --- | --- | --- | --- |
| Retry in OCR and translation | 24 px | 6 px | Keep the action row outside the scrolling text (`#007AFF` light / `#0A84FF` dark) |
| Retry on a screenshot or recording (`DeliveryFailureBar`) | 23 px | 6 px | 5 px between buttons (`#0A84FF` on Always Dark HUD Glass `rgba(24,28,36,0.90)`) |
| Retry in an upload message (`DeliveryFailureBar`) | 23 px | 6 px | 6 px between controls (`#0A84FF` on Always Dark HUD Glass `rgba(24,28,36,0.90)`) |
| Re-test in Cloud Share | 32 px | 7 px | 8 px vertical and 14 px horizontal padding (`#007AFF` light / `#0A84FF` dark) |

Keep Re-test the same size after success and failure. Use 12 px type with a 6 px gap between the icon and label. Use `#007AFF` (Light) / `#0A84FF` (Dark) after failure and a neutral fill after success.

**Unified `DeliveryFailureBar` (Save & Upload failures).** Save, copy, and upload failures on Quick Access and Recording Preview cards share one Always Dark HUD Glass (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim) wrapping `DeliveryFailureBar` (`#FF9400` amber warning triangle, bounded scrollable error reason, `23 px` `#0A84FF` Retry, and a wrapping action flow layout that isolates height growth per card in compact and verbose locales while pausing auto-dismiss, locking the card against both stack eviction and swipe dismissal, and leaving the preview’s upper-right Close button unobstructed).

- **Save failure:** On the regular `288 × 200 px` card (preserving its `268 × 142 px` thumbnail) or compact `180 × 101 px` card (preserving its compact preview while suppressing the hover action bar), group actions in canonical order **`[Save As…] [Retry] [Back]`** (`Save As…` omitted for copy-only failures), preserving font size while wrapping actions onto additional rows and growing card height naturally in verbose locales.
- **Upload failure:** On the regular `288 × 200 px` card, anchor the failure capsule `8 px` above the bottom of the `268 × 142 px` thumbnail; on the compact `180 × 101 px` card, suppress the hover action bar and show the bounded recovery bar below the compact preview. Both sizes pair a scrollable error reason with grouped **`[Retry]` + circular `Dismiss` (`×`, 24 px)** so they wrap cleanly together without obstructing Close.

**OCR and translation failures.** Break long paths within the error column. Scroll only the error text. Keep the source image visible at the 600 × 400 px OCR minimum. In a 420 × 240 px translation panel, keep Retry, Open Settings and the footer visible.

### Screenshot selection and magnifier

Smart Screenshot unifies area dragging, single-window snap, `⇧`-click multi-window selection, `F` fullscreen capture, and in-place mode switching (`Still | Scroll | Subtitles`) behind a single 38% exterior dim overlay. Keep the selected content clear, dim the outside, and place the dimension badge beside an inline active preset chip (`Freeform ▾` / `16:9 ▾`) that opens the shared grouped preset menu (`ASPECT RATIOS`, `FIXED SIZES`, `Manage Presets…`). Presets open via clicking that inline chip — never `R` (Rectangle) or `P` (Freehand/Highlighter) in Still. Label selection size in points (`pt`) and output size in pixels (`px`). Keyboard `Esc` and `Return` guards must honor active IME composition (`hasMarkedText()`) and foreground focus so uncommitted input is never cancelled or submitted prematurely. The menu bar is strictly **one level flat** (zero submenus): a compact **11-item default** across four balanced groups — `Capture` (`Smart Screenshot ⇧⌘4`, `Translate Text…`), `Record` (`Smart Recording ⇧⌘5`, `Toggle Camera Overlay`), `Open & Edit` (`Edit Clipboard Image`, `Open Image…`, `Open Video / Project…`, `Stitch Video Subtitles…`), and `Workspace` (`Hide Desktop Icons`, `Settings… ⌘,`, `Quit Capso ⌘Q`) — plus optional user-enabled commands (`OCR / Scroll / Self-Timer`) and documented contextual items (e.g., active recording or upload controls) configured in `Menu Bar Items`.

The magnifier uses 13 × 13 samples in 10 px cells with a black and white outline around the center. The panel has 7 px side insets, a coordinate row, a color swatch and the value. The third row shows the copy and format shortcuts while aiming. Omit that hint during a drag. Position the panel clear of the selection and dimension badge.

### Capture toolbar & unified right-hand dock

Use the **B1 leading-anchored dock** for all three modes. Place one `44 px` row `10 px` below the selection, aligned with its leading edge. Keep a `12 px` screen margin and flip above the selection when space below runs out. Use Always Dark HUD Glass (`rgba(24,28,36,0.90)`), `13 px` continuous corners, a `0.5 px` white specular rim at `20%` opacity (`rgba(255,255,255,0.20)`), and a soft drop shadow. Inset the row by `8 px` horizontally and `6 px` vertically.

Keep the leading slot fixed at the **measured localized width** of the three-mode switcher across all 12 locales (`142–244 pt`, never hardcoded `166 px`), and clamp `liveStatusPill` to that same 3-mode rail width so count and status updates maintain `0 pt` drift. Follow it with a `1 px` divider. Only the controls to the right change width, cross-gliding directionally inside the `44 px` bar while the leading mode well stays stationary at `0 pt` drift.

- During `.staging` / `.ready`, place `Still | Scroll | Subtitles` in a recessed `30 px` well with `8.5 px` corners, black at 28% opacity and a `0.5 px` white edge at 12%. Use `2 px` insets and gaps, `26 px` chips, `9 px` horizontal padding and `11.5 px` labels. The selected chip has `6.5 px` corners, a `#0A84FF` fill and semibold white text, sliding smoothly when switching modes. Both Scroll and Subtitles show the green `#30D158` `Start Capture` button (dark lettering) in `.staging` / `.ready` before live capture begins. Keep the subtitle band drag hint attached directly to the cyan `#00D6FF` band overlay rather than stacking extra lines inside the `44 px` dock.
- During `.capturing`, lock mode switching and replace the chips in place with `liveStatusPill` clamped to the 3-mode rail width: a centered `6 px` green `#30D158` dot, `Scrolling · N` or `Subtitles · N` in semibold tabular digits, and a closed lock. Keep the well and divider stationary at `0 pt` drift as the count changes.
- When confirming discard of unsaved Still annotations or stitched LongCapture frames (Scroll / Subtitles), keep the leading mode well anchored on the left and morph only the right action tray in place into a single-row confirmation (`Discard your edits? | Keep Editing | Discard`) using `#FF9400` warning amber (never `#FF9F0A`) and `#FF3B30` for destructive `Discard`. All `Esc` / `Return` shortcut handlers must honor active IME composition (`hasMarkedText()`) and foreground focus.

In **Still**, show eight `30 × 30 px` markup slots (`1.85 px` icon stroke) with a `5 px` lower-right triangle on grouped tools. Follow them with a divider, Undo and Redo, a divider, the OCR icon, `⋯` More and the Studio pill, then a divider and `Cancel | Pin · Upload · Save · Copy`. Separate Cancel from Pin with a rule and fill Copy with `#0A84FF`. Keep the `Upload` icon slot clean (discover `⌘U` via tooltip `Upload to Cloud (⌘U)` and menu rather than a floating superscript badge). More contains Translate, Self-Timer and Record Selection.

| Slot | Initial tool | Other tool |
| --- | --- | --- |
| 1 | Select | |
| 2 | Rectangle | Ellipse |
| 3 | Arrow | Line |
| 4 | Freehand | Highlighter |
| 5 | Pixelate | Spotlight |
| 6 | Loupe | |
| 7 | Counter | |
| 8 | Text | |

Switching to Scroll or Subtitles preserves the selection coordinates. If the user has unsaved annotations, ask for confirmation inline before switching. Both the HUD and full Studio share the same eight-slot order, `UnifiedColorControl` (with editable `#HEX` input), `UnifiedSizeControl`, and `Fill / Outline / Trace` text effects.

### Upload to Cloud

In Smart Screenshot (Still) and Image Studio, give Upload to Cloud its own slot between Pin and Save. Bind `⌘U` to that action. Standardize `⌘U` discovery across the app: expose `⌘U` via tooltip (`Upload to Cloud (⌘U)`) and menu in dense icon slots (`C1` / `C2` / `C5`) with zero superscript micro-badge clutter over the icon, and display an inline `⌘U` keycap only on labeled Studio buttons (`C3`). During an upload, replace the button with a small progress indicator in the same `32 × 32 px` selection slot or `28 px`-tall Studio slot and suspend the shortcut. Keep neighboring actions in place. Preserve the Smart Screenshot dock and Image Studio (`Annotate | Crop | Beautify`) layouts.

Show a green check and “Link copied to clipboard.” for 1.5 seconds on success. Keep newer edits open if the image changed during upload. Use a single `#FF9400` amber warning (dark HUD) or `#C76600` (light adaptive) for 4 seconds when setup is missing, Offline Mode is on or the quota has been reached. Preserve the image on failure.

### Contextual toolbar

Leave a 4 px gap between the main row and its 48 px options row. Use an 11 px corner radius and a 12 × 6 px pointer aimed at the selected slot. Move the pointer with the slot when either row approaches the edge of the display. Flip the options row when space is tight.

- Arrow and Line share three stroke patterns. Arrow has a separate menu for standard, filled, double and tapered heads. The full editor shows all four choices inline.
- Shape tools offer a filled or hollow option. Freehand and Highlighter share a slot. Use three thickness buttons followed by the current value.
- Pixelate, Blur and Solid share the redaction control. Expose block size for Pixelate and Blur, color for Solid, and Auto-Redact alongside the mode.
- Text shows size controls, a palette and Fill, Outline and Trace. Loupe offers 1.5×, 2×, 3× and 4×. Use 14 px swatches on the floating toolbar and 17 px in the editor.

### Timer, scrolling and subtitle capture

The self-timer floats in a 112 × 116 px panel with 18 px corners and a 74 px progress ring. Hover reveals the top-right `×` cancellation affordance (aligned with the recording countdown).

Scroll and Subtitles share a **Stitched Preview** placed with explicit priority: **right-preferred → left → auto-collapse** (`240–260 px` compact width; `296 px` in the 1440 × 900 desktop reference) so it never insets over scrollable capture content on 14" displays. Use `15 px` corners and `rgba(24,28,36,0.90)` material, aligning its top and bottom edges with the capture frame. Highlight the `photo.stack` toggle while the preview is visible. Place the output dimensions (`px`) above three equal footer actions, `Annotate | Copy | Save PNG`. When the preview is hidden or auto-collapsed, move those actions into More. Keep the blue `Done` button exclusively in the bottom dock.

- **Scroll** starts in `.staging` / `.ready` with green `#30D158` `Start Capture` beside the unlocked mode switcher. Once `.capturing`, the mode well locks to `Scrolling · N` and the right tray shows Cancel, Preview and Done. Scrolling the page adds frames automatically. Canceling with stitched frames mirrors Still's single-row in-place right-tray discard morph.
- **Subtitles** starts in `.staging` / `.ready` with green `#30D158` `Start Capture` beside the unlocked mode switcher (plus `Manual | Auto` and Subtitle Strip adjustment). Once `.capturing`, the mode well locks to `Subtitles · N` and the right tray shows Cancel, Preview with the strip count, `Manual | Auto`, Subtitle Strip (crop), `⋯` More, `+ Append Subtitle` and Done. In Auto, Pause or Resume replaces Append Subtitle. Use Subtitle Strip to adjust the cyan `#00D6FF` band (drag hint attached to the band, zero stacked lines in the `44 px` dock) and More to retake the first frame. The preview stacks strips beneath the first frame and provides Move Up, Move Down and Delete for the selected strip. Canceling with stitched strips mirrors Still's single-row in-place right-tray discard morph.

### Quick Access, floating screenshots and translation

**Screenshot History** uses the same dark HUD glass as Quick Access. Each display offers one **Recent Screenshots** pill with a count, plus **Back to Latest** on an older card. Keep the pills above the card when space allows and inside the thumbnail when the stack or screen edge would obscure them. The centered history panel presents a horizontal strip with a blue selection ring, capture-type filters, title, annotation status, capture time and a single **Reopen in Quick Access** action. Arrow keys move the selection, Return reopens it and Escape dismisses the panel. Double-click a history thumbnail to annotate. The Studio checkmark returns the result to its card without copying or saving again.

Quick Access uses an **Always Dark Translucent HUD Glass** (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim + `#0A84FF`) `288 × 200 px` card with `14 px` corners and a `268 × 142 px` draggable thumbnail (subtle drag grip on hover, retiring the redundant Drag icon button). The hover footer exposes six clean slots: `Annotate`, `Copy`, `Save` (primary `#0A84FF`), `Pin`, `Upload to Cloud` (tooltip/menu `⌘U`), and `⋯`. Both `⋯` and the right-click context menu are generated from one shared action model (`Save As… ⇧⌘S`, `Extract Text ⇧⌘O`, `Translate to <Lang> ⇧⌘T`, `Upload to Cloud`, `Show in Finder`) styled in matching dark HUD glass. Compact mode (`180 × 101 px`) and the collapsed Counter Pill also stay on Always Dark HUD Glass, fitting all six compact actions on a single bottom row clear of `Close`. **Trackpad Swipe Gestures (Locked Decision `1A`)** trigger dismissal on an **`80 pt` drag or qualifying velocity flick toward the anchored screen edge** (either horizontal direction when centered), plus a **downward swipe to collapse the stack** into the dark-glass Counter Pill. Save and upload failures share one Dark HUD Glass `DeliveryFailureBar` (`#FF9400` amber + `23 px` `#0A84FF` Retry) that isolates height growth per card, pauses auto-dismiss, and **locks failed or uploading cards against both stack eviction and swipe dismissal**.

Double-clicking a Quick Access thumbnail opens the unified `FloatingScreenshotWindow` (retiring the bare `Preview` window) in an **unpinned** inspection state with dark glass `ctrl-dark` hover controls (unfilled `Pin`, zoom badge, `FloatingCloseButton`) and a dark-glass bottom quick-action pill (`Annotate`, `OCR`, `Translate`, `Copy`, `Save`). Clicking `Pin` promotes the same window to a floating desktop pin whose top-left `32 px` dark glass `ctrl-dark` chrome places `Pin` beside `Lock` (so Unpin works even while locked) and `Close` on the top-right — unifying both unpinned and pinned circular chrome for zero `Dark → White → Dark` bounce — with `Space` to close, `Lock / Unlock` in the context menu, checked `Opacity` levels (`100% / 75% / 50% / 25%`) preserved across lock/unlock cycles, respected `75%` opacity when locked, and 8% hover click-through when locked.

The unified `420 px` **Adaptive Light/Dark** `TranslationPanel` (`#FFFFFF` on `#EDEFF2` light, `#333538` on `#26272A` dark) retires both `CaptureGuideWindow` and `TypedTranslationInputWindow`, handling `.compose`, `.streaming`, `.done`, and `.failed` / OCR-empty states in place without window teardown. In Light Mode, apply tightened edge separation (`1 px solid rgba(24,34,48,0.16)` + elevated shadow) so the floating utility panel separates cleanly over light app windows. When pinned, `TranslationPanel` floats at `.floating` window level (never `.screenSaver`). The header language-pair selector is available in `.compose` before submitting, opens a SwiftUI `.popover` anchored directly beneath the language button (with a clickable `Open Settings…` footer), and preserves Pin and window position when switching languages. Primary copy binds `⇧⌘C` so native `⌘C` stays free for partial text selection; header `Copy` and `⇧⌘C` stay disabled during `.loading`, `.streaming`, and `.failed`. Pressing `Esc` cancels an active stream without closing a pinned panel, and `TranslationFailureView` offers `Open in OCR` alongside `Retry` (`#007AFF` light / `#0A84FF` dark) and `Open Settings`.

### Annotation Studio, crop and beautify

The full Annotation Studio (Locked Decision `3B`) uses the **Unified Locked `.darkAqua` Dark Studio Ramp** shared with C4: `#1F1F1F` canvas surround, **flat `#26272B`** topbar and `286 px` right-hand inspector, `rgba(255,255,255,0.09)` hairline dividers, **uppercase section kickers OUTSIDE/ABOVE grouped `8 px` cards**, and **macOS-native neutral elevated thumbs (`rgba(255,255,255,0.20)`)** on secondary inspector segmented controls (reserving `#0A84FF` strictly for top-level mode switchers, toggles, sliders, and primary CTAs `Save` / `Save PNG` / `Copy`). Its **single-row `48 px` zero-scroll dark topbar** holds the eight-slot tool group inline (`Annotate | Crop | Beautify` | 8-slot grouped markup tools matching the capture HUD order | `⌘I` Inspector toggle + pinned `28 px` `Copy · Pin · Upload ⌘U · Save` outputs, with inline `⌘U` keycap permitted on labeled Studio buttons) — explicitly **no** `44 px` left vertical tool rail so narrow windows (`< 960 px`) and portrait captures retain full horizontal canvas width. Tool parameters, editable `#HEX` color input, style presets, `Crop` (aspect ratios including `Custom`, pixel dimensions, rotate/flip with annotation-guarded transforms, edge snapping, `W×H` output resize, revert), and `Beautify` (`Liquid Glass` and background styles, Dusk gradient, 6 aspect ratios, Auto Balance, padding, corners, shadow) all live cleanly in the collapsible `286 px` right-hand inspector. On narrow windows (`< 960 px`) or verbose locales, the `286 px` right-hand inspector auto-collapses (`⌘I`) and secondary tools fold into `⋯` More with explicit priority: core drawing tools (`Select`, `Rectangle / Ellipse`, `Arrow / Line`, `Freehand / Highlighter`, `Text`) stay visible first, while `Pixelate / Spotlight`, `Loupe`, and `Counter` fold progressively into `⋯` as width shrinks, and `Annotate | Crop | Beautify`, `⌘I`, and `Copy · Save` remain pinned — maximizing vertical and horizontal canvas space while matching the Recording Editor layout. Unsaved-change dismissal uses a non-modal window-attached confirmation sheet rather than an app-blocking modal alert.

**Subtitle Studio (`SubtitleCaptureWindow`)** stays an **independent window** sharing the `#1F1F1F` / flat `#26272B` Dark Studio ramp (`Frame Picker | Stitched Preview` topbar, `Manual | Auto`, `Set First Frame`, 2-step strip delete confirmation, and explicit `Annotate` handoff into Annotation Studio) — never folded as a 4th tab inside Image Studio.

### OCR Window buttons

The blue Copy button (`⌘↩`) sits beside a secondary `Translate` (`⌘T`) handoff button that sends the (possibly edited) transcript straight into `TranslationPanel` without clipboard round-trips. Retry is a 24 px tall blue button in the failed state. Disable Copy and Translate when the editor is empty. Keep the source image visible across `ready`, `recognizing`, `empty`, and `failed` states.

### OCR source image and Recognized Regions

Fit the complete image inside 16 px of padding. Give it a soft black shadow at 14% opacity with a 2 px downward offset and 4 px radius. Scale the region coordinates with the image. Draw unfilled 1 px outlines with 3 px corners. Keep the outlines passive and show them only once recognition returns regions.

### OCR links

The window has one task. When links exist, place a 38 px horizontal scrolling strip under the paper with 14 px side and 10 px bottom insets. Give capsules 8 px of separation and each icon a 6 px gap from its label. Limit the URL to 186 px and truncate in the middle. A printed link and matching QR code share one capsule with a QR symbol and an outward arrow.

### Shared editing surface

Use one white sheet with continuous 12 px corners on #EDEFF2 for the ready transcript and for the original text in typed translation. In OCR, leave 15 px on each side, 1 px below the header and 16 px above the links or footer. Keep the recognizing, empty and failed states on their original panel. Keep the interior neutral and plain. Use a fine 0.7 px outline in #2C3540 at 10% with a -0.3 px outline offset, #B9D8FF text selection highlight, and three light shadow layers, expressed as x offset, y offset, blur, spread and color.

| Layer | X | Y | Blur | Spread | Color |
| --- | --- | --- | --- | --- | --- |
| Contact | 0 | 1 | 2 | 0 | #19223418 |
| Near | 0 | 4 | 9 | -3 | #18293E21 |
| Diffuse | 0 | 11 | 24 | -9 | #2130482B |

On focus, preserve the three shadows and use a 1 px accent outline at 73% opacity. Add a 2 px outer ring in system blue at 12% and a blue glow at 25% with a 6 px downward offset, 20 px blur and −5 px spread.

The OCR and typed translation boards show the verified light appearance. In dark mode, use #EFEFF2 text on #333538 paper over #26272A. Adapt the accent, edge and shadows to the native macOS appearance.

Keep one selectable, editable plain-text area. Text starts 18 px from each side including native line-fragment padding, and 17 px vertically. For OCR at window widths up to 670 px, reduce the side margins to 12 px, the lower margin to 14 px and the horizontal text inset to 15 px. Long text scrolls inside the paper. The native OCR editor focuses at the end and updates the character count on each edit.

### OCR recognition and recovery

Center a 32 px spinner and one short label while reading. With zero results, center a viewfinder above the empty message. On failure, group the amber warning, message and blue Retry with 16 px gaps and 24 px margins. Let long error details scroll. Keep the left pane visible through all four states.

### Settings navigation, cards and forms

Capso Settings uses a vertically resizable `720 × 560` default window (`min 680 × 480`) on a translucent `#EEF1F6` sidebar material. Reserve `180 px` for the sidebar and preserve the **seven** cohesive destinations in exact order: `General`, `Permissions`, `Screenshots`, `Recording`, `Delivery & Cloud`, `Text & Translation`, and `Shortcuts`. Only the detail pane scrolls.

- **`General`** configures app behavior and `Menu Bar Items`, letting users enable optional menu bar commands (`OCR / Scroll / Self-Timer`) and documented contextual items alongside the compact 11-item flat default.
- **`Permissions`** displays all six real macOS privacy rows in canonical order (`Screen Recording`, `Accessibility`, `Microphone`, `Camera`, `Input Monitoring`, and `Speech Recognition` — not stale `Automation`) with **one** trailing action per row (`Open Settings` or `Request`), eliminating duplicate buttons.
- **`Screenshots`** absorbs Screenshot Format (`PNG | JPEG | HEIC`), Quality, Filename Template (with clickable `{date}` `{time}` `{app}` chips and live preview), and Opened Images behavior, and moves `Annotate Window Toolbar` behind a `Customize…` sheet matching `Menu Bar Items`.
- **`Recording`** absorbs Recording Export Quality and Video Codec (`H.264 | HEVC`).
- **`Delivery & Cloud`** combines Quick Access (Position, Card Size, Follow Pointer, Trackpad Swipe Gestures — `80 pt` drag or qualifying velocity flick toward anchored edge, or either horizontal direction when centered, to dismiss + downward swipe to collapse stack with active uploads/errors locked — Auto-Close), Save Location (Folder + Monthly Subfolders), and Cloud Share (inline connection test status replacing modal alerts + `Configure…`).

Secondary forms (`Menu Bar Items`, `Annotate Toolbar Customize…`, `Automation URLs`, `Add Custom Preset`, clickable `Filename Tokens`) live in focused sheets or popovers with **flexible bounded heights** (`minHeight 480` safe — never fixed `400 pt` heights that clip localized content).

### Cloud Share

The Cloud Share setup attaches a **strictly native light/dark adaptive 3-step sheet** (`600 × 520 px` default, flexible `440–520 px` bounded height with a scrolling body and pinned footer so it fits `min 680 × 480` Settings cleanly, with the retired dark wizard gradient removed) directly to `Delivery & Cloud` (`1. Provider → 2. Credentials & Test → 3. Done`). Step 2 combines provider-scoped Credentials, a collapsible `Need keys? Open Dashboard` helper, Public URL prefix with live link preview, and inline `Test Connection / Re-test` (`32 px` height, `#007AFF` on failure, neutral on success) on one screen so fixing an error requires zero back-and-forth navigation. Re-opening setup prefills existing non-secret values from Keychain. Step 3 (`Done`) pairs Swift's **`Test Capture`** action with neutral `32 px` **`Re-test`** and sample link copy inside the same flexible `600 × 440–520 px` attached sheet geometry.

### Smart Recording cockpit and camera

Smart Recording uses an **Always Dark Translucent HUD Glass** (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim + `#0A84FF`) **Two-Panel Docked Architecture** (never a single monolithic window) positioned top-center under the webcam so the bottom desktop stays clear:

- **`RecordingCockpitPanel`**: Compact (`≤ 560 px` setup / `≤ 400 px` active), display-aware and notch-safe floating panel (`canBecomeKey = false` once recording is active, pre-registered with ScreenCaptureKit exclusion before stream start).
  - **Pre-recording setup** exposes honest shipped controls: mode/dimension chip + `Last Area`, four source toggles, compact output summary with Resolution + `H.264 / HEVC` pickers (`Camera Only` enforces `MP4` and disables System Audio), and the cranberry `#C92633` Record button. The C2 area selection dimension badge sits **outside top-left** above the capture frame (matching C1 `26 px` height, `6 px` radius, `pt · px`, flipping inside only if clipped by the top cockpit).
  - **Active recording** holds Stop, pulsing coral `REC`, monospaced clock, Pause/Resume, inline yellow marker pill (`M2 · 00:16`), and truthful active audio recovery (`Ignore / Stop`, never a fake `"Unmute Mic"` button) when mic audio drops.
- **`TeleprompterWindow`**: Flush-docked, detachable child panel anchored directly beneath `RecordingCockpitPanel` so `NSTextView` key focus (edit mode) and independent opacity/auto-scroll controls work without blocking the cockpit and without warning banners shifting the blue reading guide line.
- **`CameraPiPWindow`**: Minimal floating camera PiP in circle, square, landscape, or portrait framing with a hover-reveal dark HUD quick pill (4 shapes + Mirror + `···`) that flips above the PiP when near the bottom screen edge, plus a full context menu including camera device switching.
- **Recording preview card** uses **Always Dark HUD Glass (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim + `#0A84FF`)** aligned with Quick Access (`288 × 200` and compact parity, Play, Edit, Copy, Save, Upload to Cloud with tooltip/menu `⌘U`, inline Discard with `#FF9400` warning / `#FF3B30` destructive button) and shows only honest actions for unsaved temporary clips (no `"Show in Finder"` until saved).

### Recording Editor

Open as a standard `NSWindow` using the **Unified Locked `.darkAqua` Dark Studio Ramp** shared with C3 at `1080 × 720` (`min 880 × 600`): `#1F1F1F` preview surround, **flat `#26272B`** titlebar and persistent `310 px` right-hand inspector (zero gradient inspector), `#2C2E33` `ownsSourceFile`-independent `<= 294 px` 5-lane timeline (`Cut / Speed / Freeze`, `Zoom & 3D`, `Blur & Spotlight`, `Subtitles`, `Motion & Stickers`) with a cross-lane `#FFD60A` playhead spanning all 5 tracks, `#FF9F0A` reserved exclusively for trim handles, `rgba(255,255,255,0.09)` hairline dividers, **uppercase kickers OUTSIDE/ABOVE grouped `8 px` cards**, **macOS-native neutral elevated thumbs (`rgba(255,255,255,0.20)`)** on secondary inspector segmented controls, full Reduce Motion parity, and consistent `⌘S` = Save Project in the window titlebar.

- **`Smart Cut…` (Locked Decision `2B`)** is a **non-blocking timeline-anchored popover** above the timeline header button (beside `Marker` and `Waveform`, replacing legacy one-click `Cut Silences`) so adjusting silence threshold (`−38 dB`) and minimum pause (`0.6 s`) highlights cut zones live on the waveform and allows direct waveform auditioning, with compact sizing at the `880 × 600` minimum window.
- **Single-source inspector tabs**: `Frame` keeps one `Aspect Ratio` and real backdrops including `Liquid Glass` (zero duplicate Export section); `Effects` keeps one `Cursor Size` slider (transport bar owns the canonical `Add` menu); `Audio` renders only `Track Mix` (`0–200%`), `Voice Ducking`, and `Loudness`; `Subtitles` renders only the canonical transcription/bilingual/SRT/style/cues panel; `Motion` lists built-in and custom HTML templates.
- **Honest transport-exclusive export**: The transport bar exclusively owns `Estimated Size`, `MP4 / GIF / M4A`, `Codec`, honest `Quality` presets (`Maximum / Social / Web` — no unshipped GIF FPS or M4A ALAC promises), and standardized `24 px` `[Copy] [Save]` (`#0A84FF` primary). During export, only the 24%-dimmed preview shows progress (`Exporting MP4 · 64%` + `Cancel`) while the transport bar stays cleanly disabled without a second progress bar; completion appears as a non-blocking top-right banner (`Reveal in Finder` + `Dismiss` for file exports; `Reveal in Finder` is hidden when exported to clipboard, leaving `Dismiss` only).

### Notifications and 3-tier recovery

Capso enforces a strict 3-tier feedback contract:

1. **Tier 1 — Passive Toast (`ToastPresenter.shared`)**: Single app-wide presenter (`bottom: 50 px`, `999 px` pill, `1.5 s` default, Reduce Motion & VoiceOver aware). Uses **Always Dark HUD Glass** (`rgba(24,28,36,0.90)` + `0.5 px rgba(255,255,255,0.20)` rim, `#FF9400` amber, `#0A84FF` info) when triggered from C1–C5 overlays, and adaptive light/dark glass (`#C76600` amber, `#007AFF` info in Light Mode) in C6 Settings & Cloud Share (never low-contrast system yellow).
2. **Tier 2 — Inline Recovery (`InlineRecoveryView` / `DeliveryFailureBar`)**: Persistent in-context amber warning, scrollable error reason, primary Retry (`#0A84FF` on Dark HUD Glass `DeliveryFailureBar` at `23 px` height for Quick Access & Recording Preview; `#007AFF` on Light-Mode Settings / OCR / Translation `InlineRecoveryView` at `24 px` or Cloud Share `32 px` `Re-test`), and neutral secondary actions (`Open Settings`, `Open in OCR`, `Save As…`).
3. **Tier 3 — Confirmation Sheets & System Alerts**: Document-scoped confirmations (`Discard Edits`, `Save Opened Image`, `Save Recording`) attach via `beginSheetModal(for:)` to their owning window; standalone `NSAlert` is reserved for windowless system prompts (Automation URL consent, Input Monitoring / Camera permissions).

### Wave 1 planned Swift additions & deltas

The boards and system spec above include five deliberate Wave 1 Swift additions/deltas tracked ahead of implementation:

- **`Threshold dB` slider in `Smart Cut`**: adds a live silence-threshold dB slider inside the non-blocking timeline-anchored `Smart Cut…` popover alongside minimum pause duration.
- **`Upload ⌘U` in `Subtitle Studio`**: adds `Upload to Cloud` (`⌘U`) parity inside `SubtitleCaptureWindow`.
- **Quick Access failed-card swipe lock**: extends eviction locking so failed and uploading Quick Access cards also block edge-swipe dismissal.
- **`TranslationPanel` `.floating` window level**: lowers pinned `TranslationPanel` from `.screenSaver` to `.floating`.
- **Disabled streaming `⇧⌘C`**: keeps both header `Copy` and `⇧⌘C` disabled while `TranslationPanel` is in `.loading`, `.streaming`, or `.failed` states.

## 5. Layout Principles

### Grid & Structure

Open the OCR Window at 900 × 550 logical pixels. A 32 px title bar spans two equal panes separated by a 1 px rule. In the ready state use a 42 px header that can grow, the flexible paper editor, an optional link strip and a 50 px footer. Whitespace separates these rows. Keep all actions outside the scrolling editor.

Keep the settings sidebar fixed and scroll long detail panes. In the Recording Editor let the preview absorb changes in window size while the inspector and transport maintain their dimensions. Use the same time scale on all five tracks. Keep sheet footers visible while the content scrolls.

### Whitespace Strategy

In the OCR Window use 16 px horizontal and 12 px vertical header insets. Give the footer 12 px on every side and leave 10 px between the keyboard hint and Copy. In a toolbar, use narrow gaps within each tool family and a single divider between families.

### Alignment & Visual Balance

Center the capture, align the transcript to the leading edge and align the action group to the trailing edge. Keep the header title and counts on opposite sides. Allow a second line with a 3 px gap when the labels need more room.

### Responsive Behavior & Touch

Keep both OCR panes at the 600 × 400 minimum. The native window can grow with the available display. Controls target desktop pointers and keyboards. Both the capture HUD and Annotation Studio follow the B1 single-row zero-scroll contract: the anchored leading mode well and trailing output group stay visible while narrow widths (`< 840 px` for long capture, `< 960 px` for Studio) tighten spacing, collapse the Studio right-hand inspector, or fold secondary actions into `⋯` More rather than scrolling horizontally or stacking a second row.

## 6. Design System Notes for Stitch Generation

### Language to Use

Describe a native macOS capture utility. Preserve the area under review, place transient controls beside it and give each operation a clear primary action.

### Color References

Use paper white #FFFFFF over #EDEFF2 for multiline editing, material gray #F1F1F1 for controls and system blue #007AFF for the primary action.

### Component Prompts

- Keep the source centered. Place an editable transcript beside it, with a small character count above and Copy at the bottom right.
- Preserve the source image during recognition. Center the progress indicator and its caption in the right pane.
- Keep the window size fixed. Replace the transcript with an amber warning triangle, a short explanation and a blue Retry button.
- Place the selection toolbar outside a frozen screenshot. Activate the Arrow slot and attach its stroke and color controls below.
- Show the captured card in its hover state. Keep the image fixed and replace the caption with the action row.
- Open the editor with Beautify active in the right-hand `286 px` inspector. Keep the single-row top toolbar (`Annotate | Crop | Beautify`, eight-slot tool group, and pinned output actions) zero-scroll, folding secondary tools into `⋯` More on narrow windows.
- Show the Permissions pane with the six access rows. Give each row a readable state and direct action.
- Show Smart Recording with MP4 selected and the camera and microphone enabled. Keep the red recording button separate from the source selectors.
- Place a selected blur segment under the video playhead and show the matching adjustable region in the preview.
- Show a failed Cloud Share test with a specific reason and Re-test. Preserve the public URL and example link.

### Incremental Iteration

Compare the ready, recognizing, empty and failed states at the same dimensions. Check the minimum window next. Preserve the source image position and leave space for localized counts and longer recovery text. Check both the Smart Screenshot dock and Image Studio topbar when changing an action.

Verify keyboard focus, ongoing work, errors and completed operations in the same shell. Compare camera-only, GIF and MP4 toolbars. Check the long settings panes at the native size. Keep the available primary action legible in a narrowed inspector.

### Canvas index (grouped by 6 spatial product containers)

| Container Row | Spatial Container Group | Screens (42 total, left-to-right flow) |
| --- | --- | --- |
| **Row 0 · Entry & Tokens** (`y = 0`) | **Design System & Flat Menu Bar Entry** (1 screen + `DESIGN.md`) | `DESIGN.md`, `/capture/menu` |
| **Row 1 · Container 1** (`y = 1520`) | **Smart Screenshot Stage** *(B1 Single-Row 44 px Leading-Anchored Dock)* (6) | `/capture/selection`, `/capture/presets`, `/capture/timer`, `/capture/toolbar`, `/capture/scrolling`, `/capture/subtitles` |
| **Row 2 · Container 2** (`y = 2780`) | **Smart Recording Cockpit & Minimal PiP** *(Two-Panel Docked Cockpit + Minimal PiP)* (5) | `/recording/setup`, `/recording/countdown`, `/recording/active`, `/recording/preview`, `/recording/camera` |
| **Row 3 · Container 3** (`y = 4040`) | **Image & Subtitle Studio** *(Unified `#1F1F1F` Dark Studio + 286 px Inspector)* (4) | `/editor/annotate`, `/editor/crop`, `/editor/beautify`, `/capture/subtitle-editor` |
| **Row 4 · Container 4** (`y = 5300`) | **Video Recording Editor** *(310 px Single-Source Inspector + 294 px 5-Lane Timeline)* (7) | `/video/frame`, `/video/effects`, `/video/audio`, `/video/subtitles`, `/video/motion`, `/video/smart-cut`, `/video/export` |
| **Row 5 · Container 5** (`y = 6560`) | **Post-Capture: Quick Access, Floating Pin, OCR & Translation** (7) | `/results/quick-access`, `/results/gestures`, `/results/pin`, `/ocr/ready`, `/ocr/states`, `/translation/panel`, `/translation/states` |
| **Row 6 · Container 6** (`y = 7820`) | **Settings (7-Tab), Adaptive Cloud Share (3-Step) & 3-Tier Feedback** (12) | `/settings/general`, `/settings/permissions`, `/settings/screenshots`, `/settings/recording`, `/settings/delivery-cloud`, `/settings/text-translation`, `/settings/shortcuts`, `/settings/panels`, `/cloud/setup`, `/cloud/done`, `/feedback/status`, `/feedback/dialogs` |

The unified Capso Stitch canvas contains **42 active desktop boards** + **`DESIGN.md`** (43 nodes total, pruned from 77 legacy boards), arranged into Row 0 (`DESIGN.md` + `/capture/menu`) and **6 horizontal product container rows** from top (`y = 0`) to bottom (`y = 7820`). All 42 boards are self-contained desktop stages (`1440 × 900` / `1024` canvas height, or `1560 × 975` for all 7 high-density Video Editor boards) with pure inline CSS + SVG and zero external dependencies.
