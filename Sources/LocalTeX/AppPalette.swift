import AppKit

enum AppPalette {
    // Warm paper in light mode, slate in dark mode. Only the canvas around the PDF is tinted.
    static let window = adaptive(0xf9f5ef, 0x232730)
    static let titleBar = adaptive(0xfffcf7, 0x1d2028)
    static let titleBarRule = adaptive(0xdad2c7, 0x424955, highContrast: (0xa29587, 0x78869b))
    static let chrome = adaptive(0xf3eee6, 0x292e38)
    static let sidebarTint = adaptive(0xf8f4ec, 0x242933, opacity: 0.88)
    static let editor = adaptive(0xfffcf6, 0x20242c)
    static let gutter = editor
    static let preview = adaptive(0xebe5dd, 0x191d25)
    static let statusBar = adaptive(0xfaf6ef, 0x242831)

    static let text = adaptive(0x373332, 0xd7dde9)
    static let secondaryText = adaptive(0x635a53, 0xb2bdd0)
    static let mutedText = adaptive(0x776c63, 0x94a2b9, highContrast: (0x53483d, 0xc0cbde))
    static let disabledText = adaptive(0xaaa095, 0x758198)
    static let rule = adaptive(0xe0d9cf, 0x393f4c, highContrast: (0xa99d90, 0x77859b))
    static let control = adaptive(0xece4d9, 0x353d4c)
    static let hover = adaptive(0xefe6db, 0x394355)
    static let field = adaptive(0xf6f1e9, 0x2b303c)
    static let raised = adaptive(0xfffdf9, 0x343c4a)

    static let accent = adaptive(0x9d4729, 0x9dbfff, highContrast: (0x76351a, 0xd0e1ff))
    static let accentSurface = adaptive(0xf6dfcf, 0x334766)
    static let action = adaptive(0xb15332, 0x496fb5, highContrast: (0x893816, 0x355ca5))
    static let actionHover = adaptive(0x9f4627, 0x4569ad)
    static let actionPressed = adaptive(0x87391f, 0x3b61a9)
    static let actionText = NSColor.white
    static let selection = adaptive(0xf8d9bf, 0x394f73, highContrast: (0xf4c39e, 0x536b8c))
    static let inactiveSelection = adaptive(0xf3e1d2, 0x323f56, highContrast: (0xf2ceaf, 0x485e7e))
    static let selectionText = adaptive(0x572e1c, 0xe6efff)
    static let currentLine = adaptive(0xfaf0e3, 0x2a3343)
    static let lineMarker = adaptive(0xc77b53, 0x85aaf0)
    static let folderTint = adaptive(0xc38a56, 0x88acec)

    static let syntaxCommand = adaptive(0x795080, 0x91b8ff)
    static let syntaxComment = adaptive(0x7b7061, 0x99a6bc)
    static let syntaxMath = adaptive(0x9d4c26, 0xedb38a)
    static let syntaxArgument = adaptive(0x526286, 0xc6a6f3)
    static let success = accent
    static let warning = adaptive(0x885918, 0xe0b37e)
    static let error = adaptive(0xb04151, 0xf298a1)

    static let pdfLightHighlight = (fill: rgb(0xe8a86a, opacity: 0.36), accent: rgb(0xab5528, opacity: 1))
    static let pdfDarkHighlight = (fill: rgb(0x7cabf0, opacity: 0.34), accent: rgb(0x9ac5ff, opacity: 1))

    private static func adaptive(_ light: UInt32, _ dark: UInt32, opacity: CGFloat = 1,
                                 highContrast: (UInt32, UInt32)? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua,
                                               .darkAqua, .aqua]) {
            case .accessibilityHighContrastDarkAqua: rgb(highContrast?.1 ?? dark, opacity: opacity)
            case .accessibilityHighContrastAqua: rgb(highContrast?.0 ?? light, opacity: opacity)
            case .darkAqua: rgb(dark, opacity: opacity)
            default: rgb(light, opacity: opacity)
            }
        }
    }

    private static func rgb(_ value: UInt32, opacity: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xff) / 255,
                green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255,
                alpha: opacity)
    }
}
