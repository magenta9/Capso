# Capso native interface comparisons

[Before · 65b03bb](https://github.com/magenta9/Capso/commit/65b03bba3b575446cce19adb4bf712e30838649f) and [after · f990106](https://github.com/magenta9/Capso/commit/f990106040f58722cb93793ae1fc33769c3575a5) use matching native macOS views at 2× with synthetic text and images. The compact card expands to fit the added recovery row. The comparison frames identify the controls that changed. The original captures have no markup.

The desktop was inactive, so some system controls appear dimmed. The translation pin comparison uses a purple accent in the test process. Cloud Share uses simulated connection results and an example domain. The snapshots contain no credentials or live uploads.

## OCR Window at minimum size

![OCR Window at minimum size before and after. 1   The raised editor keeps the image, transcript, web link and Copy action visible at 600 × 400 pt.](compare/minimum.png)

[Before](before/minimum.png) · [After](after/minimum.png)

## Translate Text

![Translate Text before and after. 1   The original text uses the same rounded sheet and 24 pt line height as the OCR transcript.](compare/translation-input.png)

[Before](before/translation-input.png) · [After](after/translation-input.png)

## Translation result

![Translation result before and after. 1   Close moves to the upper right.     2   Retry and Open Settings stay below the error.](compare/translation-failed.png)

[Before](before/translation-failed.png) · [After](after/translation-failed.png)

## Pinned translation

![Pinned translation before and after. 1   With a purple accent, the filled pin now stays system blue and sits on the left.](compare/translation-pin.png)

[Before](before/translation-pin.png) · [After](after/translation-pin.png)

## Capture toolbar

![Capture toolbar before and after. 1   Copy uses two overlapping pages. The checkmark signals completion.](compare/toolbar.png)

[Before](before/toolbar.png) · [After](after/toolbar.png)

## Pinned screenshot

![Pinned screenshot before and after. 1   Lock moves left and turns blue when locked.     2   Close moves right.](compare/pin.png)

[Before](before/pin.png) · [After](after/pin.png)

## Screenshot preview

![Screenshot preview before and after. 1   The footer names Save As and gives Retry a blue button.](compare/quick-default.png)

[Before](before/quick-default.png) · [After](after/quick-default.png)

## Compact screenshot preview

![Compact screenshot preview before and after. 1   The path scrolls.     2   The card grows to fit recovery actions.](compare/quick-long-small.png)

[Before](before/quick-long-small.png) · [After](after/quick-long-small.png)

## Recording preview

![Recording preview before and after. 1   A recording uses the same Save As, Retry and Back actions as a screenshot.](compare/recording.png)

[Before](before/recording.png) · [After](after/recording.png)

## Cloud Share setup  ·  Failed connection test

![Cloud Share setup  ·  Failed connection test before and after. 1   Re-test is blue after failure.     2   The warning matches other recoverable errors.     3   Close uses the shared control.](compare/cloud-failure.png)

[Before](before/cloud-failure.png) · [After](after/cloud-failure.png)

## Cloud Share setup  ·  Successful connection test

![Cloud Share setup  ·  Successful connection test before and after. 1   Re-test stays neutral at the same size.     2   Save uses the tray icon.](compare/cloud-success.png)

[Before](before/cloud-success.png) · [After](after/cloud-success.png)

## OCR Window at minimum size  ·  Dark appearance

![OCR Window at minimum size  ·  Dark appearance before and after. 1   The raised editor keeps the image, transcript, web link and Copy action visible at 600 × 400 pt.](compare/minimum-dark.png)

[Before](before/minimum-dark.png) · [After](after/minimum-dark.png)

## Translate Text  ·  Dark appearance

![Translate Text  ·  Dark appearance before and after. 1   The original text uses the same rounded sheet and 24 pt line height as the OCR transcript.](compare/translation-input-dark.png)

[Before](before/translation-input-dark.png) · [After](after/translation-input-dark.png)

## Additional states

The upload examples isolate the message on a solid thumbnail. Only the error reason scrolls. The translation example isolates the middle of the panel.

- [Complete OCR result with one link for both the printed URL and QR code](after/ready.png)
- [OCR with a long error at 600 × 400 pt](after/minimum-error.png)
- [Translation error content with a long path and separate recovery buttons](after/translation-long.png)
- [Short upload message on a standard card](after/upload-short.png)
- [Scrollable path and fixed upload actions](after/upload-long.png)
- [Twenty short lines within a standard preview](after/upload-multiline.png)
- [Twenty short lines below a compact thumbnail](after/small-upload-multiline.png)
