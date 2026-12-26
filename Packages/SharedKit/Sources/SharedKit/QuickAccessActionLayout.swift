public enum QuickAccessActionKind: String, CaseIterable, Sendable {
    case drag
    case copy
    case save
    case annotate
    case ocr
    case translate
    case pin
}

public enum QuickAccessActionLayout {
    public static let visibleActions: [QuickAccessActionKind] = [.annotate, .copy, .save, .drag, .pin]

    public static let overflowActions: [QuickAccessActionKind] = [.ocr, .translate]
}
