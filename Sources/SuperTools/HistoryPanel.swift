import AppKit
import Carbon.HIToolbox
import ImageIO
import QuartzCore
import SuperCapture
import SuperClipboard

enum HistoryFilter: String, CaseIterable, Equatable {
    case all
    case image
    case text
    case link

    var title: String {
        switch self {
        case .all: return "全部"
        case .image: return "图片"
        case .text: return "文本"
        case .link: return "链接"
        }
    }

    func matches(_ entry: ClipboardEntry) -> Bool {
        switch self {
        case .all:
            return true
        case .image:
            return entry.kind == .image
        case .text:
            guard entry.kind == .text else { return false }
            return !EntryFormat.isLink(entry.text ?? "")
        case .link:
            guard entry.kind == .text else { return false }
            return EntryFormat.isLink(entry.text ?? "")
        }
    }
}

@MainActor
final class HistoryPanel: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum CopyDecision: Equatable {
        case copyOriginal(ClipboardEntry.Kind)
        case copyOCRText(String, degradedFromUncachedImage: Bool)
        /// The original is on disk but was never indexed (an image copied from
        /// another app, or a pass that was interrupted): recognise it now.
        case recognizeText
        case unavailable(String)
    }

    enum KeyCommand: Equatable {
        case copyPrimary
        case copyText
        case quickPick(Int)
        case delete
        /// Auto-repeat of a one-shot command: consumed without acting again.
        case ignoreRepeat
    }

    /// What decides whether a key press is a command or ordinary typing.
    struct KeyContext {
        var imageKey: ActionKey = .imageDefault
        var textKey: ActionKey = .textDefault
        var query = ""
        /// An input method is composing; every key belongs to it.
        var hasMarkedText = false
        var isEditingSearch = true
        /// The user moved the selection since last editing the search text.
        var hasNavigated = false
        /// A button holds keyboard focus (Full Keyboard Access).
        var isControlFocused = false
    }

    private static let quickKeyCodes: [UInt16] = [
        UInt16(kVK_ANSI_1), UInt16(kVK_ANSI_2), UInt16(kVK_ANSI_3),
        UInt16(kVK_ANSI_4), UInt16(kVK_ANSI_5), UInt16(kVK_ANSI_6),
        UInt16(kVK_ANSI_7), UInt16(kVK_ANSI_8), UInt16(kVK_ANSI_9)
    ]

    private let store: ClipboardStore
    private let rootSurface = PaperSurfaceView(fill: HistoryPalette.paper, border: nil, cornerRadius: 0)
    private let island: HistoryIslandView
    private let searchBar = PaperSurfaceView(fill: HistoryPalette.searchBar, border: nil, cornerRadius: 0)
    private let listPane = PaperSurfaceView(fill: HistoryPalette.listColumn, border: nil, cornerRadius: 0)
    private let search = NSTextField()
    private let filtersRow = NSStackView()
    private var barHeight: NSLayoutConstraint?
    /// The bar runs behind the notch: search stays left of it, filters right of it.
    private var searchBesideNotch: NSLayoutConstraint?
    private var searchBesideFilters: NSLayoutConstraint?
    /// Replaced in tests, which run on displays without a notch.
    var layoutForScreen: (NSScreen) -> HistoryIslandLayout = { HistoryIslandLayout.make(for: $0) }
    private var filterButtons: [HistoryFilter: FilterChipButton] = [:]
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let preview = HistoryPreviewView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private(set) var activeFilter: HistoryFilter = .all
    private(set) var rows: [ClipboardEntry] = []
    private var currentQuery = ""
    private var dismissGeneration = 0

    /// The app the user came from. Focus moves to this panel when it opens, so the
    /// target for an auto-paste (or for handing focus back) is remembered up front.
    private var previousApp: NSRunningApplication?

    /// Invoked after a row is copied when `pasteOnSelect` is on; the host owns the
    /// permission handling so this panel stays free of Accessibility concerns.
    var onAutoPaste: ((NSRunningApplication?) -> Void)?
    var pasteOnSelect = false {
        didSet { updatePreview() }
    }
    /// The capture confirm keys, shared so both places behave the same.
    var imageKey = ActionKey.imageDefault {
        didSet { updatePreview() }
    }
    var textKey = ActionKey.textDefault {
        didSet { updatePreview() }
    }
    /// Recognises an entry whose original is cached but has no indexed text.
    /// The host owns the OCR service; the panel copies the text once it arrives.
    var onRecognizeText: ((ClipboardEntry, @escaping @MainActor (Result<String, Error>) -> Void) -> Void)?
    private var recognizingID: String?
    private var hasNavigated = false {
        didSet { if hasNavigated != oldValue { updatePreview() } }
    }
    /// The panel stays key while it fades out; a second press must not act again.
    private var isDismissing = false
    var onError: ((Error) -> Void)?
    var onCopied: ((ClipboardEntry.Kind) -> Void)?
    /// Optional gentle status callback (e.g. when uncached image degrades to OCR text).
    var onNotice: ((String) -> Void)?

    private let monitor: PasteboardMonitor

    init(store: ClipboardStore, monitor: PasteboardMonitor) {
        self.monitor = monitor
        self.store = store
        let layout = HistoryIslandLayout.make(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            safeAreaTop: 0, auxiliaryLeft: nil, auxiliaryRight: nil
        )
        island = HistoryIslandView(content: rootSurface, layout: layout)
        let panel = HistoryWindow(
            contentRect: HistoryIslandView.windowFrame(for: layout),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "剪贴板历史"
        panel.isReleasedWhenClosed = false
        // Hiding on deactivation would skip the tuck-in when focus moves to another
        // app, which every paste does; `appDidResignActive` closes the panel instead.
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // The outline moves inside a fixed window, so the view draws its own shadow.
        panel.hasShadow = false
        panel.isMovable = false
        // Black in light mode too: it has to read as one piece with the notch.
        panel.appearance = NSAppearance(named: .darkAqua)
        // Above the menu bar, like `CopyNotice`.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: panel)

        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.onKeyDown = { [weak self] event in self?.handleKeyDown(event) ?? false }

        preview.onCopyPrimary = { [weak self] in self?.copySelected() }
        preview.onCopyTextOnly = { [weak self] in self?.copySelectedTextOnly() }
        preview.onDelete = { [weak self] in self?.deleteSelected() }

        buildLayout(in: rootSurface)
        panel.contentView = island
        island.onOutsideClick = { [weak self] in self?.dismiss() }
        apply(layout)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    required init?(coder: NSCoder) { nil }

    private func buildLayout(in content: NSView) {
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(searchBar)

        let icon = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        icon.contentTintColor = HistoryPalette.secondaryInk
        icon.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(icon)

        search.placeholderString = "搜索文本、链接或截图 OCR 文字"
        search.font = HistoryPalette.mono(13, weight: .regular)
        search.textColor = HistoryPalette.ink
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.usesSingleLineMode = true
        search.cell?.wraps = false
        search.cell?.isScrollable = true
        search.delegate = self
        search.setAccessibilityLabel("搜索剪贴板历史")
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(search)

        filtersRow.orientation = .horizontal
        filtersRow.alignment = .centerY
        filtersRow.spacing = 4
        filtersRow.translatesAutoresizingMaskIntoConstraints = false
        for filter in HistoryFilter.allCases {
            let chip = FilterChipButton(title: filter.title)
            chip.tag = HistoryFilter.allCases.firstIndex(of: filter) ?? 0
            chip.target = self
            chip.action = #selector(filterChipClicked(_:))
            chip.isSelectedChip = (filter == activeFilter)
            chip.setAccessibilityLabel("筛选\(filter.title)")
            filterButtons[filter] = chip
            filtersRow.addArrangedSubview(chip)
        }
        searchBar.addSubview(filtersRow)

        let topRule = HistoryPreviewView.separator(vertical: false)
        content.addSubview(topRule)

        listPane.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(listPane)

        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 16, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("entry"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 48
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.refusesFirstResponder = true
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(rowClicked)
        table.doubleAction = #selector(copySelected)
        scroll.documentView = table
        listPane.addSubview(scroll)

        let middleRule = HistoryPreviewView.separator(vertical: true)
        content.addSubview(middleRule)

        preview.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(preview)

        emptyLabel.font = HistoryPalette.mono(12, weight: .regular)
        emptyLabel.textColor = HistoryPalette.tertiaryInk
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        listPane.addSubview(emptyLabel)

        let listWidth = listPane.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.43)
        listWidth.priority = .defaultHigh

        let barHeight = searchBar.heightAnchor.constraint(equalToConstant: 44)
        self.barHeight = barHeight
        searchBesideNotch = search.trailingAnchor.constraint(equalTo: searchBar.centerXAnchor)
        searchBesideFilters = search.trailingAnchor.constraint(equalTo: filtersRow.leadingAnchor, constant: -10)

        NSLayoutConstraint.activate([
            searchBar.topAnchor.constraint(equalTo: content.topAnchor),
            searchBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            barHeight,

            icon.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),

            search.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            search.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),

            filtersRow.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor, constant: -14),
            filtersRow.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),

            topRule.topAnchor.constraint(equalTo: searchBar.bottomAnchor),
            topRule.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            listPane.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            listPane.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            listPane.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            listWidth,
            listPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 270),

            scroll.topAnchor.constraint(equalTo: listPane.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: listPane.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: listPane.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: listPane.bottomAnchor),

            middleRule.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            middleRule.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            middleRule.leadingAnchor.constraint(equalTo: listPane.trailingAnchor),

            preview.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: middleRule.trailingAnchor),
            preview.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: content.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: listPane.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: listPane.centerYAnchor)
        ])
    }

    func apply(_ layout: HistoryIslandLayout) {
        barHeight?.constant = layout.barHeight
        searchBesideFilters?.isActive = false
        searchBesideNotch?.isActive = false
        searchBesideNotch?.constant = -(layout.notchWidth / 2 + 10)
        (layout.hasNotch ? searchBesideNotch : searchBesideFilters)?.isActive = true
        window?.setFrame(HistoryIslandView.windowFrame(for: layout), display: false)
        island.apply(layout)
    }

    /// The search field and the filters, in the bar's coordinates.
    var barItemFrames: (search: CGRect, filters: CGRect) {
        rootSurface.layoutSubtreeIfNeeded()
        return (search.frame, filtersRow.frame)
    }

    func present() {
        dismissGeneration += 1
        // Reopened while still tucking in: focus has already gone back to the other app.
        let wasDismissing = isDismissing
        isDismissing = false
        recognizingID = nil
        hasNavigated = false
        search.stringValue = ""
        setFilter(.all)
        if !rows.isEmpty { select(0) }
        guard let panel = window as? NSPanel else {
            Diagnostics.log("history: present() without a window")
            return
        }
        Diagnostics.log("history: present() rows=\(rows.count) visible=\(panel.isVisible) active=\(NSApp.isActive)")
        if !panel.isVisible || wasDismissing { previousApp = NSWorkspace.shared.frontmostApplication }
        if let screen = Self.activeScreen { apply(layoutForScreen(screen)) }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion || !panel.isVisible { island.settle(open: reduceMotion) }
        panel.makeKeyAndOrderFront(nil)
        // Typing works from the first frame; nothing waits for the animation.
        panel.makeFirstResponder(search)
        if !reduceMotion { island.animate(open: true) }
        NSApp.activate(ignoringOtherApps: true)
        Diagnostics.log("history: after orderFront visible=\(panel.isVisible) key=\(panel.isKeyWindow) active=\(NSApp.isActive)")
    }

    /// Clicking another app already moved focus there, so only hide.
    func windowDidResignKey(_ notification: Notification) { dismiss(restoreFocus: false) }

    @objc private func appDidResignActive() { dismiss(restoreFocus: false) }

    func setFilter(_ filter: HistoryFilter) {
        activeFilter = filter
        for (kind, chip) in filterButtons {
            chip.isSelectedChip = (kind == filter)
        }
        reload()
    }

    @objc private func filterChipClicked(_ sender: NSButton) {
        let all = HistoryFilter.allCases
        guard all.indices.contains(sender.tag) else { return }
        setFilter(all[sender.tag])
        window?.makeFirstResponder(search)
    }

    func reload() {
        let previousIndex = table.selectedRow
        let selectedID = rows.indices.contains(previousIndex) ? rows[previousIndex].id : nil
        currentQuery = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        rows = Self.filterEntries(store.search(currentQuery), query: "", filter: activeFilter)
        table.reloadData()
        if let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            select(index)
        } else if !rows.isEmpty {
            let fallback = previousIndex >= 0 ? min(previousIndex, rows.count - 1) : 0
            select(fallback)
        }
        emptyLabel.isHidden = !rows.isEmpty
        if !currentQuery.isEmpty || activeFilter != .all {
            emptyLabel.stringValue = "无匹配记录"
        } else {
            emptyLabel.stringValue = "还没有剪贴板记录"
        }
        updatePreview()
    }

    // MARK: - Pure Testable Helpers

    static func filterEntries(_ entries: [ClipboardEntry], query: String, filter: HistoryFilter) -> [ClipboardEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            guard filter.matches(entry) else { return false }
            guard !trimmed.isEmpty else { return true }
            let hitText = entry.text?.range(of: trimmed, options: .caseInsensitive) != nil
            let hitOCR = entry.ocrText?.range(of: trimmed, options: .caseInsensitive) != nil
            return hitText || hitOCR
        }
    }

    static func copyAction(for entry: ClipboardEntry, preferTextOnly: Bool) -> CopyDecision {
        switch entry.kind {
        case .text:
            return .copyOriginal(.text)
        case .image:
            let ocr = entry.ocrText
            let hasOCR = !(ocr?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if preferTextOnly {
                if let ocr, hasOCR {
                    return .copyOCRText(ocr, degradedFromUncachedImage: false)
                }
                if entry.imageURL != nil { return .recognizeText }
                return .unavailable("这条图片没有可复制的识别文字")
            }
            if entry.imageURL != nil {
                return .copyOriginal(.image)
            }
            if let ocr, hasOCR {
                return .copyOCRText(ocr, degradedFromUncachedImage: true)
            }
            return .unavailable("未保存原图且暂无识别文字，可在设置中开启原图缓存")
        }
    }

    // MARK: - Keyboard

    /// Resolves a key press in the panel, or `nil` to let it type, edit the
    /// search text or reach the input method.
    static func keyCommand(for event: NSEvent, context: KeyContext) -> KeyCommand? {
        guard !context.hasMarkedText else { return nil }
        if let index = quickPickIndex(for: event) { return .quickPick(index) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(event.keyCode)
        switch code {
        case kVK_Delete, kVK_ForwardDelete:
            // Deleting is permanent, so it always takes Command and one press per
            // entry. Plain Backspace only ever edits the search text.
            guard modifiers == .command else { return nil }
            return event.isARepeat ? .ignoreRepeat : .delete
        case kVK_Escape, kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow:
            return nil
        case kVK_Space where modifiers.isEmpty && context.isControlFocused:
            return nil
        default:
            break
        }

        let isShiftReturn = (code == kVK_Return || code == kVK_ANSI_KeypadEnter) && modifiers == .shift
        let command: KeyCommand
        if context.textKey.matches(event) || isShiftReturn {
            command = .copyText
        } else if context.imageKey.matches(event) {
            command = .copyPrimary
        } else {
            return nil
        }
        if typesText(event), !confirmsWhileTyping(isSpace: code == kVK_Space, context: context) { return nil }
        return event.isARepeat ? .ignoreRepeat : command
    }

    /// A confirm key that also types a character yields to the search field while
    /// the user is typing. Space confirms on an empty field, where a leading space
    /// means nothing; any other character must still be able to start a search.
    static func confirmsWhileTyping(isSpace: Bool, context: KeyContext) -> Bool {
        !context.isEditingSearch || context.hasNavigated || (isSpace && context.query.isEmpty)
    }

    private static func typesText(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .option, .control]),
              let scalar = event.characters?.unicodeScalars.first?.value else { return false }
        // Below 0x20 are Return, Enter and Tab; 0xF700–0xF8FF are AppKit's function keys.
        return scalar >= 0x20 && scalar != 0x7F && !(0xF700...0xF8FF).contains(scalar)
    }

    private var keyContext: KeyContext {
        let responder = window?.firstResponder
        let editor = search.currentEditor()
        let isEditingSearch = editor != nil && responder === editor
        return KeyContext(
            imageKey: imageKey,
            textKey: textKey,
            query: search.stringValue,
            hasMarkedText: (responder as? NSTextView)?.hasMarkedText() ?? false,
            isEditingSearch: isEditingSearch,
            hasNavigated: hasNavigated,
            isControlFocused: !isEditingSearch && responder is NSControl
        )
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let command = Self.keyCommand(for: event, context: keyContext) else { return false }
        guard !isDismissing else { return true }
        switch command {
        case .copyPrimary: copySelected()
        case .copyText: copySelectedTextOnly()
        case .quickPick(let index): copy(at: index, preferTextOnly: false)
        case .delete:
            guard !rows.isEmpty else { return false }
            deleteSelected()
        case .ignoreRepeat: break
        }
        return true
    }

    func controlTextDidChange(_ obj: Notification) {
        hasNavigated = false
        reload()
        if !rows.isEmpty { select(0) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            move(by: 1); return true
        case #selector(NSResponder.moveUp(_:)):
            move(by: -1); return true
        case #selector(NSResponder.insertNewline(_:)):
            // Only reached when Return is not one of the confirm keys.
            if !isDismissing { copySelected() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !search.stringValue.isEmpty {
                search.stringValue = ""
                hasNavigated = false
                reload()
            } else if activeFilter != .all {
                setFilter(.all)
            } else {
                dismiss()
            }
            return true
        default:
            return false
        }
    }

    @objc private func rowClicked() {
        if table.clickedRow >= 0 { hasNavigated = true }
    }

    private func move(by delta: Int) {
        guard !rows.isEmpty else { return }
        hasNavigated = true
        let current = table.selectedRow
        let next = current < 0 ? 0 : min(max(current + delta, 0), rows.count - 1)
        select(next)
    }

    private func select(_ index: Int) {
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("HistoryRow")
        if let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? HistoryRowView { return view }
        let view = HistoryRowView()
        view.identifier = identifier
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("HistoryCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? HistoryCellView ?? {
            let view = HistoryCellView()
            view.identifier = identifier
            return view
        }()
        cell.configure(
            with: rows[row],
            shortcut: row < Self.quickKeyCodes.count ? row + 1 : nil,
            query: currentQuery
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updatePreview() }

    private func updatePreview() {
        let entry = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil
        let context = KeyContext(imageKey: imageKey, textKey: textKey,
                                 query: search.stringValue, hasNavigated: hasNavigated)
        func hint(_ key: ActionKey) -> HistoryKeyHint {
            let isSpace = key.keyCode == kVK_Space
            // Return and modified keys never type, so only plain Space can be held back
            // often enough to be worth a hint.
            let yields = isSpace && key.modifiers == 0 && !Self.confirmsWhileTyping(isSpace: true, context: context)
            return HistoryKeyHint(label: key.displayString, needsNavigation: yields)
        }
        preview.actions = HistoryActionHints(pasteOnSelect: pasteOnSelect, primary: hint(imageKey), text: hint(textKey))
        preview.show(entry, query: currentQuery)
    }

    // MARK: - Actions

    var selectedEntryID: String? {
        rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
    }

    @objc private func copySelected() {
        copy(at: table.selectedRow, preferTextOnly: false)
    }

    private func copySelectedTextOnly() {
        copy(at: table.selectedRow, preferTextOnly: true)
    }

    @discardableResult
    func deleteSelected() -> Bool {
        let row = table.selectedRow
        guard rows.indices.contains(row) else { return false }
        let entry = rows[row]
        do {
            try store.delete(entry.id)
            reload()
            return true
        } catch {
            onError?(error)
            return false
        }
    }

    private func copy(at row: Int, preferTextOnly: Bool) {
        guard rows.indices.contains(row) else { NSSound.beep(); return }
        let entry = rows[row]
        let decision = Self.copyAction(for: entry, preferTextOnly: preferTextOnly)

        switch decision {
        case .copyOriginal(let kind):
            do {
                try monitor.restore(entry.id)
                finishCopy(kind: kind, degradedNotice: nil)
            } catch {
                onError?(error)
            }

        case .copyOCRText(let text, let degraded):
            do { try monitor.copyText(text) } catch {
                onError?(error)
                return
            }
            let message = degraded ? "未保存原图，已自动复制识别文字" : "已复制识别文字"
            finishCopy(kind: .text, degradedNotice: message)

        case .recognizeText:
            recognizeThenCopy(entry)

        case .unavailable(let reason):
            preview.showInlineFeedback(reason, isWarning: true)
        }
    }

    private func recognizeThenCopy(_ entry: ClipboardEntry) {
        guard let onRecognizeText else {
            preview.showInlineFeedback("这条图片没有可复制的识别文字", isWarning: true)
            return
        }
        guard recognizingID != entry.id else { return }
        recognizingID = entry.id
        preview.showInlineFeedback("正在识别文字…", isWarning: false, autoHide: false)
        onRecognizeText(entry) { [weak self] result in
            guard let self, self.recognizingID == entry.id else { return }
            self.recognizingID = nil
            // The user moved on to another entry: do not paste behind their back.
            guard self.selectedEntryID == entry.id else { return }
            switch result {
            case .success(let text):
                do { try self.monitor.copyText(text) } catch {
                    self.onError?(error)
                    return
                }
                self.finishCopy(kind: .text, degradedNotice: "已复制识别文字")
            case .failure(let error):
                let message = (error as? OCRFailure) == .empty ? "这条图片里没有识别到文字" : error.localizedDescription
                self.preview.showInlineFeedback(message, isWarning: true)
            }
        }
    }

    private func finishCopy(kind: ClipboardEntry.Kind, degradedNotice: String?) {
        if pasteOnSelect {
            let target = previousApp
            dismiss(restoreFocus: false)
            onAutoPaste?(target)
        } else {
            dismiss(restoreFocus: true)
            if let degradedNotice, let onNotice {
                onNotice(degradedNotice)
            } else {
                onCopied?(kind)
            }
        }
    }

    // MARK: - Dismiss

    private func dismiss(restoreFocus: Bool = true) {
        // Handing focus back resigns key, which lands here again.
        guard !isDismissing else { return }
        let target = previousApp
        previousApp = nil
        recognizingID = nil
        guard let panel = window, panel.isVisible else { return }
        isDismissing = true
        dismissGeneration += 1
        let generation = dismissGeneration

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
        } else {
            island.animate(open: false) { [weak self] in
                Task { @MainActor in
                    guard let self, self.dismissGeneration == generation else { return }
                    panel.orderOut(nil)
                }
            }
        }
        // Focus goes back at once; the panel finishes tucking in behind it.
        if restoreFocus, NSApp.isActive, let target,
           target.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            target.activate(options: [])
        }
    }

    // MARK: - Helpers

    private static var activeScreen: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    static func quickPickIndex(for event: NSEvent) -> Int? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == .command else { return nil }
        return quickKeyCodes.firstIndex(of: event.keyCode)
    }
}

