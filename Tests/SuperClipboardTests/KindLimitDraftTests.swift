import Testing
import SuperClipboard
@testable import SuperTools

struct KindLimitDraftTests {
    @Test func openingProtectsCurrentCountAndKeepsLargerEdits() {
        let saved = ClipboardKindLimit()
        #expect(KindLimitDraft.opening("200", saved: saved, existing: 800).text == "800")
        #expect(KindLimitDraft.opening("1000", saved: saved, existing: 800).text == "1000")
        #expect(KindLimitDraft.opening("", saved: saved, existing: 800).text == "800")
        #expect(KindLimitDraft.opening("1", saved: saved, existing: 5000).text == "5000")
        #expect(!saved.isEnabled)
    }

    @Test func onlyValidEnabledDraftsCanBeConfirmed() {
        #expect(KindLimitDraft(isEnabled: false, text: "1000").confirmedLimit == nil)
        for raw in ["", "abc", "-1", "0", "5001", "99999999999999999999"] {
            #expect(KindLimitDraft(isEnabled: true, text: raw).confirmedLimit == nil)
        }
        for count in [1, 200, 1000, 5000] {
            let draft = KindLimitDraft(isEnabled: true, text: " \(count) ")
            #expect(draft.confirmedLimit == ClipboardKindLimit(isEnabled: true, count: count))
        }
    }
}
