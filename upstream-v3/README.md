# Capso upstream sync · Native examples

These are unmodified PNGs from isolated app tests on macOS 26.5.1. The text, image content, and permission states are synthetic.

## Preferences

[Before](permissions-before.png) and [after](permissions-after.png) show the German permission rows at the same 443 pt content width, 2× scale and light appearance. SwiftUI drew the real card content without the surrounding window. The action labels now fit. The additional lines in the descriptions increase the card height by 70 pt. Separate input tests checked click targets.

## Annotations

[Option-drag](option-drag.png) shows the canvas after dragging the selected number 7 on a test grid. The original and its copy retain their number. The app test checked Undo and Redo separately.

## OCR and redaction

[Original](ocr-original.png) and [redacted result](ocr-redacted.png) show the 1200 × 12000 case. Five fictional email addresses were detected and masked. All 10,496 ink pixels for the addresses were covered in the decoded output. Surrounding text and all pixels outside the masks stayed identical. This example does not guarantee detection of every address on other images.