// MARK: - Black Island Palette & Surface

/// One set of colours for light and dark mode: pure black where the panel meets the
/// notch, barely lifted below it, with the warm ink the other windows use.
private enum HistoryPalette {
    static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    static let paper = srgb(0x0F0E0D)
    static let searchBar = srgb(0x000000)
    static let listColumn = srgb(0x080807)
    static let card = srgb(0x1C1A17)
    static let imageWell = srgb(0x0A0908)
    static let hairline = srgb(0x2E2B25)
    static let ink = srgb(0xF3F0E6)
    static let secondaryInk = srgb(0xABA496)
    static let tertiaryInk = srgb(0x8A8477)
    static let terracotta = srgb(0xC96442)
    static let terracottaHover = srgb(0xD8724F)
    static let searchHighlight = srgb(0xC96442, alpha: 0.34)
    static let chipActiveBg = srgb(0xF3F0E6)
    static let chipActiveFg = srgb(0x1E1D1A)
    static let badgeSavedBg = srgb(0x1F3B2D)
    static let badgeSavedFg = srgb(0x7AD3A4)
    static let badgePrivacyBg = srgb(0x3B2E1E)
    static let badgePrivacyFg = srgb(0xE8A54B)
    static let buttonSubtleBg = srgb(0xF3F0E6, alpha: 0.06)
    static let buttonSubtleHover = srgb(0xF3F0E6, alpha: 0.13)
    static let hoverRow = srgb(0xF3F0E6, alpha: 0.055)

