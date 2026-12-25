# Capso Coding Standards (Review Checklist)

Read during diff and PR review. Mechanical checks (12-locale `.xcstrings` completeness, format specifier parity, `CGEventTap` timeout recovery, new `NSPanel` `NSHostingView` sizing) are enforced deterministically by `.github/scripts/check_guardrails.py`. Apply every rule below to modified paths.

## 1. Destructive Lifecycle & Immutable Async Snapshots

- **Verify file identity before deleting a temporary source.** Before removing an unexported recording on window close, verify both file identity and exported content version — a matching path alone can point to a truncated file or another editor's overwrite.
- **Freeze an immutable snapshot before crossing an `await`.** Async exports, OCR-to-translation handoffs, and recording stop deliveries capture the project state, active endpoint/provider configuration, cursor strategy, and source display ID up front so concurrent edits, settings changes, or new selections cannot mutate an in-flight job or corrupt its saved state.
- **Preserve the failed action kind on retry.** Retrying a failed Save As re-uses the Save As path/panel rather than silently falling back to the default save directory.
- **Audit every sibling action against in-flight async flags.** When guarding `isUploading`, `isExporting`, or `isTransformingImage`, check cancel, discard, close, auto-close, and background reanalysis entry points alongside the primary trigger button.

## 2. Session-Scoped Callbacks & Input Priority

- **Bind async completions and global shortcuts to a session token.** Guard queued capture/scroll completions and registered shortcut handlers against the active session identity so cancelling and starting a replacement session cannot leak stale callbacks or close the new session.
- **Suppress held-key repeats across state transitions.** When a capture/overlay control consumes a key (`Return`, `Enter`, `Escape`) that transitions phase, track consumed keys until `keyUp` so held repeats (`isARepeat`) do not bleed into the foreground app.
- **Prioritize active countdowns and confirmation sheets on `Escape`.** Pressing `Escape` cancels an active countdown or dismisses an open confirmation sheet before exiting secondary overlay modes (teleprompter editing, PiP presentation).
- **Validate coupled numeric drafts and state-diff writes.** Clamp external numeric text drafts to finite bounds before `Int` conversion, constrain aspect-locked axes jointly while preserving the edited axis on commit, and confirm every state variable compared in a `changed` diff is written back before triggering side effects.

## 3. Localization & User-Content Boundaries

- **Keep user content and external diagnostics verbatim.** Custom preset names, custom HTML template IDs/parameters, and provider error bodies (including `%`, `%@`, newlines) bypass localization and format-string interpolation; match built-in presets/templates by explicit identity rather than display name.
- **Report real status codes only.** Preserve provider error text and surface an HTTP status code only when the response actually supplied one.
- **Protect imported-video parity.** Recording-only wording (`recordingText`), duration/time-formatting and coordinate semantics, close-confirmation/temp-file deletion safety, source-file overwrite guards, and imported transport picker widths (`EditorPlaybackControls.LayoutMetrics.forMode(ownsSourceFile:)`) stay gated behind `project.ownsSourceFile`. Narrowly enumerated exceptions unified across both recordings and imported videos: locked `.darkAqua` Dark Studio chrome, the `<= 294 pt` 5-lane timeline height/spacing budget (`preferredHeight = 136`, `verticalPadding = 0`, `timelineStackSpacing = 6`, `playbackControlsHeight = 30`, `timelineVerticalPadding = 8`), unconditional Reduce Motion parity (`!reduceMotion`), `⌘S` = Save Project, and the compact `.topTrailing` export completion banner hiding `Reveal in Finder` on clipboard exports.

## 4. Floating Panel Layout & Stable Drag Coordinates

- **Measure wrapped localized text at an explicit width before pinning panel bounds.** Floating panels hosting multi-line localized text compute height at their constrained width before setting frame size so long locales (`fr`, `de`, `ru`, `pt-BR`) never clip action rows.
- **Track drags in a stable coordinate space.** When a dragged view dynamically resizes or repositions during interaction (e.g., localized labels on timeline chips), compute drag deltas in an ancestor/global coordinate space rather than the moving view's local space.
- **Gate resting card visibility on real window/pointer focus.** Non-key floating cards must not rely solely on SwiftUI `@FocusState` to swap resting metadata (status, duration, size) for hover/action bars.
- **Break panel callback retain cycles on teardown.** Panel and window closures that reference the panel or its coordinator capture `[weak self, weak panel]` and clear callbacks in `close()`.

## 5. Refactor Test Fidelity & External File Opens

- **Preserve live-path regression coverage when removing test-only APIs.** Before deleting a legacy or test-only entry point, verify its tests are not the sole coverage for still-live production behavior (background pruning, pause/resume telemetry wiring, event filtering, live audio mix ramps). Migrate async tests to deterministic completion hooks rather than fixed wall-clock sleeps.
- **Assert errors by type or localized description rather than English literals.** Verify thrown errors against enum cases, error codes, or underlying `error.localizedDescription` values so tests stay locale-independent on non-English macOS hosts.
- **Validate external file opens asynchronously and preserve request batches.** When handling Finder/Dock/OpenPanel URLs, match formats by `UTType` conformance (aligned with `Info.plist`), reject directories and broken symlinks, verify media readability and tracks before presenting an editor window, and keep separate cold-launch open events in distinct batches rather than flattening them.
