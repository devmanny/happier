import Foundation

/// The text field a keyboard types in, as its document (`UITextDocumentProxy`) tells it.
public enum KeyboardField {
    private static let identifier = NSSelectorFromString("documentIdentifier")

    /// Which field it is; nil when the document doesn't say. UIKit declares that it always does, and
    /// iPadOS answers nothing while the field is let go of (Happier opening beside it): read as
    /// declared, that empty answer closes the keyboard, so it's asked for as what it is.
    public static func identifier(of document: any NSObjectProtocol) -> UUID? {
        guard document.responds(to: identifier) else { return nil }
        return document.perform(identifier)?.takeUnretainedValue() as? UUID
    }
}