    static func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size, weight: weight)
    }
}

private final class PaperSurfaceView: NSView {
    private let fill: NSColor
    private let border: NSColor?
    private let cornerRadius: CGFloat

    init(fill: NSColor, border: NSColor? = nil, cornerRadius: CGFloat = 0) {
        self.fill = fill
        self.border = border
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fill.cgColor
            layer?.cornerRadius = cornerRadius
            layer?.masksToBounds = cornerRadius > 0
            if let border {
                layer?.borderWidth = 1
                layer?.borderColor = border.cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
        }
    }
}

/// Key-capable floating panel that offers every key press to the history list
/// before the search field's editor and the input method see it.
private final class HistoryWindow: NSPanel {
    var onCancel: (() -> Void)?
    var onKeyDown: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }

    /// AppKit would otherwise be free to push the window below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command chords arrive here first; everything else goes through sendEvent.
        if event.type == .keyDown, onKeyDown?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKeyDown?(event) == true { return }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
// MARK: - Controls

@MainActor
private final class FilterChipButton: NSButton {
    var isSelectedChip = false {
        didSet { needsDisplay = true; updateAppearance() }
    }
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        updateAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let size = (title as NSString).size(withAttributes: [.font: HistoryPalette.mono(11, weight: .medium)])
        return NSSize(width: ceil(size.width) + 16, height: 24)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fg = isSelectedChip ? HistoryPalette.chipActiveFg : HistoryPalette.secondaryInk
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: HistoryPalette.mono(11, weight: isSelectedChip ? .medium : .regular),
                    .foregroundColor: fg
                ]
            )
            if isSelectedChip {
                layer?.backgroundColor = HistoryPalette.chipActiveBg.cgColor
                layer?.borderColor = HistoryPalette.chipActiveBg.cgColor
            } else {
                layer?.backgroundColor = (hovered ? HistoryPalette.buttonSubtleHover : NSColor.clear).cgColor
                layer?.borderColor = HistoryPalette.hairline.cgColor
            }
        }
    }
}

