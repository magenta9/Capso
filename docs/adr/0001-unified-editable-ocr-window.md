# Review recognized text in one editable window

**Status** Accepted

Area recognition and recognition of an existing capture share an OCR session. Open the review window immediately so the user can see progress, compare the source image with recognized text, correct mistakes and retry on failure. Copy writes the reviewed text when requested.

Keep the session bound to the original capture. A late recognition result cannot replace edits or populate a different window. Apply line-break and link-detection preferences consistently. Preserve the clipboard on recognition, cancellation and failure.

When integrating upstream changes, exercise the area and existing-image entry points, edits, explicit copy, cancellation and retry. Check the OCR coordinator, window and recognition package together.
