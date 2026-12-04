import AppKit

/// A static accessory for the manual DSH wallet flow. The drawings are
/// illustrative, not controls, and do not read or show any wallet values.
final class DSHWalletGuideView: NSView {
    private let heading = NSTextField(labelWithString: L("dsh.manualTitle"))
    private let expiry = NSTextField(wrappingLabelWithString: L("dsh.expiryHint"))
    private let steps: [Step] = [
        Step(number: 1, title: L("dsh.addPlugin"), detail: L("dsh.addPluginHint")),
        Step(number: 2, title: L("dsh.snapshot"), detail: L("dsh.snapshotHint")),
        Step(number: 3, title: L("dsh.view"),
             detail: L("dsh.viewHint"))
    ]

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 385, height: 230) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        expiry.font = .systemFont(ofSize: 11)
        expiry.textColor = .secondaryLabelColor
        addSubview(heading)
        steps.forEach { addSubview($0) }
        addSubview(expiry)
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("This accessory is programmatic") }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width)
        heading.frame = NSRect(x: 0, y: 0, width: width, height: 23)
        for (index, step) in steps.enumerated() {
            step.frame = NSRect(x: 0, y: 29 + CGFloat(index) * 57, width: width, height: 53)
        }
        expiry.frame = NSRect(x: 0, y: 205, width: width, height: 25)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        steps.forEach { $0.diagram.needsDisplay = true }
    }

    private final class Step: NSView {
        private let title: NSTextField
        private let detail: NSTextField
        let diagram: Diagram

        override var isFlipped: Bool { true }

        init(number: Int, title: String, detail: String) {
            self.title = NSTextField(labelWithString: "\(number). \(title)")
            self.detail = NSTextField(wrappingLabelWithString: detail)
            diagram = Diagram(kind: number)
            super.init(frame: .zero)
            self.title.font = .systemFont(ofSize: 12, weight: .semibold)
            self.detail.font = .systemFont(ofSize: 11)
            self.detail.textColor = .secondaryLabelColor
            addSubview(diagram)
            addSubview(self.title)
            addSubview(self.detail)
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
            setAccessibilityLabel(L("dsh.step", String(number), title, detail.replacingOccurrences(of: "\n", with: " ")))
            // Expose one spoken step rather than repeating the illustration and labels.
            self.title.setAccessibilityElement(false)
            self.detail.setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("This step is programmatic") }

        override func layout() {
            super.layout()
            let diagramWidth = min(116, max(0, bounds.width * 0.31))
            diagram.frame = NSRect(x: 0, y: 0, width: diagramWidth, height: 49)
            let x = diagramWidth + 12
            let width = max(0, bounds.width - x)
            title.frame = NSRect(x: x, y: 0, width: width, height: 17)
            detail.frame = NSRect(x: x, y: 18, width: width, height: 35)
        }
    }

    /// Stylized views of the three interaction points, drawn using semantic
    /// colors and local SF Symbols. These do not depict a specific DSH build.
    private final class Diagram: NSView {
        private let kind: Int
        override var isFlipped: Bool { true }

        init(kind: Int) {
            self.kind = kind
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("This illustration is programmatic") }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard bounds.width >= 75 else { return }
            let plate = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.controlBackgroundColor.setFill()
            plate.fill()
            NSColor.separatorColor.setStroke()
            plate.stroke()
            switch kind {
            case 1:
                symbol("sidebar.left", at: NSRect(x: 8, y: 8, width: 11, height: 11))
                label(L("dsh.plugins"), x: 24, y: 7, size: 10)
                pill(x: 8, y: 24, width: bounds.width - 16)
                symbol("plus", at: NSRect(x: 14, y: 28, width: 9, height: 9))
                label(L("dsh.add"), x: 28, y: 25, size: 10)
            case 2:
                symbol("terminal", at: NSRect(x: 8, y: 7, width: 12, height: 12))
                label(L("dsh.input"), x: 25, y: 7, size: 10)
                pill(x: 5, y: 24, width: bounds.width - 10)
                label("/tokenviewer-wallet", x: 9, y: 26, size: min(8.4, (bounds.width - 16) / 12), mono: true)
            default:
                symbol("gearshape", at: NSRect(x: 8, y: 7, width: 12, height: 12))
                label("TokenViewer", x: 25, y: 7, size: 10)
                pill(x: 8, y: 24, width: bounds.width - 16)
                symbol("list.bullet.rectangle", at: NSRect(x: 14, y: 27, width: 12, height: 11))
                label(L("common.quota"), x: 31, y: 25, size: 10)
            }
        }

        private func pill(x: CGFloat, y: CGFloat, width: CGFloat) {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: 17), xRadius: 4, yRadius: 4).fill()
        }

        private func label(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, mono: Bool = false) {
            let font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .medium) : .systemFont(ofSize: size)
            (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
                .font: font, .foregroundColor: NSColor.labelColor
            ])
        }

        private func symbol(_ name: String, at rect: NSRect) {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.labelColor])) else { return }
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }
}