@MainActor
private final class PaperActionButton: NSButton {
    enum Style {
        case primary
        case subtle
    }

    private let style: Style
    private var symbolName: String
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, symbolName: String, style: Style) {
        self.style = style
        self.symbolName = symbolName
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        configureIcon()
        updateAppearance()
    }

    required init?(coder: NSCoder) { nil }

    func update(title: String, symbolName: String, toolTip: String?) {
        self.title = title
        self.symbolName = symbolName
        self.toolTip = toolTip
        configureIcon()
        updateAppearance()
        invalidateIntrinsicContentSize()
    }

    override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    override var intrinsicContentSize: NSSize {
        let textSize = (title as NSString).size(withAttributes: [.font: HistoryPalette.mono(12, weight: style == .primary ? .medium : .regular)])
        return NSSize(width: ceil(textSize.width) + 34, height: 28)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func configureIcon() {
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            alphaValue = isEnabled ? 1.0 : 0.45
            let fg: NSColor
            switch style {
            case .primary:
                fg = HistoryPalette.srgb(0xFAF8F4)
                let bg = hovered && isEnabled ? HistoryPalette.terracottaHover : HistoryPalette.terracotta
                layer?.backgroundColor = bg.cgColor
                layer?.borderColor = bg.cgColor
            case .subtle:
                fg = HistoryPalette.ink
                let bg = hovered && isEnabled ? HistoryPalette.buttonSubtleHover : HistoryPalette.buttonSubtleBg
                layer?.backgroundColor = bg.cgColor
                layer?.borderColor = HistoryPalette.hairline.cgColor
            }
            contentTintColor = fg
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: HistoryPalette.mono(12, weight: style == .primary ? .medium : .regular),
                    .foregroundColor: fg
                ]
            )
        }
    }
}

// MARK: - List Row & Cell

/// Elevated card selection with a crisp 1 pt border, terracotta left anchor,
/// and 90 ms smooth state transition.
private final class HistoryRowView: NSTableRowView {
    private let cardLayer = CALayer()
    private let accentLayer = CALayer()
    private var hovered = false
    private var tracking: NSTrackingArea?

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override var isSelected: Bool {
        didSet { updateCardAppearance(animated: true) }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        cardLayer.cornerRadius = 8
        cardLayer.borderWidth = 1
        layer?.insertSublayer(cardLayer, at: 0)

        accentLayer.cornerRadius = 1.5
        layer?.insertSublayer(accentLayer, at: 1)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cardFrame = bounds.insetBy(dx: 5, dy: 2)
        cardLayer.frame = cardFrame
        accentLayer.frame = CGRect(x: cardFrame.minX + 3, y: cardFrame.minY + 9, width: 2.5, height: max(0, cardFrame.height - 18))
        CATransaction.commit()
        updateCardAppearance(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        updateCardAppearance(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateCardAppearance(animated: true)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateCardAppearance(animated: false)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // Rendered by `cardLayer` so transitions animate cleanly via Core Animation.
    }

    private func updateCardAppearance(animated: Bool) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(!shouldAnimate)
            CATransaction.setAnimationDuration(0.09)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            if isSelected {
                cardLayer.backgroundColor = HistoryPalette.card.cgColor
                cardLayer.borderColor = HistoryPalette.hairline.cgColor
                cardLayer.shadowColor = NSColor.black.cgColor
                cardLayer.shadowOpacity = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.24 : 0.06
                cardLayer.shadowRadius = 3
                cardLayer.shadowOffset = CGSize(width: 0, height: -1)
                accentLayer.backgroundColor = HistoryPalette.terracotta.cgColor
                accentLayer.opacity = 1
            } else {
                cardLayer.backgroundColor = hovered ? HistoryPalette.hoverRow.cgColor : NSColor.clear.cgColor
                cardLayer.borderColor = NSColor.clear.cgColor
                cardLayer.shadowOpacity = 0
                accentLayer.opacity = 0
            }
            CATransaction.commit()
        }
    }
}

