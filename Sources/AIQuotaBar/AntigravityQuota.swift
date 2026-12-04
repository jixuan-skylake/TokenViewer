import AppKit
import ApplicationServices

/// Reads the already-open, official Antigravity Models view. No AX actions,
/// scraping of web/credential stores, network requests or background polls.
enum AntigravityQuota {
    static let cardKey = "Antigravity 订阅额度"
    static let bundleID = "com.google.antigravity"

    enum Group: String, CaseIterable {
        case gemini = "Gemini"
        case claudeGPT = "Claude/GPT"

        init?(heading: String) {
            switch heading.lowercased() {
            case "gemini models", "gemini 模型": self = .gemini
            case "claude and gpt models", "claude 和 gpt 模型": self = .claudeGPT
            default: return nil
            }
        }
    }

    enum Failure: String, Error {
        case cliMissing = "未安装官方 Antigravity CLI"
        case cliUnavailable = "官方 CLI 暂不可用，请在 CLI 确认登录和网络"
        case cliInvalid = "官方 CLI 未返回可确认的额度"
        case permission = "未授权辅助功能"
        case notRunning = "请先打开 Antigravity"
        case viewUnavailable = "请打开 Antigravity 的「设置 → 驱动模型」额度页"
        case ambiguous = "模型额度不完整或版式无法确认"
    }

    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// One explicit remaining percentage per labeled window. Duplicates and
    /// invalid numbers reject the group rather than borrowing another model.
    /// Electron may expose a visible row as separate label, countdown and
    /// percentage elements. Reassemble only consecutive, recognized parts
    /// within the already scoped model group.
    static func metrics(group: Group, rows: [String]) -> [QuotaProgress]? {
        let patterns: [(String, String)] = [
            ("五小时", #"^(?:剩余(?:五|5)小时(?:限制|限额)|five[ -]hour limit remaining)(?:\s|:|：|$)"#),
            ("每周", #"^(?:剩余每周(?:限制|限额)|weekly limit remaining)(?:\s|:|：|$)"#)
        ]
        let rows = rows.map(normalized)
        let indices = rows.indices.filter { index in
            patterns.contains { isMatch(rows[index], pattern: $0.1) }
        }
        let percentageOnly = #"^[0-9]{1,3}(?:\.[0-9]+)?\s*%$"#
        let countdown = #"^(?:[0-9][0-9\s天小时分钟秒]+(?:后刷新|后重置)|resets?(?: in| at) [0-9][0-9a-z: ,]+)$"#
        var output: [QuotaProgress] = []
        for (window, pattern) in patterns {
            let matches = indices.filter { isMatch(rows[$0], pattern: pattern) }
            guard matches.count == 1, let index = matches.first else { return nil }
            let end = indices.first { $0 > index } ?? rows.endIndex
            var row = rows[index]
            let following = Array(rows[(index + 1)..<end].prefix(3))
            if !row.hasSuffix("%"), let first = following.first {
                if isMatch(first, pattern: percentageOnly) {
                    row += " " + first
                } else if isMatch(first, pattern: countdown), following.count > 1,
                          isMatch(following[1], pattern: percentageOnly) {
                    row += " " + first + " " + following[1]
                }
            }
            guard following.filter({ isMatch($0, pattern: percentageOnly) }).count
                    <= (rows[index].hasSuffix("%") ? 0 : 1),
                  let valueRange = row.range(of: #"(?:^| )([0-9]{1,3}(?:\.[0-9]+)?)\s*%$"#, options: .regularExpression),
                  let labelEnd = row.range(of: pattern, options: [.caseInsensitive, .regularExpression])?.upperBound,
                  labelEnd <= valueRange.upperBound, row.filter({ $0 == "%" }).count == 1,
                  let value = Double(row[valueRange].dropLast().trimmingCharacters(in: .whitespaces)),
                  (0...100).contains(value) else { return nil }
            let detail = labelEnd <= valueRange.lowerBound
                ? row[labelEnd..<valueRange.lowerBound].trimmingCharacters(in: .whitespaces) : ""
            output.append(QuotaProgress(label: "\(group.rawValue) · \(window)", percent: value,
                                        valueText: "\(Formatters.percentCompact(value))%",
                                        detail: detail.isEmpty ? nil : detail))
        }
        return output
    }

    private static func isMatch(_ value: String, pattern: String) -> Bool {
        value.range(of: pattern, options: [.caseInsensitive, .regularExpression]) != nil
    }

    static func card(_ groups: [Group: [String]], at: Date = Date()) throws -> QuotaCard {
        guard !groups.isEmpty else { throw Failure.ambiguous }
        var readings: [QuotaProgress] = []
        for group in Group.allCases {
            if let rows = groups[group] {
                guard let parsed = metrics(group: group, rows: rows) else { throw Failure.ambiguous }
                readings += parsed
            }
        }
        return QuotaCard(provider: cardKey, headline: "读取于 \(Formatters.clock(at))", details: [],
                         status: .ok, remainingUSD: nil, statusBarHint: nil, progress: readings,
                         confirmedAt: at, quotaSourceLabel: "桌面读取")
    }

    static func previous(_ card: QuotaCard) -> QuotaCard {
        let time = card.confirmedAt.map(Formatters.clock) ?? "—"
        return QuotaCard(provider: card.provider, headline: "上次读取 \(time)", details: [],
                         status: .warning, remainingUSD: nil, statusBarHint: nil, progress: card.progress,
                         reusedAt: card.confirmedAt, quotaSourceLabel: "上次读取 \(time)")
    }

    /// Compact views show the groups that actually arrived, in source order.
    static func summaries(_ card: QuotaCard) -> [String] {
        var groups: [String] = []
        var values: [String: [String]] = [:]
        for metric in card.progress {
            let parts = metric.label.components(separatedBy: " · ")
            guard parts.count == 2 else { continue }
            if values[parts[0]] == nil { groups.append(parts[0]) }
            values[parts[0], default: []].append("\(parts[1]) \(metric.valueText)")
        }
        return groups.map { $0 + "  " + (values[$0] ?? []).joined(separator: " / ") }
    }

    static func card(in snapshot: Snapshot?) -> QuotaCard? {
        snapshot?.cards.first { $0.provider == cardKey }
    }

    static func summary(_ group: Group, card: QuotaCard?) -> String? {
        guard let card,
              let five = card.progress.first(where: { $0.label == "\(group.rawValue) · 五小时" }),
              let week = card.progress.first(where: { $0.label == "\(group.rawValue) · 每周" }) else { return nil }
        return "\(group.rawValue)  \(five.valueText) / \(week.valueText)"
    }

    static func read() throws -> QuotaCard {
        guard AXIsProcessTrusted() else { throw Failure.permission }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        guard let running = apps.first else { throw Failure.notRunning }
        guard apps.count == 1 else { throw Failure.ambiguous }
        return try AXReader(running: running).read()
    }

    /// Locate the labeled Settings container before reading headings. Read
    /// numbers only within its model-group ranges, never from the chat,
    /// another window, or the paid-credit controls.
    private final class AXReader {
        private let running: NSRunningApplication
        private let deadline = ProcessInfo.processInfo.systemUptime + 2
        private var remainingNodes = 420
        private let containerRoles: Set<String> = ["AXWindow", "AXGroup", "AXWebArea", "AXScrollArea",
                                                   "AXSplitGroup", "AXTabGroup", "AXDialog"]

        init(running: NSRunningApplication) { self.running = running }

        private func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
        }

        private func children(_ node: AXUIElement) -> [AXUIElement] {
            attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }

        private func role(_ node: AXUIElement) -> String {
            attribute(node, kAXRoleAttribute) as? String ?? ""
        }

        private func labels(_ node: AXUIElement) -> [String] {
            [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap {
                (attribute(node, $0) as? String).map(AntigravityQuota.normalized)
            }.filter { !$0.isEmpty && $0.utf8.count <= 400 }
        }

        private func headingLabels(_ heading: AXUIElement) -> [String] {
            labels(heading) + children(heading).prefix(4).filter { role($0) == "AXStaticText" }.flatMap(labels)
        }

        func read() throws -> QuotaCard {
            let target = AXUIElementCreateApplication(running.processIdentifier)
            AXUIElementSetMessagingTimeout(target, 0.25)
            let window: AXUIElement
            if let value = attribute(target, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
                window = unsafeDowncast(value, to: AXUIElement.self)
            } else {
                guard let windows = attribute(target, kAXWindowsAttribute) as? [AXUIElement],
                      windows.count == 1, let only = windows.first else { throw Failure.viewUnavailable }
                window = only
            }
            guard let settings = settingsContainer(in: window),
                  let result = try scan(settings, depth: 0), !running.isTerminated,
                  ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.viewUnavailable }
            return result
        }

        private func settingsContainer(in window: AXUIElement) -> AXUIElement? {
            // Visit nearby containers first so a long chat does not exhaust
            // the budget before we reach the settings overlay.
            var queue: [AXUIElement] = [window]
            var index = 0
            while index < queue.count, index < 160, ProcessInfo.processInfo.systemUptime < deadline {
                let node = queue[index]
                index += 1
                let nodeRole = role(node)
                guard containerRoles.contains(nodeRole) else { continue }
                if nodeRole == "AXGroup" || nodeRole == "AXDialog" {
                    let isSettings = [kAXTitleAttribute, kAXDescriptionAttribute].contains { key in
                        guard let name = attribute(node, key) as? String else { return false }
                        return ["设置", "settings"].contains(AntigravityQuota.normalized(name).lowercased())
                    }
                    if isSettings { return node }
                }
                if queue.count < 160 { queue.append(contentsOf: children(node).prefix(160 - queue.count)) }
            }
            return nil
        }

        private func scan(_ node: AXUIElement, depth: Int) throws -> QuotaCard? {
            guard depth <= 18, remainingNodes > 0, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            remainingNodes -= 1
            let items = Array(children(node).prefix(100))
            let roles = items.map(role)
            let headings = roles.indices.filter { roles[$0] == "AXHeading" }
            let modelTitles = ["驱动模型与用量", "models and usage", "models & usage"]
            if let page = headings.first(where: { index in
                headingLabels(items[index]).contains { title in
                    modelTitles.contains { title.lowercased() == $0 || title.lowercased().hasPrefix($0 + " ") }
                }
            }) {
                var groups: [Group: [String]] = [:]
                for (position, index) in headings.enumerated() where index > page {
                    guard let group = headingLabels(items[index]).compactMap(Group.init(heading:)).first else { continue }
                    guard groups[group] == nil else { throw Failure.ambiguous }
                    let end = headings.dropFirst(position + 1).first ?? items.count
                    groups[group] = items[(index + 1)..<end].flatMap { quotaText($0, depth: 0) }
                }
                return try AntigravityQuota.card(groups)
            }
            for (child, role) in zip(items, roles) where containerRoles.contains(role) {
                if let result = try scan(child, depth: depth + 1) { return result }
            }
            return nil
        }

        private func quotaText(_ node: AXUIElement, depth: Int) -> [String] {
            guard depth < 4, remainingNodes > 0, ProcessInfo.processInfo.systemUptime < deadline else { return [] }
            remainingNodes -= 1
            let nodeRole = role(node)
            if nodeRole == "AXStaticText" || nodeRole == "AXProgressIndicator" {
                return Array(Set(labels(node))).sorted()
            }
            guard containerRoles.contains(nodeRole) else { return [] }
            return children(node).prefix(20).flatMap { quotaText($0, depth: depth + 1) }
        }
    }
}
