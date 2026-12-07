import AppKit

/// Shared gray text link used by both roles' windows, e.g. "‹ Switch role".
///
/// A **clickable NSTextField (label)** rather than an NSButton: label text starts exactly at
/// `frame.x` with no button padding, so it **left-aligns pixel-perfectly** with the content below
/// (remote code / text field). Clicks fire via NSClickGestureRecognizer.
func makeLinkLabel(_ title: String, target: AnyObject, action: Selector) -> NSTextField {
    let l = NSTextField(labelWithString: title)
    l.font = .systemFont(ofSize: 12)
    l.textColor = .secondaryLabelColor
    l.alignment = .left
    l.addGestureRecognizer(NSClickGestureRecognizer(target: target, action: action))
    return l
}