private final class HistoryCellView: NSTableCellView {
    private static let relativeTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    private let iconBadge = NSView()
    private let symbol = NSImageView()
    private let thumbnail = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let indexOnlyLabel = NSTextField(labelWithString: "· 仅文字索引")
    private let shortcutLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        iconBadge.wantsLayer = true
        iconBadge.layer?.cornerRadius = 5
        iconBadge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconBadge)

        symbol.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        symbol.contentTintColor = HistoryPalette.secondaryInk
        symbol.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(symbol)

        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 4
        thumbnail.layer?.masksToBounds = true
        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        iconBadge.addSubview(thumbnail)

        titleLabel.font = HistoryPalette.mono(12, weight: .medium)
        titleLabel.textColor = HistoryPalette.ink
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        subtitleLabel.font = HistoryPalette.mono(11, weight: .regular)
        subtitleLabel.textColor = HistoryPalette.tertiaryInk
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        indexOnlyLabel.font = HistoryPalette.mono(11, weight: .medium)
        indexOnlyLabel.textColor = HistoryPalette.badgePrivacyFg
        indexOnlyLabel.maximumNumberOfLines = 1
        indexOnlyLabel.setContentHuggingPriority(.required, for: .horizontal)
        indexOnlyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexOnlyLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleStack = NSStackView(views: [subtitleLabel, indexOnlyLabel])
        subtitleStack.orientation = .horizontal
        subtitleStack.alignment = .firstBaseline
        subtitleStack.spacing = 4
        subtitleStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subtitleStack)

        shortcutLabel.font = HistoryPalette.mono(11, weight: .regular)
        shortcutLabel.textColor = HistoryPalette.tertiaryInk
        shortcutLabel.alignment = .right
        shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(shortcutLabel)

        NSLayoutConstraint.activate([
            iconBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconBadge.widthAnchor.constraint(equalToConstant: 24),
            iconBadge.heightAnchor.constraint(equalToConstant: 24),

            symbol.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
            symbol.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
            thumbnail.topAnchor.constraint(equalTo: iconBadge.topAnchor, constant: 1),
            thumbnail.leadingAnchor.constraint(equalTo: iconBadge.leadingAnchor, constant: 1),
            thumbnail.trailingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: -1),
            thumbnail.bottomAnchor.constraint(equalTo: iconBadge.bottomAnchor, constant: -1),

            titleLabel.leadingAnchor.constraint(equalTo: iconBadge.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -8),

            subtitleStack.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleStack.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleStack.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -8),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateBadgeSurface()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBadgeSurface()
    }

    private func updateBadgeSurface() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            iconBadge.layer?.backgroundColor = HistoryPalette.buttonSubtleBg.cgColor
            iconBadge.layer?.borderWidth = 0.5
            iconBadge.layer?.borderColor = HistoryPalette.hairline.cgColor
        }
    }

    func configure(with entry: ClipboardEntry, shortcut index: Int?, query: String) {
        let primary: String
        switch entry.kind {
        case .text:
            let text = entry.text ?? ""
            primary = EntryFormat.condensed(text)
            symbol.image = NSImage(
                systemSymbolName: EntryFormat.isLink(text) ? "link" : "doc.plaintext",
                accessibilityDescription: nil
            )
            thumbnail.image = nil
        case .image:
            primary = entry.ocrText.map(EntryFormat.condensed).flatMap { $0.isEmpty ? nil : $0 } ?? "图片"
            if let image = entry.thumbnail {
                thumbnail.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
                symbol.image = nil
            } else {
                thumbnail.image = nil
                symbol.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            }
        }

        let displayTitle = primary.isEmpty ? " " : primary
        // An attributed string brings its own line breaking; the label's is ignored.
        let truncating = NSMutableParagraphStyle()
        truncating.lineBreakMode = .byTruncatingTail
        titleLabel.attributedStringValue = EntryFormat.highlighted(
            displayTitle,
            query: query,
            font: HistoryPalette.mono(12, weight: .medium),
            color: HistoryPalette.ink,
            highlightBackground: HistoryPalette.searchHighlight,
            paragraphStyle: truncating
        )

        let appName = SourceApp.lookup(entry.sourceBundleID).name
        let timeStr = Self.relativeTimeFormatter.string(from: entry.createdAt)
        subtitleLabel.stringValue = "\(appName) · \(timeStr)"
        indexOnlyLabel.isHidden = !(entry.kind == .image && entry.imageURL == nil)
        shortcutLabel.stringValue = index.map { "⌘\($0)" } ?? ""
        setAccessibilityLabel(index.map { "\(displayTitle)，快捷键 Command \($0)" } ?? displayTitle)
    }
}

// MARK: - Right-hand Preview Pane

/// How a confirm key is named in the hints, and whether it currently types into
/// the search field until the user picks a row with the arrow keys.
struct HistoryKeyHint: Equatable {
    var label: String
    var needsNavigation = false

    var text: String { needsNavigation ? "↑↓ 后\(label)" : label }
}

struct HistoryActionHints: Equatable {
    var pasteOnSelect = false
    var primary = HistoryKeyHint(label: ActionKey.imageDefault.displayString)
    var text = HistoryKeyHint(label: ActionKey.textDefault.displayString)

    private var verb: String { pasteOnSelect ? "粘贴" : "复制" }

    /// Both keys do the same thing on a text entry, so name the ones usable now.
    private var eitherKey: String {
        let usable = [primary, text].filter { !$0.needsNavigation }
        return (usable.isEmpty ? [primary, text] : usable).map(\.text).joined(separator: " / ")
    }

    var textEntryHint: String { "\(eitherKey) \(pasteOnSelect ? "复制并粘贴" : "复制")" }
    var degradedHint: String { "\(eitherKey) \(verb)识别文字（未存原图）" }
    var imageHint: String {
        let actions = [(primary, "图片"), (text, "文字")]
        // The key that works right now comes first.
        let ordered = actions.filter { !$0.0.needsNavigation } + actions.filter { $0.0.needsNavigation }
        return ordered.map { "\($0.0.text) \(verb)\($0.1)" }.joined(separator: " · ")
    }
}

/// Right-hand pane: selectable text card or dual-mode image + OCR card on top,
/// compact metadata below, and an action bar at the bottom.
private final class HistoryPreviewView: NSView {
    var onCopyPrimary: (() -> Void)?
    var onCopyTextOnly: (() -> Void)?
    var onDelete: (() -> Void)?
    var actions = HistoryActionHints() {
        didSet { if actions != oldValue { refreshFooterActions() } }
    }

    // Text preview card
    private let textCard = PaperSurfaceView(fill: HistoryPalette.card, border: HistoryPalette.hairline, cornerRadius: 10)
    private let textScroll = NSTextView.scrollableTextView()
    private var textView: NSTextView { textScroll.documentView as! NSTextView }

