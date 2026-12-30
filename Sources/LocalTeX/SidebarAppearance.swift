import AppKit

@MainActor
enum SidebarAppearance {
    static let listInset: CGFloat = 6

    static func header(_ title: String, buttons: [NSButton] = []) -> NSView {
        let header = WorkspaceSurface(AppPalette.chrome)
        let rule = WorkspaceSurface(AppPalette.rule)
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = AppPalette.text
        for child in [label, rule] {
            child.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(child)
        }
        NSLayoutConstraint.activate([
            header.heightAnchor.constraint(equalToConstant: FileTabStrip.height),
            label.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
            label.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            rule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1)
        ])
        if !buttons.isEmpty {
            let actions = NSStackView(views: buttons)
            actions.spacing = 3
            actions.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(actions)
            NSLayoutConstraint.activate([
                actions.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 6),
                actions.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -9),
                actions.centerYAnchor.constraint(equalTo: header.centerYAnchor)
            ])
        }
        return header
    }

    static func configure(_ outline: NSOutlineView, in scroll: NSScrollView) {
        outline.headerView = nil
        outline.style = .fullWidth
        outline.rowSizeStyle = .custom
        outline.rowHeight = 26
        outline.intercellSpacing = NSSize(width: 3, height: 1)
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        outline.frame = scroll.contentView.bounds
        outline.autoresizingMask = .width
        scroll.documentView = outline
    }
}

final class PaletteSelectionRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    private var sidebar = false
    private var hovered = false {
        didSet { if oldValue != hovered { needsDisplay = true } }
    }

    static func reusable(in table: NSTableView, sidebar: Bool = false) -> NSTableRowView {
        let identifier = NSUserInterfaceItemIdentifier(sidebar ? "SidebarRow" : "PaletteSelectionRow")
        if let row = table.makeView(withIdentifier: identifier, owner: nil) as? PaletteSelectionRow {
            return row
        }
        let row = PaletteSelectionRow()
        row.identifier = identifier
        if sidebar {
            row.sidebar = true
            row.addTrackingArea(NSTrackingArea(rect: .zero,
                options: [.activeInKeyWindow, .mouseEnteredAndExited, .inVisibleRect], owner: row, userInfo: nil))
        }
        return row
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovered = false
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private var backgroundPath: NSBezierPath {
        let rect = bounds.insetBy(dx: sidebar ? 1 : 2, dy: 1)
        let radius: CGFloat = sidebar ? 6 : 5
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard sidebar, hovered, !isSelected else { return }
        AppPalette.hover.withAlphaComponent(0.55).setFill()
        backgroundPath.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let fill = isEmphasized ? AppPalette.selection : AppPalette.inactiveSelection
        fill.setFill()
        backgroundPath.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

class SidebarTextCell: NSTableCellView {
    override func layout() {
        super.layout()
        guard let label = textField else { return }
        let hint = label.intrinsicContentSize.width > label.bounds.width + 0.5 ? label.stringValue : nil
        if toolTip != hint { toolTip = hint }
    }
}
