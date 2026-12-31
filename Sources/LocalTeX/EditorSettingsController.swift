import AppKit

@MainActor
struct EditorTypography: Equatable {
    let family: String?
    let size: Int
    let lineHeight: Int

    static let sizeRange = 8...48
    static let lineHeightRange = 100...220
    static let defaults = Self(family: nil, size: 14, lineHeight: 120)
    static let didChange = Notification.Name("LocalTeXEditorTypographyChanged")
    private static let preferenceKey = "EditorTypography"

    static var current: Self {
        let values = UserDefaults.standard.dictionary(forKey: preferenceKey)
        return Self(
            family: values?["family"] as? String,
            size: Self.clamp(values?["size"] as? Int ?? defaults.size, to: sizeRange),
            lineHeight: Self.clamp(values?["lineHeight"] as? Int ?? defaults.lineHeight, to: lineHeightRange)
        )
    }

    var font: NSFont {
        if let family,
           let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: CGFloat(size)) {
            return font
        }
        return .monospacedSystemFont(ofSize: CGFloat(size), weight: .regular)
    }

    func save() {
        let validatedSize = Self.clamp(size, to: Self.sizeRange)
        let validatedHeight = Self.clamp(lineHeight, to: Self.lineHeightRange)
        let preference = Self(family: family, size: validatedSize, lineHeight: validatedHeight)
        guard preference != Self.current else { return }
        var values: [String: Any] = ["size": validatedSize, "lineHeight": validatedHeight]
        values["family"] = family
        UserDefaults.standard.set(values, forKey: Self.preferenceKey)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

@MainActor
struct EditorAutosaveSettings: Equatable {
    let enabled: Bool
    let delayMilliseconds: Int

    static let minimumDelay = 1000
    static let defaults = Self(enabled: true, delayMilliseconds: minimumDelay)
    static let didChange = Notification.Name("LocalTeXEditorAutosaveChanged")
    private static let preferenceKey = "EditorAutosave"

    static var current: Self {
        let values = UserDefaults.standard.dictionary(forKey: preferenceKey)
        return Self(
            enabled: values?["enabled"] as? Bool ?? defaults.enabled,
            delayMilliseconds: max(minimumDelay, values?["delayMilliseconds"] as? Int ?? defaults.delayMilliseconds)
        )
    }

    func save() {
        let delay = max(Self.minimumDelay, delayMilliseconds)
        guard Self(enabled: enabled, delayMilliseconds: delay) != Self.current else { return }
        UserDefaults.standard.set(["enabled": enabled, "delayMilliseconds": delay], forKey: Self.preferenceKey)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

@MainActor
final class EditorSettingsController: NSWindowController, NSComboBoxDelegate, NSComboBoxDataSource, NSWindowDelegate {
    private let appearancePicker = NSSegmentedControl(labels: AppAppearance.allCases.map(\.rawValue),
                                                      trackingMode: .selectOne, target: nil, action: nil)
    private let fontPicker = NSComboBox()
    private let fontNames = ["System Monospace"] + NSFontManager.shared.availableFontFamilies
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    private let sizeField = NSTextField()
    private let sizeStepper = NSStepper()
    private let heightField = NSTextField()
    private let heightStepper = NSStepper()
    private let preview = SourceEditorController()
    private let autosaveToggle = NSSwitch()
    private let autosaveDelay = NSTextField()
    private let delayLabel = NSTextField(labelWithString: "Delay after typing")
    private let delayHint = NSTextField(labelWithString: "Minimum \(EditorAutosaveSettings.minimumDelay) ms")
    private let delayUnit = NSTextField(labelWithString: "ms")

    init() {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "\(AppIdentity.displayName) Settings"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = AppPalette.window
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)
        window.delegate = self
        let content = makeContent()
        window.setContentSize(content.fittingSize)
        window.contentView = content
        window.initialFirstResponder = appearancePicker
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    override func showWindow(_ sender: Any?) {
        if window?.isVisible != true {
            refreshAppearance()
            refreshTypography()
            refreshAutosave()
        }
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func windowWillClose(_ notification: Notification) {
        window?.makeFirstResponder(nil)
    }

    private func makeContent() -> NSView {
        appearancePicker.target = self
        appearancePicker.action = #selector(changeAppearance(_:))
        appearancePicker.selectedSegmentBezelColor = AppPalette.action
        appearancePicker.setAccessibilityIdentifier("SettingsAppearance")
        appearancePicker.setAccessibilityLabel("Appearance")
        for (index, mode) in AppAppearance.allCases.enumerated() {
            let symbol = switch mode {
            case .system: "desktopcomputer"
            case .light: "sun.max"
            case .dark: "moon"
            }
            appearancePicker.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), forSegment: index)
            appearancePicker.setWidth(90, forSegment: index)
        }

        fontPicker.usesDataSource = true
        fontPicker.dataSource = self
        fontPicker.delegate = self
        fontPicker.isEditable = true
        fontPicker.completes = true
        fontPicker.numberOfVisibleItems = 10
        fontPicker.placeholderString = "Type or choose a font"
        fontPicker.toolTip = "Type a font name or choose one from the list"
        fontPicker.textColor = AppPalette.text
        fontPicker.target = self
        fontPicker.action = #selector(updateTypography(_:))
        fontPicker.setAccessibilityLabel("Font family")
        fontPicker.setAccessibilityIdentifier("SettingsFont")
        fontPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let size = numberRow(sizeField, stepper: sizeStepper, id: "SettingsSize", label: "Font size",
                             unit: "pt", range: EditorTypography.sizeRange, increment: 1)
        let height = numberRow(heightField, stepper: heightStepper, id: "SettingsHeight", label: "Line height",
                               unit: "%", range: EditorTypography.lineHeightRange, increment: 5)
        let metrics = row(size, height)
        metrics.distribution = .fillEqually
        metrics.spacing = 48

        autosaveToggle.target = self
        autosaveToggle.action = #selector(updateAutosave(_:))
        autosaveToggle.setAccessibilityLabel("Autosave")
        autosaveToggle.setAccessibilityIdentifier("SettingsAutosave")
        configureField(autosaveDelay, id: "SettingsDelay", label: "Autosave delay in milliseconds",
                       width: 76, action: #selector(updateAutosave(_:)))
        delayHint.font = .systemFont(ofSize: 11)
        let delayRow = row(delayLabel, NSView(), delayHint, autosaveDelay, delayUnit)
        delayRow.setCustomSpacing(14, after: delayHint)

        let reset = NSButton(title: "Restore Defaults", target: self, action: #selector(resetSettings(_:)))
        reset.setAccessibilityIdentifier("SettingsReset")
        reset.toolTip = "Restore the system appearance, default editor font and autosave settings"
        reset.image = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: nil)
        reset.imagePosition = .imageLeading
        reset.isBordered = false
        reset.contentTintColor = AppPalette.secondaryText
        let done = NSButton(title: "Done", target: window, action: #selector(NSWindow.performClose(_:)))
        done.setAccessibilityIdentifier("SettingsDone")
        done.keyEquivalent = "\r"
        done.bezelColor = AppPalette.action
        done.widthAnchor.constraint(equalToConstant: 82).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        let inset: CGFloat = 24
        stack.edgeInsets = NSEdgeInsets(top: 18, left: inset, bottom: 20, right: inset)
        stack.widthAnchor.constraint(equalToConstant: 504).isActive = true
        func add(_ view: NSView, gap: CGFloat = 12) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset).isActive = true
            stack.setCustomSpacing(gap, after: view)
        }
        func separator() {
            let rule = WorkspaceSurface(AppPalette.rule)
            rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            add(rule, gap: 16)
        }

        add(row(heading("Appearance", "circle.lefthalf.filled"), NSView(), appearancePicker), gap: 18)
        separator()
        add(heading("Editor", "textformat"))
        add(row(label("Font family"), NSView(), fontPicker))
        fontPicker.widthAnchor.constraint(equalTo: appearancePicker.widthAnchor).isActive = true
        add(metrics, gap: 14)
        add(makePreview(), gap: 18)
        separator()
        add(row(heading("Autosave", "clock.arrow.circlepath"), NSView(), autosaveToggle))
        add(delayRow, gap: 18)
        separator()
        add(row(reset, NSView(), done))
        return stack
    }

    private func makePreview() -> NSView {
        preview.source = #"""
        \section{Ocean waves}
        Wave speed is $c = \sqrt{g/k}$.
        See \cite{stokes1847} for details.
        """#
        let scroll = preview.view
        if let text = (scroll as? NSScrollView)?.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = false
            text.usesFindBar = false
            text.setAccessibilityLabel("Editor preview")
        }
        let frame = WorkspaceSurface(AppPalette.rule, radius: 10)
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        frame.addSubview(scroll)
        NSLayoutConstraint.activate([
            frame.heightAnchor.constraint(equalToConstant: 96),
            scroll.leadingAnchor.constraint(equalTo: frame.leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: frame.trailingAnchor, constant: -1),
            scroll.topAnchor.constraint(equalTo: frame.topAnchor, constant: 1),
            scroll.bottomAnchor.constraint(equalTo: frame.bottomAnchor, constant: -1)
        ])
        return frame
    }

    private func label(_ title: String, color: NSColor = AppPalette.text) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.textColor = color
        return field
    }

    private func heading(_ title: String, _ symbol: String) -> NSStackView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = AppPalette.accent
        icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let name = label(title)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        return row(icon, name)
    }

    private func row(_ views: NSView...) -> NSStackView {
        let row = NSStackView(views: views)
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func configureField(_ field: NSTextField, id: String, label: String, width: CGFloat, action: Selector) {
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.textColor = AppPalette.text
        field.target = self
        field.action = action
        field.delegate = self
        field.setAccessibilityIdentifier(id)
        field.setAccessibilityLabel(label)
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func numberRow(_ field: NSTextField, stepper: NSStepper, id: String, label title: String, unit: String,
                           range: ClosedRange<Int>, increment: Double) -> NSView {
        configureField(field, id: id, label: title, width: 54, action: #selector(updateTypography(_:)))
        field.toolTip = "\(range.lowerBound)–\(range.upperBound) \(unit)"
        stepper.minValue = Double(range.lowerBound)
        stepper.maxValue = Double(range.upperBound)
        stepper.increment = increment
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(updateTypography(_:))
        stepper.setAccessibilityLabel(title)
        stepper.setAccessibilityIdentifier(id + "Stepper")
        let controls = row(field, stepper, label(unit, color: AppPalette.secondaryText))
        controls.spacing = 5
        return row(label(title), NSView(), controls)
    }

    func refreshAppearance() {
        appearancePicker.selectedSegment = AppAppearance.allCases.firstIndex(of: .current) ?? 0
    }

    @objc private func changeAppearance(_ sender: NSSegmentedControl) {
        guard AppAppearance.allCases.indices.contains(sender.selectedSegment) else { return }
        AppAppearance.allCases[sender.selectedSegment].apply()
    }

    func numberOfItems(in comboBox: NSComboBox) -> Int { fontNames.count }

    func comboBox(_ comboBox: NSComboBox, objectValueForItemAt index: Int) -> Any? {
        fontNames[index]
    }

    func comboBox(_ comboBox: NSComboBox, indexOfItemWithStringValue value: String) -> Int {
        fontIndex(for: value) ?? NSNotFound
    }

    func comboBox(_ comboBox: NSComboBox, completedString prefix: String) -> String? {
        guard !prefix.isEmpty else { return nil }
        return fontNames.first { $0.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil }
    }

    func comboBoxWillDismiss(_ notification: Notification) {
        // AppKit updates the field after selectionDidChange and may keep it focused.
        guard fontPicker.indexOfSelectedItem >= 0 else { return }
        updateTypography(fontPicker)
    }

    private func fontIndex(for value: String) -> Int? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return fontNames.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func refreshTypography() {
        let typography = EditorTypography.current
        let index = typography.family.flatMap(fontIndex(for:)) ?? 0
        fontPicker.selectItem(at: index)
        fontPicker.stringValue = fontNames[index]
        sizeField.integerValue = typography.size
        sizeStepper.integerValue = typography.size
        heightField.integerValue = typography.lineHeight
        heightStepper.integerValue = typography.lineHeight
    }

    private func refreshAutosave() {
        let autosave = EditorAutosaveSettings.current
        autosaveToggle.state = autosave.enabled ? .on : .off
        autosaveDelay.stringValue = String(autosave.delayMilliseconds)
        autosaveDelay.isEnabled = autosave.enabled
        delayLabel.textColor = autosave.enabled ? AppPalette.text : AppPalette.disabledText
        delayHint.textColor = autosave.enabled ? AppPalette.mutedText : AppPalette.disabledText
        delayUnit.textColor = autosave.enabled ? AppPalette.secondaryText : AppPalette.disabledText
    }

    private func typography(from sender: NSControl) -> EditorTypography {
        let current = EditorTypography.current
        let size = sender === sizeStepper ? sizeStepper.integerValue
            : Int(sizeField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? current.size
        let height = sender === heightStepper ? heightStepper.integerValue
            : Int(heightField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? current.lineHeight
        var family = current.family
        if sender === fontPicker, let index = fontIndex(for: fontPicker.stringValue) {
            family = index == 0 ? nil : fontNames[index]
        }
        return EditorTypography(family: family, size: size, lineHeight: height)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField,
              field === fontPicker || field === sizeField || field === heightField else { return }
        // Only the sample follows uncommitted input. Keep open documents stable while typing.
        let draft = typography(from: field)
        guard EditorTypography.sizeRange.contains(draft.size),
              EditorTypography.lineHeightRange.contains(draft.lineHeight) else { return }
        preview.applyTypography(draft)
    }

    @objc private func updateTypography(_ sender: NSControl) {
        let previous = EditorTypography.current
        typography(from: sender).save()
        refreshTypography()
        // Unchanged or rejected input does not send a typography notification.
        if previous == .current { preview.applyTypography(previous) }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            if field === autosaveDelay { updateAutosave(field) }
            else { updateTypography(field) }
        }
    }

    @objc private func updateAutosave(_ sender: NSControl) {
        let delay = Int(autosaveDelay.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? EditorAutosaveSettings.current.delayMilliseconds
        EditorAutosaveSettings(enabled: autosaveToggle.state == .on, delayMilliseconds: delay).save()
        refreshAutosave()
    }

    @objc private func resetSettings(_ sender: Any?) {
        window?.makeFirstResponder(nil)
        AppAppearance.system.apply()
        EditorTypography.defaults.save()
        EditorAutosaveSettings.defaults.save()
        refreshAppearance()
        refreshTypography()
        refreshAutosave()
    }
}
