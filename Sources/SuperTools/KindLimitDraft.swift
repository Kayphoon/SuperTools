import Foundation
import SuperClipboard

/// An unconfirmed edit never becomes part of NativeSettings.
struct KindLimitDraft {
    let isEnabled: Bool
    let text: String

    private var count: Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ClipboardKindLimit.range.contains(value) else { return nil }
        return value
    }

    static func opening(_ text: String, saved: ClipboardKindLimit, existing: Int) -> Self {
        let proposed = Self(isEnabled: true, text: text).count ?? saved.recentCount
        return Self(isEnabled: true, text: String(max(proposed, existing)))
    }

    var confirmedLimit: ClipboardKindLimit? {
        guard isEnabled, let count else { return nil }
        return ClipboardKindLimit(isEnabled: true, count: count)
    }
}
