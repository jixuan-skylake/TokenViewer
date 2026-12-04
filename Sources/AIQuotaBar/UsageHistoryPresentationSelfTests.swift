#if USAGE_HISTORY_OFFSCREEN_TEST
import AppKit

/// Standalone test entry only: build these three UsageHistory files with
/// -D USAGE_HISTORY_OFFSCREEN_TEST; do not use the app entry or display a window.
@main
@MainActor
enum UsageHistoryOffscreenTests {
    static func main() throws {
        var count = 0
        var failures = 0
        func check(_ name: String, _ result: @autoclosure () -> Bool) {
            count += 1
            if !result() { failures += 1; print("FAIL \(name)") }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.firstWeekday = 2
        let last = calendar.date(from: DateComponents(year: 2026, month: 3, day: 10))!
        let stamp = last.addingTimeInterval(-20_000)
        let alpha = "opaque-a", beta = "opaque-b", disabled = "opaque-disabled"
        let providers = [
            UsageHistorySnapshot.Provider(id: alpha, label: "Claude Code", enabled: true),
            UsageHistorySnapshot.Provider(id: beta, label: "Fixture Agent B", enabled: true),
            UsageHistorySnapshot.Provider(id: disabled, label: "Disabled", enabled: false)
        ]
        let days = (0..<30).map { offset -> UsageHistorySnapshot.Day in
            let day = calendar.date(byAdding: .day, value: offset - 29, to: last)!
            let empty: UsageHistorySnapshot.ProviderDay = .init(coverage: .complete, staleSince: nil, parts: [])
            let missing: UsageHistorySnapshot.ProviderDay = .init(coverage: .unavailable, staleSince: nil, parts: [])
            let ignored: UsageHistorySnapshot.ProviderDay = .init(coverage: .complete, staleSince: nil,
                                                                    parts: [.init(model: "Hidden", tokens: 9_000)])
            if offset == 29 { return .init(date: day, providers: [alpha: empty, beta: empty, disabled: ignored]) }
            if offset == 28 { return .init(date: day, providers: [alpha: empty, beta: missing]) }
            if offset == 27 { return .init(date: day, providers: [:]) }
            var models: [UsageHistorySnapshot.Part] = [.init(model: "Shared", tokens: 50 + Int64(offset * 7))]
            if offset.isMultiple(of: 2) { models.append(.init(model: nil, tokens: 20)) }
            let first: UsageHistorySnapshot.ProviderDay = .init(coverage: .complete, staleSince: nil, parts: models)
            let second: UsageHistorySnapshot.ProviderDay = offset == 26
                ? .init(coverage: .partial, staleSince: stamp, parts: [.init(model: "Shared", tokens: 60)])
                : .init(coverage: .complete, staleSince: nil,
                        parts: [.init(model: "Shared", tokens: 54), .init(model: "Vector", tokens: Int64(offset * 9)),
                                .init(model: "Lens", tokens: 10), .init(model: "Relay", tokens: 8)])
            return .init(date: day, providers: [alpha: first, beta: second])
        }
        let snapshot = UsageHistorySnapshot(calendar: calendar, providers: providers, days: days)!
        let absent = UsageHistoryPresentation(snapshot: nil, state: .init())
        check("no snapshot means no dates or numbers", absent.agentPoints.isEmpty && absent.selectedAgentDay == nil)
        check("negative input refused", UsageHistorySnapshot(calendar: calendar, providers: providers, days: [
            .init(date: last, providers: [alpha: .init(coverage: .partial, staleSince: nil, parts: [.init(model: nil, tokens: -1)])])
        ]) == nil)
        check("all-provider overflow refused", UsageHistorySnapshot(calendar: calendar, providers: providers, days: [
            .init(date: last, providers: [alpha: .init(coverage: .partial, staleSince: nil, parts: [.init(model: nil, tokens: .max)]),
                                         beta: .init(coverage: .partial, staleSince: nil, parts: [.init(model: nil, tokens: 1)])])
        ]) == nil)
        check("non-contiguous timeline refused", UsageHistorySnapshot(calendar: calendar, providers: providers, days: [days[0], days[2]]) == nil)

        let session = UsageHistorySession(snapshot: snapshot)
        let view = session.view
        check("production history only has one date range selector",
              view.subviews.compactMap { $0 as? NSSegmentedControl }.count == 1)
        check("production history does not mount model or provider popups",
              !view.subviews.contains { $0 is NSPopUpButton })
        view.frame = CGRect(x: 0, y: 0, width: 340, height: UsageHistoryView.height)
        view.layout()
        let chart = view.chart
        func rowTexts() -> [[String]] {
            let document = view.subviews.compactMap { ($0 as? NSScrollView)?.documentView }.first
            return document?.subviews.map { row in row.subviews.compactMap { ($0 as? NSTextField)?.stringValue } } ?? []
        }
        func visibleTotal() -> String? {
            let projection = session.presentation
            return projection.selectedAgentDay.map { projection.visibleAgentTotal($0) }
        }
        check("no redundant Agent or Tokens table headings", view.subviews.allSatisfy { !($0 is NSTextField) })
        check("7-day default and compact chart bounds", chart.slots().count == 7 && chart.frame.height == UsageHistoryView.chartHeight)
        if let range = view.subviews.compactMap({ $0 as? NSSegmentedControl }).first {
            range.selectedSegment = 1
            let sent = range.sendAction(range.action, to: range.target)
            check("native range action changes the actual chart to 30 dates",
                  sent && session.selection.range == .month && chart.slots().count == 30)
            range.selectedSegment = 0
            _ = range.sendAction(range.action, to: range.target)
        }
        check("verified zero per real Agent without invented series", session.presentation.selectedAgentDay?.status == .zero &&
              session.presentation.selectedAgentDay?.total == 0 &&
              session.presentation.selectedAgentDay?.agents.map(\.tokens) == [0, 0])
        check("verified zero remains a numeric row value without repeated coverage",
              visibleTotal() == "0 Tokens" &&
              rowTexts().count == 2 && rowTexts().allSatisfy { $0.contains("0") && !$0.contains("已验证为零") })
        check("disabled provider excluded from Agent stacks", session.presentation.agentPoints.allSatisfy {
            !$0.agents.contains { $0.agent.id == disabled }
        })
        check("disabled observations are not retained in the presentation snapshot", snapshot.days.allSatisfy { $0.providers[disabled] == nil })
        check("accessibility increment clamps at latest", !chart.accessibilityPerformIncrement())
        check("accessibility decrement changes selection", chart.accessibilityPerformDecrement())
        check("verified plus unavailable is partial observed zero", session.presentation.selectedAgentDay?.status == .partial &&
              session.presentation.selectedAgentDay?.total == 0 && visibleTotal() == "已读 0 Tokens")
        check("explicit unavailable Agent has no numeric value",
              session.presentation.selectedAgentDay?.agents.last?.status == .unavailable &&
              session.presentation.selectedAgentDay?.agents.last?.tokens == nil)
        check("accessible value mirrors selection", (chart.accessibilityValue() as? String) ==
              session.presentation.agentAccessibilityValue(emptyState: session.emptyState))
        check("keyboard step refuses wrap and reaches unknown", chart.accessibilityPerformDecrement() &&
              session.presentation.selectedAgentDay?.status == .unknown && session.presentation.selectedAgentDay?.total == nil)
        check("unknown rows say not read without making up zeros",
              visibleTotal() == "未读到" &&
              rowTexts().count == 2 && rowTexts().allSatisfy { $0.contains("未读到") && !$0.contains("0") && !$0.contains("覆盖未知") })
        check("unknown coverage retained in chart accessibility and tooltip",
              chart.toolTip == (chart.accessibilityValue() as? String) && chart.toolTip?.contains("覆盖未知") == true)
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                       isARepeat: false, keyCode: 123) {
            chart.keyDown(with: event)
            check("synthetic left arrow advances the same selector", session.selection.selectedDate == days[26].date)
        } else { check("create synthetic keyboard event", false) }
        let selected = session.presentation.selectedAgentDay
        check("partial and stale remain independent", selected?.status == .partial && selected?.staleSince == stamp)
        check("mixed rows show only a short qualification and keep stale detail in tooltip and AX",
              visibleTotal() == "已读 312 Tokens" &&
              rowTexts().last?.contains("部分") == true && rowTexts().last?.contains("部分覆盖") == false &&
              chart.toolTip == (chart.accessibilityValue() as? String) &&
              chart.toolTip?.contains(session.presentation.dateLabel(stamp, time: true)) == true)
        check("all model rows including unknown models add to one exact subtotal per Agent",
              selected?.agents.map(\.tokens) == [252, 60] && selected?.total == 312)
        check("native exact-count details expose agent names and totals, not model names",
              (chart.accessibilityValue() as? String)?.contains("Claude Code: 252 Tokens") == true &&
              (chart.accessibilityValue() as? String)?.contains("Fixture Agent B: 60 Tokens") == true &&
              (chart.accessibilityValue() as? String)?.contains("Shared") == false)
        let detailLabels = view.subviews.compactMap { ($0 as? NSScrollView)?.documentView?.subviews }
            .flatMap { $0 }.compactMap { $0.accessibilityLabel() }
        check("visible native row details match the chosen day",
              detailLabels.count == 2 && detailLabels[0].contains("252") && detailLabels[1].contains("60"))
        let a = UsageHistorySnapshot.Series(providerID: alpha, model: "Shared")
        session.change {
            $0.providerID = alpha
            $0.model = a
            $0.style = .heatmap
            $0.range = .month
            $0.focus = .chart
        }
        check("legacy filter data cannot narrow the Agent chart",
              session.presentation.selectedAgentDay?.agents.map(\.tokens) == [252, 60] &&
              (chart.accessibilityValue() as? String)?.contains("312 Tokens") == true)
        let stateBefore = session.selection
        let oldView = ObjectIdentifier(view)
        session.update(snapshot: snapshot)
        check("refresh retains chart and responder identity", oldView == ObjectIdentifier(session.view) &&
              ObjectIdentifier(chart) == ObjectIdentifier(view.responder(for: .chart)))
        check("refresh retains range/date/focus and exact Agent totals", stateBefore.range == session.selection.range &&
              stateBefore.selectedDate == session.selection.selectedDate && session.selection.focus == .chart &&
              session.presentation.selectedAgentDay?.total == 312)
        let ownerA = NSView(frame: view.frame), ownerB = NSView(frame: view.frame)
        ownerA.addSubview(view)
        session.captureFocusForReparenting()
        view.removeFromSuperview()
        ownerB.addSubview(view)
        check("document swap reuses same controls and selection without a window", view.superview === ownerB &&
              session.selection.selectedDate == stateBefore.selectedDate)
        let slots = chart.slots()
        check("30-day chart remains a row of 30 bounded stacked bars despite old heatmap state",
              slots.count == 30 && Set(slots.map(\.minX)).count == 30 && Set(slots.map(\.minY)).count == 1 &&
              slots.allSatisfy { chart.bounds.contains($0) })
        if let first = slots.first {
            chart.select(at: CGPoint(x: first.midX, y: first.midY))
            check("bar hit test selects matching day", session.selection.selectedDate == days[0].date)
        }
        session.change { $0.range = .week }
        check("range change clamps date by index", session.selection.selectedDate == days[23].date)
        session.change { $0.range = .month }
        session.selectDay(26)
        check("accessible values never leak opaque IDs", !(chart.accessibilityValue() as? String ?? "").contains("opaque-"))
        let only = UsageHistorySnapshot(calendar: calendar, providers: [providers[0]], days: [days[26], days[27]].map {
            .init(date: $0.date, providers: $0.providers.filter { $0.key == alpha })
        })!
        session.update(snapshot: only)
        session.selectDay(0)
        check("Claude-only admission displays only the actual connected Agent",
              session.presentation.selectedAgentDay?.agents.map(\.agent.label) == ["Claude Code"] &&
              session.presentation.selectedAgentDay?.total == 252)
        let unavailable = UsageHistorySnapshot(calendar: calendar, providers: [providers[1]], days: [
            .init(date: days[28].date, providers: [beta: days[28].providers[beta]!])
        ])!
        session.update(snapshot: unavailable)
        check("whole unavailable day has no numeric subtotal",
              session.presentation.selectedAgentDay?.status == .unavailable &&
              session.presentation.selectedAgentDay?.total == nil)
        session.update(snapshot: snapshot)
        session.selectDay(26)
        check("test remains windowless", chart.window == nil)

        let current = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        func render(_ name: NSAppearance.Name, file: String, panel: Bool = false) throws -> Data {
            let target: NSView = panel ? view : chart
            let appearance = NSAppearance(named: name)!
            let previousAppearance = view.appearance
            // With no window, set the panel's effective appearance explicitly
            // as QuotaPopover's containing window does in the installed app.
            view.appearance = appearance
            defer { view.appearance = previousAppearance }
            target.layoutSubtreeIfNeeded()
            let w = Int(2 * target.bounds.width), h = Int(2 * target.bounds.height)
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0)!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: 2, y: -2)
            appearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                target.bounds.fill()
                if panel {
                    target.displayIgnoringOpacity(target.bounds, in: NSGraphicsContext.current!)
                } else {
                    chart.draw(chart.bounds)
                }
            }
            let base = bitmap.colorAt(x: 1, y: 1)
            let painted = stride(from: 10, to: h - 10, by: 4).reduce(0) { sum, y in
                sum + stride(from: 10, to: w - 20, by: 4).filter { bitmap.colorAt(x: $0, y: y) != base }.count
            }
            check("\(file) bitmap contains background and drawing", base != nil && painted > 15)
            if !panel && chart.slots().count == 7 && session.presentation.selectedAgentDay?.total == 312 {
                // Unknown and partial zero stay blank. Only fully verified zero gets a baseline mark.
                // Compare against the inside edge of the same slot to exclude the
                // neighboring selected column and cancel horizontal grid rules.
                let emptySlots = chart.slots().suffix(3)
                func hasMark(_ slot: CGRect, in band: Range<Int>) -> Bool {
                    let x = Int(slot.midX * 2)
                    let gap = Int((slot.minX + slot.width / 5) * 2)
                    return band.contains { y in
                        (x-4...x+4).contains { bitmap.colorAt(x: $0, y: y) != bitmap.colorAt(x: gap, y: y) }
                    }
                }
                check("\(file) unmeasured and partially measured zero slots have no marks",
                      emptySlots.dropLast().allSatisfy { !hasMark($0, in: 24..<176) })
                check("\(file) verified zero has only a small baseline mark", emptySlots.last.map {
                    !hasMark($0, in: 24..<166) && hasMark($0, in: 166..<176)
                } == true)
            }
            let data = bitmap.representation(using: .png, properties: [:])!
            try data.write(to: current.appendingPathComponent(file))
            return data
        }
        let month = try render(.aqua, file: "agent-bars-30-light.png")
        session.change { $0.range = .week }
        let barsLight = try render(.aqua, file: "agent-bars-7-light.png")
        let barsDark = try render(.darkAqua, file: "agent-bars-7-dark.png")
        check("7/30 ranges and system appearance change the stacked-bar bitmap", barsLight != barsDark && month != barsLight)
        _ = try render(.aqua, file: "agent-panel-7-light.png", panel: true)
        _ = try render(.darkAqua, file: "agent-panel-7-dark.png", panel: true)
        view.frame.size.width = 240
        view.layout()
        check("narrow chart keeps all seven selectable slots", chart.slots().count == 7 &&
              chart.slots().allSatisfy { chart.bounds.contains($0) })
        _ = try render(.aqua, file: "agent-panel-narrow-light.png", panel: true)
        _ = try render(.darkAqua, file: "agent-panel-narrow-dark.png", panel: true)
        if let unknown = chart.slots().dropLast(2).last {
            chart.select(at: CGPoint(x: unknown.midX, y: unknown.minY + 2))
        }
        check("an empty column is still selectable near the top of the plot", visibleTotal() == "未读到")
        _ = try render(.aqua, file: "agent-unknown-light.png", panel: true)
        _ = try render(.darkAqua, file: "agent-unknown-dark.png", panel: true)
        func linePixels(_ png: Data, y band: Range<Int>) -> [Int] {
            let bitmap = NSBitmapImageRep(data: png)!
            let base = bitmap.colorAt(x: 1, y: 1)
            return band.filter { 2 * $0 < bitmap.pixelsHigh }.map { row in
                (8..<bitmap.pixelsWide - 8).filter { bitmap.colorAt(x: $0, y: row * 2) != base }.count
            }
        }
        func largeFixture(_ tokens: Int64, stale: Bool) -> UsageHistorySnapshot {
            let twoDays = days.suffix(2).enumerated().map { index, day in
                UsageHistorySnapshot.Day(date: day.date, providers: [alpha: .init(coverage: .partial,
                    staleSince: stale && index == 0 ? stamp : nil, parts: [.init(model: nil, tokens: tokens)])])
            }
            return UsageHistorySnapshot(calendar: calendar, providers: [providers[0]], days: twoDays)!
        }
        let arrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 123)!
        session.update(snapshot: largeFixture(7, stale: false))
        view.layout()
        chart.keyDown(with: arrow)
        let fresh = try render(.aqua, file: "agent-summary-fresh.png")
        session.update(snapshot: largeFixture(7, stale: true))
        session.selectDay(1)
        chart.keyDown(with: arrow)
        view.layout()
        let stale = try render(.aqua, file: "agent-summary-stale-keyboard.png")
        check("keyboard-selected stale day adds visible text on summary line",
              session.selection.selectedDate == days[28].date &&
              zip(linePixels(fresh, y: 110..<128), linePixels(stale, y: 110..<128)).contains { $1 > $0 } &&
              chart.toolTip == (chart.accessibilityValue() as? String) &&
              chart.toolTip?.contains(session.presentation.dateLabel(stamp, time: true)) == true)
        session.update(snapshot: largeFixture(.max, stale: true))
        view.layout()
        let large = try render(.aqua, file: "agent-summary-large-narrow.png")
        check("240 pt max amount wraps into a drawn second line while a normal value stays on one line",
              linePixels(large, y: 129..<147).contains { $0 > 80 } &&
              !linePixels(stale, y: 129..<147).contains { $0 > 0 } &&
              chart.toolTip?.contains(Int64.max.formatted()) == true)
        if let selected = session.presentation.selectedAgentDay {
            let narrow = chart.selectedSummary(selected, width: 240)
            let wide = chart.selectedSummary(selected, width: 440)
            let exactWidth = (narrow.amount as NSString).size(withAttributes: [.font: narrow.amountFont]).width
            check("summary retains the exact 19-digit formatted amount",
                  narrow.amount == "已读 \(Int64.max.formatted()) Tokens")
            check("full amount fits: \(exactWidth) in \(narrow.amountWidth) pt",
                  exactWidth <= narrow.amountWidth && narrow.amountWidth <= 232)
            check("summary wraps only on collision: narrow y \(narrow.amountY), wide y \(wide.amountY)",
                  narrow.amountY > wide.amountY && narrow.stale == "旧数据" &&
                  chart.frame.height > UsageHistoryView.chartHeight)
        } else { check("large selection remains available", false) }
        let largePanel = try render(.aqua, file: "agent-panel-large-light.png", panel: true)
        _ = try render(.darkAqua, file: "agent-panel-large-dark.png", panel: true)
        let scroll = view.subviews.compactMap { $0 as? NSScrollView }.first
        let fields = scroll?.documentView?.subviews.first?.subviews.compactMap { $0 as? NSTextField } ?? []
        let numericRow = fields.first { $0.stringValue == Int64.max.formatted() }
        check("wrapped summary leaves space for an untruncated exact source count", numericRow.map { field in
            let required = (field.stringValue as NSString).size(withAttributes: [.font: field.font!]).width
            return required + 2 <= field.frame.width && (scroll?.frame.minY ?? 0) > chart.frame.maxY
        } == true)
        if let name = fields.first(where: { $0.stringValue == "Claude Code" }),
           let partial = fields.first(where: { $0.stringValue == "部分" }), let number = numericRow {
            let required = (name.stringValue as NSString).size(withAttributes: [.font: name.font!]).width
            let partialWidth = (partial.stringValue as NSString).size(withAttributes: [.font: partial.font!]).width
            check("large source preserves its full name and partial status on the first row",
                  required + 2 <= name.frame.width && name.frame.maxX < partial.frame.minX &&
                  partialWidth + 4 <= partial.frame.width &&
                  name.frame.maxY <= number.frame.minY && partial.frame.maxY <= number.frame.minY)
            let bitmap = NSBitmapImageRep(data: largePanel)!
            let rect = view.convert(name.bounds, from: name)
            let background = bitmap.colorAt(x: 1, y: 1)
            // The last portion of the actual label must be painted, not just its first glyph.
            let tailStart = Int(2 * (rect.minX + required * 0.65))
            let tailEnd = Int(2 * (rect.minX + required))
            let tailInk = (Int(rect.minY * 2)..<Int(rect.maxY * 2)).reduce(0) { count, y in
                count + (tailStart..<tailEnd).filter { bitmap.colorAt(x: $0, y: y) != background }.count
            }
            check("240 pt light panel draws the end of the large-amount source name", tailInk > 40)
        } else { check("large source row contains name, partial state, and exact amount", false) }
        session.update(snapshot: largeFixture(7, stale: true))
        view.layoutSubtreeIfNeeded()
        let compactFields = scroll?.documentView?.subviews.first?.subviews.compactMap { $0 as? NSTextField } ?? []
        check("a short partial amount leaves the source on one line",
              compactFields.count == 3 && compactFields.allSatisfy { $0.frame.minY < 8 })
        session.update(snapshot: nil)
        check("nil injection clears numbers without inventing a series", session.presentation.agentPoints.isEmpty && chart.slots().isEmpty)
        session.setEmptyState(.optInRequired)
        let optIn = chart.accessibilityValue() as? String
        session.setEmptyState(.noRecords)
        check("opt-in and enabled-with-no-records have distinct accessible values and no zero",
              optIn == UsageHistoryEmptyState.optInRequired.text &&
              (chart.accessibilityValue() as? String) == UsageHistoryEmptyState.noRecords.text &&
              chart.accessibilityRole() == .staticText && !chart.accessibilityPerformIncrement())
        _ = try render(.aqua, file: "agent-empty-light.png", panel: true)
        _ = try render(.darkAqua, file: "agent-empty-dark.png", panel: true)
        print("\(count - failures)/\(count) assertions passed")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
