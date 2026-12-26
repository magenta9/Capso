enum SettingsItem: CaseIterable {
    case interfaceLanguage, launchAtLogin, showMenuBarIcon, menuBarLeftClickAction, menuBarRightClickAction
    case menuBarItems, automationURLsEnabled, supportedURLs, playShutterSound, offlineMode
    case offlineRelaunch, checkAutomatically, updateFrequency, installAutomatically, checkForUpdates
    case diagnosticLoggingEnabled, diagnosticLogs, crashReports, version, reportBug, requestFeature
    case sourceCode, followOnX
    case refreshPermissions
    case quickScreenshot, screenshotShowPreview, openEditorAfterCapture, screenshotAutoCopy
    case screenshotClipboardContent, screenshotClipboardFormat, screenshotAutoSave, screenshotOutputFormat
    case screenshotOutputQualityPercent, screenshotFilename, openedImageSaveBehavior, screenshotShowsCursor
    case dimScreenWhileSelecting, selectionSnapping, captureWindowShadow, showMagnifier
    case screenshotTimestampEnabled, screenshotTimestampPosition, screenshotTimestampFormat
    case screenshotTimestampColorHex, screenshotTimestampFontSize, toolbarTools, autoBeautifyScreenshots
    case selfTimerDurationSeconds, selfTimerPlayTickSound, capturePresetsEnabled, addCapturePreset
    case showCursor, highlightClicks, showKeyPressesWhileRecording, recordingFPS, showCountdown
    case hideDesktopIconsWhileRecording, recordingCompletion, recordingAutoCopy, rememberLastRecordingArea
    case cameraPiPFadeOnHover, cameraPiPClickThrough, recordingFormat, exportQuality, recordingVideoCodec
    case quickAccessPosition, quickAccessCardSize, quickAccessFollowsPointer, quickAccessSwipeGestures
    case quickAccessAutoClose, quickAccessAutoCloseInterval, quickAccessCloseAfterDrag, exportLocation
    case screenshotMonthlyFolders
    case ocrKeepLineBreaks, ocrDetectLinks, translationTargetLanguage, translationProvider
    case translationAPIKey, translationProviderEndpoint, translationProviderModel, testProviderConnection
    case translationAutoCopy, translationShowOriginal, translationAutoDismiss
    case useTwoShortcuts, squareCenterLockShortcut

    var entry: SettingsSearch.Entry {
        switch self {
        case .interfaceLanguage:
            .init(.item(self), .general, "Language", "Interface Language",
                  keywords: ["System Default", "UI language", "locale", "界面语言", "介面語言"])
        case .launchAtLogin:
            .init(.item(self), .general, "Startup", "Launch at Login", "Start Capso when you log in",
                  keywords: ["login item", "autostart"])
        case .showMenuBarIcon:
            .init(.item(self), .general, "Startup", "Show Menu Bar Icon",
                  "Hide for a minimalist menu bar — shortcuts still work",
                  keywords: ["menu bar", "menubar", "状态栏", "選單列"])
        case .menuBarLeftClickAction:
            .init(.item(self), .general, "Menu Bar Icon Click", "Left Click",
                  "What a click on the menu bar icon does")
        case .menuBarRightClickAction:
            .init(.item(self), .general, "Menu Bar Icon Click", "Right Click",
                  "Also applies to Control-click. Option-click always shows the menu.")
        case .menuBarItems:
            .init(.item(self), .general, "Menu Bar Icon Click", "Menu Bar Items",
                  keywords: ["Customize…", "reorder", "menubar"])
        case .automationURLsEnabled:
            .init(.item(self), .general, "Automation", "Automation URLs",
                  "Allow Alfred, Raycast, Shortcuts, and other apps to trigger captures")
        case .supportedURLs:
            .init(.item(self), .general, "Automation", "Supported URLs",
                  "View all commands for Raycast, Alfred, and Shortcuts",
                  keywords: ["View Commands…", "URL Scheme"])
        case .playShutterSound:
            .init(.item(self), .general, "Sound", "Shutter Sound", "Play sound after capture",
                  keywords: ["camera sound"])
        case .offlineMode:
            .init(.item(self), .general, "Privacy", "Offline Mode",
                  "Disable update checks and online translation", keywords: ["network"])
        case .offlineRelaunch:
            .init(.item(self), .general, "Privacy", "Relaunch", "Restart Capso for this change to take effect",
                  keywords: ["Offline Mode"])
        case .checkAutomatically:
            .init(.item(self), .general, "Updates", "Automatically Check for Updates",
                  "Look for new versions in the background")
        case .updateFrequency:
            .init(.item(self), .general, "Updates", "Check Frequency", keywords: ["Daily", "Weekly", "Monthly"])
        case .installAutomatically:
            .init(.item(self), .general, "Updates", "Automatically Install Updates",
                  "Install updates in the background when available")
        case .checkForUpdates:
            .init(.item(self), .general, "Updates", "Check for Updates", "Look for a new version now")
        case .diagnosticLoggingEnabled:
            .init(.item(self), .general, "Diagnostics", "Diagnostic Logging",
                  "Write local troubleshooting logs when enabled")
        case .diagnosticLogs:
            .init(.item(self), .general, "Diagnostics", "Diagnostic Logs", "Open Capso's local log folder",
                  keywords: ["Open"])
        case .crashReports:
            .init(.item(self), .general, "Diagnostics", "Crash Reports", "Open macOS DiagnosticReports",
                  keywords: ["Open"])
        case .version:
            .init(.item(self), .general, "About", "Version")
        case .reportBug:
            .init(.item(self), .general, "About", "Report a Bug", "Found something broken?")
        case .requestFeature:
            .init(.item(self), .general, "About", "Request a Feature", "Have an idea?")
        case .sourceCode:
            .init(.item(self), .general, "About", "Source Code", "View on GitHub")
        case .followOnX:
            .init(.item(self), .general, "About", "Follow on X", "Updates from @lzhgus")
        case .refreshPermissions:
            .init(.item(self), .permissions, "Privacy & Security", "Refresh")
        case .quickScreenshot:
            .init(.item(self), .screenshots, "Smart Screenshot", "Quick Screenshot",
                  "Copy immediately after selecting. Hold ⌘ when releasing the mouse to show the toolbar instead.",
                  keywords: ["Smart Screenshot", "quick capture", "快速截图"])
        case .screenshotShowPreview:
            .init(.item(self), .screenshots, "After Capture", "Show Preview",
                  "Display thumbnail with quick actions")
        case .openEditorAfterCapture:
            .init(.item(self), .screenshots, "After Capture", "Open Editor After Capture",
                  "Copy or save from the editor instead of the preview")
        case .screenshotAutoCopy:
            .init(.item(self), .screenshots, "After Capture", "Copy to Clipboard", "Copy screenshot immediately")
        case .screenshotClipboardContent:
            .init(.item(self), .screenshots, "After Capture", "Clipboard Content", keywords: ["Image", "File Path"])
        case .screenshotClipboardFormat:
            .init(.item(self), .screenshots, "After Capture", "Clipboard Format",
                  "Used whenever a screenshot is copied", keywords: ["PNG", "JPEG", "TIFF"])
        case .screenshotAutoSave:
            .init(.item(self), .screenshots, "After Capture", "Auto Save", "Save to file automatically")
        case .screenshotOutputFormat:
            .init(.item(self), .screenshots, "Format & Naming", "Screenshot Format",
                  "HEIC produces the smallest files; PNG is lossless",
                  keywords: ["PNG", "JPEG", "export", "file type"])
        case .screenshotOutputQualityPercent:
            .init(.item(self), .screenshots, "Format & Naming", "Screenshot Quality",
                  keywords: ["JPEG", "HEIC", "compression", "export"])
        case .screenshotFilename:
            .init(.item(self), .screenshots, "Format & Naming", "Screenshot Filename",
                  "Extension is added automatically. Click a token to insert it.",
                  keywords: ["filename template", "Filename Tokens", "Preview", "Reset to the default filename template"])
        case .openedImageSaveBehavior:
            .init(.item(self), .screenshots, "Opened Images", "When Saving an Opened Image",
                  "Applies to images opened from Finder or the Open Image panel",
                  keywords: ["Ask Every Time", "Overwrite Original", "Save New Copy"])
        case .screenshotShowsCursor:
            .init(.item(self), .screenshots, "Capture", "Show Cursor", "Include the mouse pointer in screenshots")
        case .dimScreenWhileSelecting:
            .init(.item(self), .screenshots, "Capture", "Dim Screen While Selecting")
        case .selectionSnapping:
            .init(.item(self), .screenshots, "Capture", "Selection Snapping",
                  "Smart Screenshot only. Hold Option (⌥) while dragging to pause snapping.",
                  keywords: ["Screen & Windows", "Screen, Windows & Content", "snap", "智能吸附", "吸附", "對齊"])
        case .captureWindowShadow:
            .init(.item(self), .screenshots, "Capture", "Capture Window Shadow",
                  "Include shadow in window captures")
        case .showMagnifier:
            .init(.item(self), .screenshots, "Capture", "Show Magnifier",
                  "Show pixel magnifier and color value while selecting")
        case .screenshotTimestampEnabled:
            .init(.item(self), .screenshots, "Timestamp", "Add Timestamp", "Draw the capture time onto screenshots")
        case .screenshotTimestampPosition:
            .init(.item(self), .screenshots, "Timestamp", "Position")
        case .screenshotTimestampFormat:
            .init(.item(self), .screenshots, "Timestamp", "Format")
        case .screenshotTimestampColorHex:
            .init(.item(self), .screenshots, "Timestamp", "Color")
        case .screenshotTimestampFontSize:
            .init(.item(self), .screenshots, "Timestamp", "Font Size")
        case .toolbarTools:
            .init(.item(self), .screenshots, "Annotate Window Toolbar", "Toolbar Tools",
                  "Reorder or hide tools shown in the editor toolbar",
                  keywords: ["Customize…", "reorder", "hidden tools", "annotation"])
        case .autoBeautifyScreenshots:
            .init(.item(self), .screenshots, "Beautify", "Beautify Every Screenshot",
                  "Uses the background, padding, corners and shadow last set in the editor's Beautify panel")
        case .selfTimerDurationSeconds:
            .init(.item(self), .screenshots, "Self-Timer", "Default Duration", "Delay before the screenshot fires",
                  keywords: ["Useful for capturing menus, hover states, and other UI that disappears the moment you move the mouse."])
        case .selfTimerPlayTickSound:
            .init(.item(self), .screenshots, "Self-Timer", "Tick Sound",
                  "Play a sound on each second of the countdown")
        case .capturePresetsEnabled:
            .init(.item(self), .screenshots, "Capture Presets", "Capture Presets",
                  "Constrain area capture to preset aspect ratios or fixed sizes")
        case .addCapturePreset:
            .init(.item(self), .screenshots, "Capture Presets", "Add Custom Preset",
                  keywords: ["Aspect Ratio", "Fixed Size"])
        case .showCursor:
            .init(.item(self), .recording, "Cursor", "Show Cursor")
        case .highlightClicks:
            .init(.item(self), .recording, "Cursor", "Highlight Clicks", "Radial pulse on mouse click")
        case .showKeyPressesWhileRecording:
            .init(.item(self), .recording, "Cursor", "Show Key Presses",
                  "KeyCastr-style overlay of keys while recording. Requires Input Monitoring. Off by default.",
                  keywords: ["keyboard overlay", "keystrokes"])
        case .recordingFPS:
            .init(.item(self), .recording, "Behavior", "Frame Rate",
                  "60 fps looks smoother but makes larger files. Doesn't apply to GIFs.",
                  keywords: ["30 fps", "60 fps"])
        case .showCountdown:
            .init(.item(self), .recording, "Behavior", "Show Countdown", "3-second countdown before recording")
        case .hideDesktopIconsWhileRecording:
            .init(.item(self), .recording, "Behavior", "Hide Desktop Icons",
                  "Cover desktop icons with the wallpaper while recording")
        case .recordingCompletion:
            .init(.item(self), .recording, "Behavior", "After Recording", keywords: ["Show Preview", "Save Directly"])
        case .recordingAutoCopy:
            .init(.item(self), .recording, "Behavior", "Copy to Clipboard",
                  "Copy the finished recording as an MP4 or GIF file")
        case .rememberLastRecordingArea:
            .init(.item(self), .recording, "Behavior", "Remember Last Recording Area")
        case .cameraPiPFadeOnHover:
            .init(.item(self), .recording, "Camera PiP", "Fade on Hover",
                  "Solid until you hover — then nearly transparent so you can see behind it. Stays solid in fullscreen. Recorded output matches what you see.")
        case .cameraPiPClickThrough:
            .init(.item(self), .recording, "Camera PiP", "Click Through PiP",
                  "While the pointer is over the small camera view, clicks pass through to whatever is behind it. Independent of Fade on Hover. Never applies in fullscreen.")
        case .recordingFormat:
            .init(.item(self), .recording, "Format & Quality", "Default Recording Format",
                  "The toolbar remembers your last choice for each format.", keywords: ["MP4", "GIF"])
        case .exportQuality:
            .init(.item(self), .recording, "Format & Quality", "Export Quality",
                  "Sets the initial recording size. The recording toolbar remembers later choices.",
                  keywords: ["Maximum", "Social", "Web"])
        case .recordingVideoCodec:
            .init(.item(self), .recording, "Format & Quality", "Video Codec",
                  "HEVC creates smaller files; H.264 is most compatible")
        case .quickAccessPosition:
            .init(.item(self), .delivery, "Quick Access", "Preview Position",
                  "Applies to screenshot and recording previews",
                  keywords: ["↙ Bottom Left", "◎ Center", "↘ Bottom Right"])
        case .quickAccessCardSize:
            .init(.item(self), .delivery, "Quick Access", "Card size", keywords: ["Small", "Default"])
        case .quickAccessFollowsPointer:
            .init(.item(self), .delivery, "Quick Access", "Follow Pointer Across Displays")
        case .quickAccessSwipeGestures:
            .init(.item(self), .delivery, "Quick Access", "Swipe Gestures",
                  "Swipe a preview toward the screen edge to close it, or down to tuck it away")
        case .quickAccessAutoClose:
            .init(.item(self), .delivery, "Quick Access", "Auto-Close Preview", "Unsaved recordings stay open")
        case .quickAccessAutoCloseInterval:
            .init(.item(self), .delivery, "Quick Access", "Close After", keywords: ["5s", "10s", "15s", "30s"])
        case .quickAccessCloseAfterDrag:
            .init(.item(self), .delivery, "Quick Access", "Close After Dragging",
                  "Close the preview once it's dropped into another app")
        case .exportLocation:
            .init(.item(self), .delivery, "Save Location", "Export To",
                  keywords: ["Choose…", "folder", "save path"])
        case .screenshotMonthlyFolders:
            .init(.item(self), .delivery, "Save Location", "Monthly Screenshot Folders",
                  "Save screenshots into yyyy-MM subfolders")
        case .ocrKeepLineBreaks:
            .init(.item(self), .ocr, "Text Recognition", "Keep Line Breaks", "Preserve original line structure",
                  keywords: ["OCR"])
        case .ocrDetectLinks:
            .init(.item(self), .ocr, "Text Recognition", "Detect Links",
                  "Show links from text and QR codes below the editor", keywords: ["OCR", "QR code"])
        case .translationTargetLanguage:
            .init(.item(self), .ocr, "Translation", "Target Language", "Language to translate text into")
        case .translationProvider:
            .init(.item(self), .ocr, "Translation", "Provider")
        case .translationAPIKey:
            .init(.item(self), .ocr, "Translation", "API Key", "Stored in Keychain")
        case .translationProviderEndpoint:
            .init(.item(self), .ocr, "Translation", "Endpoint", "Leave empty to use the provider default")
        case .translationProviderModel:
            .init(.item(self), .ocr, "Translation", "Model", "Leave empty to use the provider default")
        case .testProviderConnection:
            .init(.item(self), .ocr, "Translation", "Connection", "Verify the current provider settings",
                  keywords: ["Test Connection"])
        case .translationAutoCopy:
            .init(.item(self), .ocr, "Translation", "Auto-Copy Translation",
                  "Copy result to clipboard automatically")
        case .translationShowOriginal:
            .init(.item(self), .ocr, "Translation", "Show Original Text",
                  "Display source text alongside translation")
        case .translationAutoDismiss:
            .init(.item(self), .ocr, "Translation", "Auto-Dismiss", "When to close the translation panel",
                  keywords: ["Manual", "Click outside", "After delay"])
        case .useTwoShortcuts:
            .init(.item(self), .shortcuts, "Capture Shortcuts", "Use Two Shortcuts…")
        case .squareCenterLockShortcut:
            .init(.item(self), .shortcuts, "Contextual Shortcuts", "Center 1:1 from click", "Selection",
                  keywords: ["Hold Shift for 1:1, then this extra key to grow from the click as the center. Shift cannot be changed."])
        }
    }
}
