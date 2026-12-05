import AppKit

/// The host retains one session outside the document rebuilt during a quota
/// refresh. Only admitted local history feeds the chart.
@MainActor
final class UsageHistorySession {
    private(set) var selection: UsageHistorySelection
    private var snapshot: UsageHistorySnapshot?
    private var pendingFocusRestore = false
    private(set) var emptyState: UsageHistoryEmptyState = .unsupported
    lazy var view: UsageHistoryView = UsageHistoryView(session: self)

    init(snapshot: UsageHistorySnapshot? = nil, selection: UsageHistorySelection = .init()) {
        self.snapshot = snapshot
        self.selection = UsageHistoryPresentation(snapshot: snapshot, state: selection).state
    }

    var presentation: UsageHistoryPresentation { UsageHistoryPresentation(snapshot: snapshot, state: selection) }

    func update(snapshot: UsageHistorySnapshot?) {
        self.snapshot = snapshot
        selection = presentation.state
        view.refresh()
    }

    func setEmptyState(_ state: UsageHistoryEmptyState) {
        guard state != emptyState else { return }
        emptyState = state
        view.refresh()
    }

    func change(_ update: (inout UsageHistorySelection) -> Void) {
        update(&selection)
        selection = presentation.state
        view.refresh()
    }

    func selectDay(_ index: Int) {
        var projection = presentation
        projection.select(index)
        let date = projection.state.selectedDate
        if date != selection.selectedDate { change { $0.selectedDate = date } }
    }

    @discardableResult func step(_ delta: Int) -> Bool {
        var projection = presentation
        projection.step(delta)
        let date = projection.state.selectedDate
        guard date != selection.selectedDate else { return false }
        change { $0.selectedDate = date }
        return true
    }

    func captureFocusForReparenting() {
        guard let focus = view.currentFocus else { return }
        selection.focus = focus
        pendingFocusRestore = true
    }

    func restoreFocusAfterReparenting() {
        guard pendingFocusRestore, let focus = selection.focus, let window = view.window else { return }
        pendingFocusRestore = false
        let responder = window.firstResponder
        // A document swap may leave the window as first responder, but never
        // displace a control that gained focus outside the chart.
        if responder == nil || responder === window || responder === window.contentView || view.currentFocus != nil {
            _ = window.makeFirstResponder(view.responder(for: focus))
        }
    }
}

@MainActor
private final class UsageHistoryRangeControl: NSSegmentedControl {
    // Keep native focus, key handling and accessibility. Draw the labels
    // with semantic contrast even in a non-key status popover, where the
    // native selected bezel can disappear while its text stays white.
    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width / CGFloat(segmentCount)
        guard width > 0 else { return }
        NSColor.quaternaryLabelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        for index in 0..<segmentCount {
            let rect = CGRect(x: CGFloat(index) * width, y: 0, width: width, height: bounds.height)
            let selected = selectedSegment == index
            if selected {
                NSColor.controlAccentColor.withAlphaComponent(0.24).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4).fill()
            }
            let label = (label(forSegment: index) ?? "") as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: selected ? .semibold : .regular),
                .foregroundColor: isEnabled(forSegment: index) ? NSColor.labelColor : NSColor.disabledControlTextColor
            ]
            let size = label.size(withAttributes: attributes)
            label.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
    }
}

@MainActor
final class UsageHistoryView: NSView {
    static let height: CGFloat = 242
    static let chartHeight: CGFloat = 132
    private static let amountHeight: CGFloat = 62
    private weak var session: UsageHistorySession?
    let chart: UsageHistoryChart
    private let ranges = UsageHistoryRangeControl(labels: [UsageHistoryView.t("history.range.7", "7 天"), UsageHistoryView.t("history.range.30", "30 天")],
                                                   trackingMode: .selectOne, target: nil, action: nil)
    private let amountScroll = NSScrollView()
    private let amountDocument = AmountDocument()
    private var rows: [AmountRow] = []