    // Dual-mode image + OCR container
    private let imageStack = NSStackView()
    private let imageCard = PaperSurfaceView(fill: HistoryPalette.card, border: HistoryPalette.hairline, cornerRadius: 10)
    private let imageWell = PaperSurfaceView(fill: HistoryPalette.imageWell, border: nil, cornerRadius: 7)
    private let imageTitleLabel = NSTextField(labelWithString: "截图预览")
    private let imageStatusPill = NSTextField(labelWithString: "")
    private let imageView = NSImageView()

    private let ocrCard = PaperSurfaceView(fill: HistoryPalette.card, border: HistoryPalette.hairline, cornerRadius: 10)
    private let ocrHeaderLabel = NSTextField(labelWithString: "本地 Vision OCR 识别文本")
    private let copyOCRButton = PaperActionButton(title: "复制文字", symbolName: "doc.on.doc", style: .subtle)
    private let ocrScroll = NSTextView.scrollableTextView()
    private var ocrTextView: NSTextView { ocrScroll.documentView as! NSTextView }

    // Inline gentle feedback banner
    private let feedbackBanner = NSTextField(wrappingLabelWithString: "")
    private let feedbackContainer = NSView()
    private var feedbackHideWork: DispatchWorkItem?

    // Metadata
    private let info = NSGridView()
    private let sourceIcon = NSImageView()
    private let sourceName = NSTextField(labelWithString: "")
    private let kindValue = NSTextField(labelWithString: "")
    private let sizeValue = NSTextField(labelWithString: "")
    private let timeValue = NSTextField(labelWithString: "")

    // Footer bar
    private let footerHint = NSTextField(labelWithString: "")
    private let deleteButton = PaperActionButton(title: "删除", symbolName: "trash", style: .subtle)
    private let primaryButton = PaperActionButton(title: "复制", symbolName: "doc.on.clipboard", style: .primary)

    private var shownEntry: ClipboardEntry?
    private var shownID: String?
    private var previewLoad: Task<Void, Never>?

    private struct LoadedPreview: @unchecked Sendable {
        let image: CGImage
        let width: Int
        let height: Int
    }

