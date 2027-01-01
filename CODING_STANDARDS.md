# Capso review checklist

## Ownership and lifetimes

- Keep reusable behavior in the appropriate Swift package. The App layer owns presentation, window lifecycles and product integration. Review the package graph before adding an edge.
- Use Swift 6 actor isolation. Keep AppKit calls on the main actor. Carry immutable, sendable snapshots across suspension points. Check the active session before delivering a result.
- On close or cancellation, detach monitors and observers, end timers, release callbacks and stop pending work. Apply equivalent protections to keyboard, menu and mouse actions.

## User actions and data

- Respect the event's target, active editor, confirmation sheet and countdown. Test auto-repeat and focus changes between press and release.
- Preserve the operation, format, destination and source material when retrying an export. Recheck identity before replacing or deleting files. Validate user-selected inputs and preserve the order of open requests.
- Keep clipboard changes tied to the user's action. Respect offline mode and configured sharing destinations. Use the [editable OCR decision](docs/adr/0001-unified-editable-ocr-window.md) for recognition changes.

## UI and verification

- Measure wrapped text at the available width. Keep floating panels on the intended screen and use stable coordinates during drags. Exercise long labels, display edges and scale changes.
- Localize interface strings, preserve typed placeholders and plural rules, and display user content verbatim. Report errors with their original error type or actual status.
- Exercise the production event path. Wait for observable state with a deadline. Preserve the first failure when diagnosing order-dependent tests. Follow the [verification guide](docs/agents/build-and-test.md).