    init(session: UsageHistorySession) {
        self.session = session
        chart = UsageHistoryChart(session: session)
        super.init(frame: .zero)
        ranges.controlSize = .small
        ranges.segmentStyle = .roundRect
        ranges.setAccessibilityLabel(Self.t("history.range", "日期范围"))
        ranges.target = self
        ranges.action = #selector(rangeChanged)
        addSubview(ranges)
        addSubview(chart)
        amountScroll.drawsBackground = false
        amountScroll.scrollerStyle = .overlay
        amountScroll.documentView = amountDocument
        addSubview(amountScroll)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Usage history is programmatic") }
    override var isFlipped: Bool { true }

    private static func t(_ key: String, _ value: String) -> String { UsageHistoryLabel.localized(key, value) }

    override func layout() {
        super.layout()
        let width = bounds.width
        ranges.frame = CGRect(x: 4, y: 0, width: min(126, max(0, width - 8)), height: 22)
        for index in 0..<ranges.segmentCount { ranges.setWidth(ranges.bounds.width / 2, forSegment: index) }
        chart.frame = CGRect(x: 0, y: 28, width: width, height: chart.height(for: width))
        amountScroll.frame = CGRect(x: 4, y: chart.frame.maxY + 2, width: max(0, width - 8), height: Self.amountHeight)
        let rowWidth = amountScroll.contentSize.width
        var y: CGFloat = 0
        for row in rows {
            let height = row.height(for: rowWidth)
            row.frame = CGRect(x: 0, y: y, width: rowWidth, height: height)
            y += height
        }
        amountDocument.frame = CGRect(x: 0, y: 0, width: rowWidth, height: y)
        amountScroll.hasVerticalScroller = y > Self.amountHeight
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.session?.restoreFocusAfterReparenting() } }
    }

    var currentFocus: UsageHistoryFocus? {
        let first = window?.firstResponder
        if first === chart { return .chart }
        if first === ranges { return .range }
        return nil
    }

    func responder(for focus: UsageHistoryFocus) -> NSView {
        // Legacy style/filter focus has no corresponding production control.
        focus == .range ? ranges : chart
    }

    func refresh() {
        guard let session else { return }
        let projection = session.presentation
        ranges.selectedSegment = projection.state.range == .week ? 0 : 1
        // Keep the selected preference through a transient empty report.
        ranges.setEnabled(projection.rangeAvailable, forSegment: 1)
        ranges.needsDisplay = true
        chart.refresh(projection, emptyState: session.emptyState)
        setAmounts(projection.selectedAgentDay?.agents ?? [], projection: projection)
    }

    private func setAmounts(_ amounts: [UsageHistoryPresentation.AgentAmount], projection: UsageHistoryPresentation) {
        rows.forEach { $0.removeFromSuperview() }
        rows = amounts.map { amount in
            let row = AmountRow(amount: amount, spokenAmount: projection.tokenText(amount.tokens),
                                color: UsageHistoryChart.color(amount.agent.id, in: projection.enabledProviders))
            amountDocument.addSubview(row)
            return row
        }
        amountScroll.isHidden = rows.isEmpty
        amountScroll.contentView.scroll(to: .zero)
        needsLayout = true
    }

    @objc private func rangeChanged() {
        session?.change { $0.range = ranges.selectedSegment == 0 ? .week : .month }
    }

    private final class AmountDocument: NSView {
        override var isFlipped: Bool { true }
    }

    @MainActor
    private final class AmountRow: NSView {
        private let name: NSTextField
        private let value: NSTextField
        private let coverage: NSTextField
        private let color: NSColor

        init(amount: UsageHistoryPresentation.AgentAmount, spokenAmount: String, color: NSColor) {
            name = NSTextField(labelWithString: amount.agent.label)
            let missing = amount.status == .unavailable ? amount.status.text : UsageHistoryView.t("history.amount.notRead", "未读到")
            value = NSTextField(labelWithString: amount.tokens.map { $0.formatted(.number.locale(AppLocalization.current.locale)) } ?? missing)
            coverage = NSTextField(labelWithString: amount.tokens != nil && amount.status == .partial
                                   ? UsageHistoryView.t("history.amount.partial", "部分") : "")
            self.color = color
            super.init(frame: .zero)
            for field in [name, self.value, self.coverage] {
                field.lineBreakMode = .byTruncatingTail
                field.setAccessibilityElement(false)
                addSubview(field)
            }
            name.font = .systemFont(ofSize: 12)
            self.value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            if amount.tokens == nil { self.value.textColor = .secondaryLabelColor }
            self.value.alignment = .right
            self.coverage.font = .systemFont(ofSize: 11)
            self.coverage.textColor = .secondaryLabelColor
            self.coverage.alignment = .right
            setAccessibilityElement(true)
            setAccessibilityLabel([amount.agent.label, spokenAmount, amount.status.text].joined(separator: ", "))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("Agent rows are programmatic") }
        override var isFlipped: Bool { true }

        override func layout() {
            super.layout()
            let width = bounds.width
            let coverageWidth = coverage.stringValue.isEmpty ? 0 : min(measured(coverage) + 6, width * 0.24)
            let wraps = height(for: width) > 26
            let valueWidth = min(measured(value), max(0, width - (wraps ? 0 : coverageWidth + 18)))
            let valueStart = width - valueWidth
            let coverageStart = (wraps ? width : valueStart) - coverageWidth
            name.frame = CGRect(x: 13, y: 5, width: max(0, coverageStart - 19), height: 17)
            value.frame = CGRect(x: valueStart, y: wraps ? 22 : 5, width: valueWidth, height: 17)
            coverage.frame = CGRect(x: max(0, coverageStart), y: 6, width: max(0, coverageWidth - 5), height: 16)
        }

        /// Only exceptionally wide counts take a second line. Reserve some
        /// room for the source name instead of showing an illegible fragment.
        func height(for width: CGFloat) -> CGFloat {
            let nameRoom = min(74, measured(name))
            let coverageRoom = coverage.stringValue.isEmpty ? 0 : measured(coverage) + 6
            return 19 + nameRoom + coverageRoom + measured(value) > width ? 43 : 26
        }

        private func measured(_ field: NSTextField) -> CGFloat {
            guard !field.stringValue.isEmpty else { return 0 }
            return ceil((field.stringValue as NSString).size(withAttributes: [.font: field.font!]).width) + 6
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            NSColor.separatorColor.setFill()
            CGRect(x: 0, y: 0, width: bounds.width, height: 0.5).fill()
            color.setFill()
            NSBezierPath(roundedRect: CGRect(x: 0, y: 9, width: 8, height: 8), xRadius: 2, yRadius: 2).fill()
        }
    }
}