    private nonisolated static func loadPreview(_ url: URL, maxPixelSize: Int) -> LoadedPreview? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return LoadedPreview(image: image, width: width, height: height)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        buildTextCard()
        buildImageDualCard()
        buildFeedbackBanner()
        buildInfoGrid()
        buildFooterBar()
        show(nil, query: "")
    }

    required init?(coder: NSCoder) { nil }

    private func buildTextCard() {
        textCard.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textCard)

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.scrollerStyle = .overlay
        textScroll.drawsBackground = false
        textScroll.borderType = .noBorder
        textScroll.translatesAutoresizingMaskIntoConstraints = false
        textCard.addSubview(textScroll)

        NSLayoutConstraint.activate([
            textScroll.topAnchor.constraint(equalTo: textCard.topAnchor),
            textScroll.leadingAnchor.constraint(equalTo: textCard.leadingAnchor),
            textScroll.trailingAnchor.constraint(equalTo: textCard.trailingAnchor),
            textScroll.bottomAnchor.constraint(equalTo: textCard.bottomAnchor)
        ])
    }

    private func buildImageDualCard() {
        imageStack.orientation = .vertical
        imageStack.alignment = .leading
        imageStack.spacing = 10
        imageStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageStack)

        // Upper image card
        imageCard.translatesAutoresizingMaskIntoConstraints = false
        imageTitleLabel.font = HistoryPalette.mono(11, weight: .medium)
        imageTitleLabel.textColor = HistoryPalette.secondaryInk
        imageTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        imageCard.addSubview(imageTitleLabel)

        imageStatusPill.font = HistoryPalette.mono(11, weight: .regular)
        imageStatusPill.alignment = .center
        imageStatusPill.wantsLayer = true
        imageStatusPill.layer?.cornerRadius = 5
        imageStatusPill.layer?.masksToBounds = true
        imageStatusPill.translatesAutoresizingMaskIntoConstraints = false
        imageCard.addSubview(imageStatusPill)

        imageWell.translatesAutoresizingMaskIntoConstraints = false
        imageCard.addSubview(imageWell)

        imageView.imageScaling = .scaleProportionallyDown
        imageView.imageAlignment = .alignCenter
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageWell.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageTitleLabel.topAnchor.constraint(equalTo: imageCard.topAnchor, constant: 9),
            imageTitleLabel.leadingAnchor.constraint(equalTo: imageCard.leadingAnchor, constant: 12),

            imageStatusPill.centerYAnchor.constraint(equalTo: imageTitleLabel.centerYAnchor),
            imageStatusPill.trailingAnchor.constraint(equalTo: imageCard.trailingAnchor, constant: -10),
            imageStatusPill.heightAnchor.constraint(equalToConstant: 20),

            imageWell.topAnchor.constraint(equalTo: imageTitleLabel.bottomAnchor, constant: 8),
            imageWell.leadingAnchor.constraint(equalTo: imageCard.leadingAnchor, constant: 10),
            imageWell.trailingAnchor.constraint(equalTo: imageCard.trailingAnchor, constant: -10),
            imageWell.bottomAnchor.constraint(equalTo: imageCard.bottomAnchor, constant: -10),

            imageView.topAnchor.constraint(equalTo: imageWell.topAnchor, constant: 6),
            imageView.leadingAnchor.constraint(equalTo: imageWell.leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: imageWell.trailingAnchor, constant: -6),
            imageView.bottomAnchor.constraint(equalTo: imageWell.bottomAnchor, constant: -6)
        ])

        // Lower OCR card
        ocrCard.translatesAutoresizingMaskIntoConstraints = false
        ocrHeaderLabel.font = HistoryPalette.mono(11, weight: .medium)
        ocrHeaderLabel.textColor = HistoryPalette.secondaryInk
        ocrHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        ocrCard.addSubview(ocrHeaderLabel)

        copyOCRButton.target = self
        copyOCRButton.action = #selector(copyOCRClicked)
        ocrCard.addSubview(copyOCRButton)

        ocrTextView.isEditable = false
        ocrTextView.isSelectable = true
        ocrTextView.drawsBackground = false
        ocrTextView.textContainerInset = NSSize(width: 10, height: 8)
        ocrScroll.hasVerticalScroller = true
        ocrScroll.autohidesScrollers = true
        ocrScroll.scrollerStyle = .overlay
        ocrScroll.drawsBackground = false
        ocrScroll.borderType = .noBorder
        ocrScroll.translatesAutoresizingMaskIntoConstraints = false
        ocrCard.addSubview(ocrScroll)

        let ocrDivider = Self.separator(vertical: false)
        ocrCard.addSubview(ocrDivider)

        NSLayoutConstraint.activate([
            ocrHeaderLabel.leadingAnchor.constraint(equalTo: ocrCard.leadingAnchor, constant: 12),
            ocrHeaderLabel.centerYAnchor.constraint(equalTo: copyOCRButton.centerYAnchor),

            copyOCRButton.topAnchor.constraint(equalTo: ocrCard.topAnchor, constant: 6),
            copyOCRButton.trailingAnchor.constraint(equalTo: ocrCard.trailingAnchor, constant: -8),

            ocrDivider.topAnchor.constraint(equalTo: copyOCRButton.bottomAnchor, constant: 6),
            ocrDivider.leadingAnchor.constraint(equalTo: ocrCard.leadingAnchor),
            ocrDivider.trailingAnchor.constraint(equalTo: ocrCard.trailingAnchor),

            ocrScroll.topAnchor.constraint(equalTo: ocrDivider.bottomAnchor),
            ocrScroll.leadingAnchor.constraint(equalTo: ocrCard.leadingAnchor),
            ocrScroll.trailingAnchor.constraint(equalTo: ocrCard.trailingAnchor),
            ocrScroll.bottomAnchor.constraint(equalTo: ocrCard.bottomAnchor)
        ])

        imageStack.addArrangedSubview(imageCard)
        imageStack.addArrangedSubview(ocrCard)
        NSLayoutConstraint.activate([
            imageCard.widthAnchor.constraint(equalTo: imageStack.widthAnchor),
            ocrCard.widthAnchor.constraint(equalTo: imageStack.widthAnchor),
            ocrCard.heightAnchor.constraint(equalToConstant: 124)
        ])
    }

    private func buildFeedbackBanner() {
        feedbackContainer.wantsLayer = true
        feedbackContainer.layer?.cornerRadius = 7
        feedbackContainer.layer?.borderWidth = 1
        feedbackContainer.isHidden = true
        feedbackContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(feedbackContainer)

        feedbackBanner.font = HistoryPalette.mono(11, weight: .regular)
        feedbackBanner.maximumNumberOfLines = 2
        feedbackBanner.translatesAutoresizingMaskIntoConstraints = false
        feedbackContainer.addSubview(feedbackBanner)

        NSLayoutConstraint.activate([
            feedbackBanner.topAnchor.constraint(equalTo: feedbackContainer.topAnchor, constant: 6),
            feedbackBanner.leadingAnchor.constraint(equalTo: feedbackContainer.leadingAnchor, constant: 10),
            feedbackBanner.trailingAnchor.constraint(equalTo: feedbackContainer.trailingAnchor, constant: -10),
            feedbackBanner.bottomAnchor.constraint(equalTo: feedbackContainer.bottomAnchor, constant: -6)
        ])
    }

    private func buildInfoGrid() {
        let rule = Self.separator(vertical: false)
        addSubview(rule)

        sourceIcon.imageScaling = .scaleProportionallyDown
        sourceIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sourceIcon.widthAnchor.constraint(equalToConstant: 14),
            sourceIcon.heightAnchor.constraint(equalToConstant: 14)
        ])
        for field in [sourceName, kindValue, sizeValue, timeValue] {
            field.font = HistoryPalette.mono(11, weight: .regular)
            field.textColor = HistoryPalette.ink
            field.lineBreakMode = .byTruncatingTail
        }
        let sourceCell = NSStackView(views: [sourceIcon, sourceName])
        sourceCell.orientation = .horizontal
        sourceCell.alignment = .centerY
        sourceCell.spacing = 6

        func caption(_ title: String) -> NSTextField {
            let label = NSTextField(labelWithString: title)
            label.font = HistoryPalette.mono(11, weight: .regular)
            label.textColor = HistoryPalette.tertiaryInk
            return label
        }

        info.addRow(with: [caption("来源"), sourceCell])
        info.addRow(with: [caption("类型"), kindValue])
        info.addRow(with: [caption("状态"), sizeValue])
        info.addRow(with: [caption("时间"), timeValue])
        info.column(at: 0).xPlacement = .trailing
        info.column(at: 1).xPlacement = .leading
        info.columnSpacing = 12
        info.rowSpacing = 4
        info.translatesAutoresizingMaskIntoConstraints = false
        addSubview(info)

        let footerRule = Self.separator(vertical: false)
        addSubview(footerRule)

        footerHint.font = HistoryPalette.mono(11, weight: .regular)
        footerHint.textColor = HistoryPalette.tertiaryInk
        footerHint.lineBreakMode = .byTruncatingTail
        footerHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerHint.translatesAutoresizingMaskIntoConstraints = false
        addSubview(footerHint)

        deleteButton.toolTip = "删除此条记录（⌘⌫）"
        deleteButton.target = self
        deleteButton.action = #selector(deleteClicked)
        addSubview(deleteButton)

        primaryButton.target = self
        primaryButton.action = #selector(primaryClicked)
        addSubview(primaryButton)

        // Any spare height goes to the preview, never into gaps between the info rows.
        // Above content hugging: the hidden one of the two still takes part in layout.
        for card in [textCard, imageCard] {
            let fill = card.heightAnchor.constraint(equalToConstant: 2000)
            fill.priority = NSLayoutConstraint.Priority(400)
            fill.isActive = true
        }

        NSLayoutConstraint.activate([
            textCard.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            textCard.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            textCard.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            textCard.bottomAnchor.constraint(equalTo: rule.topAnchor, constant: -12),

            imageStack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            imageStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            imageStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            imageStack.bottomAnchor.constraint(equalTo: rule.topAnchor, constant: -12),

            feedbackContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            feedbackContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            feedbackContainer.bottomAnchor.constraint(equalTo: rule.topAnchor, constant: -10),

            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            rule.bottomAnchor.constraint(equalTo: info.topAnchor, constant: -10),

            info.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            info.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            info.bottomAnchor.constraint(equalTo: footerRule.topAnchor, constant: -10),

            footerRule.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerRule.trailingAnchor.constraint(equalTo: trailingAnchor),
            footerRule.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -52),

            footerHint.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            footerHint.centerYAnchor.constraint(equalTo: primaryButton.centerYAnchor),
            footerHint.trailingAnchor.constraint(lessThanOrEqualTo: deleteButton.leadingAnchor, constant: -10),

            deleteButton.trailingAnchor.constraint(equalTo: primaryButton.leadingAnchor, constant: -8),
            deleteButton.centerYAnchor.constraint(equalTo: primaryButton.centerYAnchor),

            // Kept clear of the panel's large bottom corner.
            primaryButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -26),
            primaryButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13)
        ])
    }

    private func buildFooterBar() {
        // Already wired into constraints in `buildInfoGrid`.
    }

    @objc private func primaryClicked() { onCopyPrimary?() }
    @objc private func copyOCRClicked() { onCopyTextOnly?() }
    @objc private func deleteClicked() { onDelete?() }

    func showInlineFeedback(_ message: String, isWarning: Bool, autoHide: Bool = true) {
        feedbackHideWork?.cancel()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            feedbackContainer.layer?.backgroundColor = (isWarning ? HistoryPalette.badgePrivacyBg : HistoryPalette.badgeSavedBg).cgColor
            feedbackContainer.layer?.borderColor = HistoryPalette.hairline.cgColor
            feedbackBanner.textColor = isWarning ? HistoryPalette.badgePrivacyFg : HistoryPalette.badgeSavedFg
        }
        feedbackBanner.stringValue = message
        feedbackContainer.isHidden = false
        guard autoHide else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.feedbackContainer.isHidden = true
        }
        feedbackHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2, execute: work)
    }

    func show(_ entry: ClipboardEntry?, query: String) {
        shownEntry = entry
        guard let entry else {
            previewLoad?.cancel()
            shownID = nil
            isHidden = true
            return
        }
        isHidden = false
        let isSameEntry = (entry.id == shownID)
        if !isSameEntry {
            shownID = entry.id
            previewLoad?.cancel()
            feedbackHideWork?.cancel()
            feedbackContainer.isHidden = true
        }

        let app = SourceApp.lookup(entry.sourceBundleID)
        sourceIcon.image = app.icon
        sourceName.stringValue = app.name
        timeValue.stringValue = Self.timeFormatter.string(from: entry.createdAt)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4

        switch entry.kind {
        case .text:
            let text = entry.text ?? ""
            textCard.isHidden = false
            imageStack.isHidden = true
            imageView.image = nil
            textView.textStorage?.setAttributedString(EntryFormat.highlighted(
                text,
                query: query,
                font: HistoryPalette.mono(12, weight: .regular),
                color: HistoryPalette.ink,
                highlightBackground: HistoryPalette.searchHighlight,
                paragraphStyle: paragraph
            ))
            if !isSameEntry { textView.scroll(.zero) }
            kindValue.stringValue = EntryFormat.isLink(text) ? "链接" : "文本"
            let lines = text.split(whereSeparator: \.isNewline).count
            sizeValue.stringValue = lines > 1 ? "\(text.count) 个字符，\(lines) 行" : "\(text.count) 个字符"

        case .image:
            textCard.isHidden = true
            imageStack.isHidden = false
            kindValue.stringValue = "图片"

            let hasOriginal = entry.imageURL != nil
            effectiveAppearance.performAsCurrentDrawingAppearance {
                imageStatusPill.layer?.backgroundColor = (hasOriginal ? HistoryPalette.badgeSavedBg : HistoryPalette.badgePrivacyBg).cgColor
                imageStatusPill.textColor = hasOriginal ? HistoryPalette.badgeSavedFg : HistoryPalette.badgePrivacyFg
            }
            imageStatusPill.stringValue = hasOriginal ? " 已存原图 " : " 默认隐私模式 · 仅存缩略图 "
            imageStatusPill.toolTip = hasOriginal ? "原图保存在本地受限缓存目录" : "可在设置 → 剪贴板开启原图缓存"

            let ocrText = entry.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !ocrText.isEmpty, let rawOCR = entry.ocrText {
                copyOCRButton.isEnabled = true
                ocrTextView.textStorage?.setAttributedString(EntryFormat.highlighted(
                    rawOCR,
                    query: query,
                    font: HistoryPalette.mono(12, weight: .regular),
                    color: HistoryPalette.ink,
                    highlightBackground: HistoryPalette.searchHighlight,
                    paragraphStyle: paragraph
                ))
            } else {
                // With the original at hand the text can still be recognised on demand.
                copyOCRButton.isEnabled = hasOriginal
                ocrTextView.textStorage?.setAttributedString(NSAttributedString(
                    string: hasOriginal ? "还没有识别文字，取文字时会立即识别" : "未识别到文字（或后台 Vision 识别尚未完成）",
                    attributes: [
                        .font: HistoryPalette.mono(11, weight: .regular),
                        .foregroundColor: HistoryPalette.tertiaryInk,
                        .paragraphStyle: paragraph
                    ]
                ))
            }
            if !isSameEntry { ocrTextView.scroll(.zero) }

            // Avoid re-decoding full PNG from disk if only the search highlight changed.
            if !isSameEntry {
                if let url = entry.imageURL {
                    if let thumbnail = entry.thumbnail {
                        imageView.image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
                    } else {
                        imageView.image = nil
                    }
                    sizeValue.stringValue = "读取中…"
                    let id = entry.id
                    let maxPixels = Int(max(bounds.width, bounds.height, 400) * (window?.backingScaleFactor ?? 2))
                    previewLoad = Task { [weak self] in
                        let loaded = await Task.detached(priority: .userInitiated) {
                            Self.loadPreview(url, maxPixelSize: maxPixels)
                        }.value
                        guard let self, !Task.isCancelled, self.shownID == id else { return }
                        guard let loaded else {
                            self.sizeValue.stringValue = "仅文字索引"
                            return
                        }
                        self.imageView.image = NSImage(
                            cgImage: loaded.image,
                            size: NSSize(width: loaded.image.width, height: loaded.image.height)
                        )
                        self.sizeValue.stringValue = "\(loaded.width) × \(loaded.height)"
                    }
                } else if let thumbnail = entry.thumbnail {
                    imageView.image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
                    sizeValue.stringValue = "未保存原图（仅文字索引）"
                } else {
                    imageView.image = nil
                    sizeValue.stringValue = "未保存原图（仅文字索引）"
                }
            }
        }

        refreshFooterActions()
    }

    private func refreshFooterActions() {
        guard let entry = shownEntry else { return }
        copyOCRButton.toolTip = "\(actions.pasteOnSelect ? "粘贴" : "复制")识别文字（\(actions.text.label) 或 ⇧↩）"
        if entry.kind == .image && entry.imageURL == nil {
            let hasOCR = !(entry.ocrText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            if hasOCR {
                footerHint.stringValue = actions.degradedHint
                primaryButton.update(
                    title: "复制文字",
                    symbolName: "doc.on.doc",
                    toolTip: "未保存原图，改用识别文字（\(actions.primary.label)）"
                )
            } else {
                footerHint.stringValue = "未保存原图 · 可在设置开启原图缓存"
                primaryButton.update(
                    title: "复制文字",
                    symbolName: "doc.on.doc",
                    toolTip: "当前条目无原图且无识别文字"
                )
            }
        } else {
            footerHint.stringValue = entry.kind == .image ? actions.imageHint : actions.textEntryHint
            primaryButton.update(
                title: actions.pasteOnSelect ? "粘贴" : "复制",
                symbolName: "doc.on.clipboard",
                toolTip: "\(actions.pasteOnSelect ? "复制并粘贴回原窗口" : "复制到剪贴板")（\(actions.primary.label)）"
            )
        }
    }

    static func separator(vertical: Bool) -> NSView {
        let line = SeparatorLine()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: 1).isActive = vertical
        line.heightAnchor.constraint(equalToConstant: 1).isActive = !vertical
        return line
    }
}

