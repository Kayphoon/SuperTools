import AppKit

/// The trust list on the settings page: one checkbox per app, scrolling once it
/// outgrows its fixed height.
@MainActor
final class OverrideAppListView: NSScrollView {
    private final class FlippedStack: NSStackView {
        override var isFlipped: Bool { true }
    }

    var onToggle: ((_ id: String, _ isTrusted: Bool) -> Void)?
    private let stack = FlippedStack()
    private var shown: [ProtectionOverrideState.App]?

    init(height: CGFloat) {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        documentView = stack
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ apps: [ProtectionOverrideState.App]) {
        guard apps != shown else { return }
        shown = apps
        for view in stack.arrangedSubviews { view.removeFromSuperview() }
        guard !apps.isEmpty else {
            let empty = NSTextField(labelWithString: "还没有 App 用过这项权限。")
            empty.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            empty.textColor = .secondaryLabelColor
            stack.addArrangedSubview(empty)
            return
        }
        for app in apps {
            let box = NSButton(checkboxWithTitle: app.name, target: self, action: #selector(toggled(_:)))
            box.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            box.state = app.isTrusted ? .on : .off
            box.identifier = NSUserInterfaceItemIdentifier(app.id)
            box.setAccessibilityIdentifier("protection.app.\(app.id)")
            // Two apps can share a name; the id tells them apart.
            box.toolTip = app.id
            stack.addArrangedSubview(box)
        }
    }

    @objc private func toggled(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let isTrusted = sender.state == .on
        // What is on screen now, so an accepted change does not rebuild the list
        // under the pointer and a refused one does.
        shown = shown?.map { $0.id == id ? .init(id: id, name: $0.name, isTrusted: isTrusted) : $0 }
        onToggle?(id, isTrusted)
    }
}