/// Production always draws stacked bars. Pointer selection is explicit
/// (click), and keyboard and accessibility actions use the same day index.
@MainActor
final class UsageHistoryChart: NSView {
    private weak var session: UsageHistorySession?
    private var projection: UsageHistoryPresentation
    private var points: [UsageHistoryPresentation.AgentPoint] = []
    private var emptyState: UsageHistoryEmptyState = .unsupported
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !points.isEmpty }

    init(session: UsageHistorySession) {
        self.session = session
        projection = session.presentation
        super.init(frame: .zero)
        setAccessibilityElement(true)
        refresh(projection, emptyState: session.emptyState)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Usage chart is programmatic") }

    func refresh(_ projection: UsageHistoryPresentation, emptyState: UsageHistoryEmptyState) {
        let previousValue = accessibilityValue() as? String
        self.projection = projection
        self.emptyState = emptyState
        points = projection.agentPoints
        let detail = projection.agentAccessibilityValue(emptyState: emptyState)
        setAccessibilityRole(points.isEmpty ? .staticText : .slider)
        setAccessibilityLabel(points.isEmpty ? nil : UsageHistoryLabel.localized("history.date", "用量日期"))
        setAccessibilityValue(detail)
        toolTip = detail
        needsDisplay = true
        if previousValue != detail, window?.firstResponder === self { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    override func mouseDown(with event: NSEvent) {
        guard !points.isEmpty else { return }
        window?.makeFirstResponder(self)
        select(at: convert(event.locationInWindow, from: nil))
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 126: _ = accessibilityPerformDecrement()
        case 124, 125: _ = accessibilityPerformIncrement()
        case 115: if !points.isEmpty { session?.selectDay(0) }
        case 119: if !points.isEmpty { session?.selectDay(points.count - 1) }
        default: super.keyDown(with: event)
        }
    }
    override func accessibilityPerformIncrement() -> Bool { !points.isEmpty && (session?.step(1) ?? false) }
    override func accessibilityPerformDecrement() -> Bool { !points.isEmpty && (session?.step(-1) ?? false) }

    func select(at point: CGPoint) {
        if let index = slots().firstIndex(where: { $0.contains(point) }) { session?.selectDay(index) }
    }

    func slots() -> [CGRect] {
        guard !points.isEmpty, bounds.width > 8 else { return [] }
        let pitch = (bounds.width - 8) / CGFloat(points.count)
        return points.indices.map { CGRect(x: 4 + CGFloat($0) * pitch, y: 4, width: pitch, height: 84) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rects = slots()
        guard !rects.isEmpty, let first = points.first, let last = points.last else {
            text(emptyState.text, x: 4, y: 10, width: bounds.width - 8)
            return
        }
        NSColor.separatorColor.setFill()
        for y in [4, 46, 88] { CGRect(x: 4, y: Double(y), width: bounds.width - 8, height: 0.5).fill() }
        let peak = Double(max(1, points.compactMap(\.total).max() ?? 1))
        let scope = projection.enabledProviders
        for (day, slot) in zip(points, rects) {
            let selected = day.date == projection.state.selectedDate
            let box = slot.insetBy(dx: min(1.5, slot.width / 5), dy: 1)
            if selected { fill(box, .controlAccentColor.withAlphaComponent(0.12)) }
            var y = box.maxY - 1
            for amount in day.agents {
                guard let tokens = amount.tokens, tokens > 0 else { continue }
                let height = CGFloat(Double(tokens) / peak) * (box.height - 3)
                y -= height
                fill(CGRect(x: box.minX, y: y, width: box.width, height: height), Self.color(amount.agent.id, in: scope))
            }
            // Only a fully verified zero gets a mark; missing or partial zero is not proof.
            if day.status == .zero {
                let width = min(12, box.width)
                fill(CGRect(x: box.midX - width / 2, y: box.maxY - 3, width: width, height: 2), .secondaryLabelColor)
            }
            if selected { stroke(slot.insetBy(dx: 0.5, dy: 0.5), .controlAccentColor) }
        }
        let half = bounds.width / 2
        text(projection.dateLabel(first.date), x: 4, y: 92, width: half - 4, size: 10)
        text(projection.dateLabel(last.date), x: half, y: 92, width: half - 4, size: 10, alignment: .right)
        if let selected = projection.selectedAgentDay {
            let summary = selectedSummary(selected, width: bounds.width)
            text(summary.date, x: 4, y: 110, width: summary.dateWidth, size: 13, emphasized: true)
            if let stale = summary.stale {
                text(stale, x: 10 + summary.dateWidth, y: 111, width: summary.staleWidth, size: 11)
            }
            text(summary.amount, x: bounds.width - summary.amountWidth - 4, y: summary.amountY,
                 width: summary.amountWidth, size: summary.amountFont.pointSize, emphasized: true,
                 font: summary.amountFont, alignment: .right)
        }
        if window?.firstResponder === self { stroke(bounds.insetBy(dx: 1, dy: 1), .keyboardFocusIndicatorColor) }
    }

    static func color(_ providerID: String, in providers: [UsageHistorySnapshot.Provider]) -> NSColor {
        let colors: [NSColor] = [.systemTeal, .systemIndigo, .systemOrange, .systemPink, .systemGreen, .systemBlue]
        return colors[(providers.firstIndex { $0.id == providerID } ?? 0) % colors.count]
    }

    func height(for width: CGFloat) -> CGFloat {
        guard let selected = projection.selectedAgentDay else { return UsageHistoryView.chartHeight }
        return UsageHistoryView.chartHeight + (selectedSummary(selected, width: width).amountY > 110 ? 18 : 0)
    }

    // Use the same font measurements for collision detection and drawing.
    // Keep freshness on the date line; move the exact amount only when needed.
    struct SummaryLayout {
        let date: String
        let dateWidth: CGFloat
        let stale: String?
        let staleWidth: CGFloat
        let amount: String
        let amountFont: NSFont
        let amountWidth: CGFloat
        let amountY: CGFloat
    }

    func selectedSummary(_ selected: UsageHistoryPresentation.AgentPoint, width: CGFloat) -> SummaryLayout {
        let date = projection.dateLabel(selected.date)
        let stale = selected.staleSince.map { _ in UsageHistoryLabel.localized("history.coverage.stale", "旧数据") }
        let amount = projection.visibleAgentTotal(selected)
        func measuredWidth(_ string: String, _ font: NSFont) -> CGFloat {
            ceil((string as NSString).size(withAttributes: [.font: font]).width) + 3
        }
        let available = max(0, width - 8)
        let staleWidth = stale.map { measuredWidth($0, .systemFont(ofSize: 11)) } ?? 0
        let staleSpace = stale == nil ? 0 : staleWidth + 6
        let dateWidth = min(measuredWidth(date, .systemFont(ofSize: 13, weight: .medium)), max(0, available - staleSpace))
        var font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        var amountWidth = measuredWidth(amount, font)
        let wraps = dateWidth + staleSpace + 8 + amountWidth > available
        // Outside the normal panel width, compact the number on the second
        // line before truncating it. The accessibility value is never shortened.
        if wraps {
            for size: CGFloat in [12, 11] where amountWidth > available {
                font = .monospacedDigitSystemFont(ofSize: size, weight: .semibold)
                amountWidth = measuredWidth(amount, font)
            }
        }
        return SummaryLayout(date: date, dateWidth: dateWidth, stale: stale, staleWidth: staleWidth,
                             amount: amount, amountFont: font, amountWidth: min(available, amountWidth),
                             amountY: wraps ? 128 : 110)
    }

    private func fill(_ rect: CGRect, _ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
    }
    private func stroke(_ rect: CGRect, _ color: NSColor) {
        color.setStroke()
        let outline = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
        outline.lineWidth = 1.5
        outline.stroke()
    }
    private func text(_ value: String, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat = 11,
                      emphasized: Bool = false, font: NSFont? = nil, alignment: NSTextAlignment = .left) {
        guard width > 0 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        (value as NSString).draw(in: CGRect(x: x, y: y, width: width, height: size + 5), withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: size, weight: emphasized ? .medium : .regular),
            .foregroundColor: emphasized ? NSColor.labelColor : NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ])
    }
}