private final class SeparatorLine: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = HistoryPalette.hairline.cgColor
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
}

/// Resolves a recorded bundle identifier to the installed app's name and icon.
@MainActor
private enum SourceApp {
    private static var cache: [String: (name: String, icon: NSImage)] = [:]

    static func lookup(_ bundleID: String?) -> (name: String, icon: NSImage) {
        let fallbackIcon = NSImage(systemSymbolName: "questionmark.app", accessibilityDescription: nil) ?? NSImage()
        guard let bundleID else { return ("未知", fallbackIcon) }
        if let hit = cache[bundleID] { return hit }
        let result: (name: String, icon: NSImage)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            var name = FileManager.default.displayName(atPath: url.path)
            if name.hasSuffix(".app") { name.removeLast(4) }
            result = (name, NSWorkspace.shared.icon(forFile: url.path))
        } else {
            result = (bundleID, fallbackIcon)
        }
        cache[bundleID] = result
        return result
    }
}

enum EntryFormat {
    static func condensed(_ text: String) -> String {
        // Only the first 300 characters are shown, so never split a whole 16 KiB
        // entry for every visible row; 1200 leaves room for collapsed whitespace.
        let collapsed = text.prefix(1200).split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return String(collapsed.prefix(300))
    }

    static func isLink(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed) else { return false }
        return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }

    static func matchRanges(of query: String, in text: String) -> [NSRange] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return [] }
        let nsText = text as NSString
        var ranges: [NSRange] = []
        var searchRange = NSRange(location: 0, length: nsText.length)
        while searchRange.length > 0 {
            let found = nsText.range(of: trimmed, options: .caseInsensitive, range: searchRange)
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            let nextLocation = found.location + found.length
            searchRange = NSRange(location: nextLocation, length: nsText.length - nextLocation)
        }
        return ranges
    }

    static func highlighted(
        _ text: String,
        query: String,
        font: NSFont,
        color: NSColor,
        highlightBackground: NSColor,
        paragraphStyle: NSParagraphStyle? = nil
    ) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        if let paragraphStyle {
            attrs[.paragraphStyle] = paragraphStyle
        }
        let attributed = NSMutableAttributedString(string: text, attributes: attrs)
        for range in matchRanges(of: query, in: text) {
            attributed.addAttribute(.backgroundColor, value: highlightBackground, range: range)
        }
        return attributed
    }
}
