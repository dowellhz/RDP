import AppKit

@MainActor
final class TaskResultsPanel: NSStackView, NSTableViewDataSource, NSTableViewDelegate {
    private struct Entry {
        let name: String
        let device: ManagedMac?
        let result: TaskResult?
    }

    var onLaunchApp: ((ManagedMac, String, String) -> Void)?

    private let modes = NSSegmentedControl(labels: [localized("概览"), localized("原始输出")], trackingMode: .selectOne, target: nil, action: nil)
    private let targets = NSPopUpButton()
    private let headline = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let overview = NSScrollView()
    private let raw = NSScrollView()
    private let details = NSTextView()
    private var bar: NSStackView!
    private var barDivider: NSBox!
    private var emptyState: NSView!
    private var job: AdminJob?
    private var entries: [Entry] = []
    private var rows: [TaskReportRow] = []
    private var launchTargets: [Int: (device: ManagedMac, name: String, path: String)] = [:]

    init(trailingAction: NSView? = nil) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 10

        let heading = label(localized("任务结果"), size: 17, weight: .semibold)
        modes.selectedSegment = 0
        modes.target = self
        modes.action = #selector(changeView)
        var headerViews: [NSView] = [heading, NSView(), modes]
        if let trailingAction {
            let divider = NSBox()
            divider.boxType = .separator
            divider.widthAnchor.constraint(equalToConstant: 1).isActive = true
            divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
            headerViews.append(divider)
            headerViews.append(trailingAction)
        }
        let header = NSStackView(views: headerViews)
        header.alignment = .centerY
        header.spacing = 10
        addArrangedSubview(header)

        headline.font = .systemFont(ofSize: 13, weight: .semibold)
        headline.lineBreakMode = .byTruncatingTail
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let summary = NSStackView(views: [headline, status])
        summary.orientation = .vertical
        summary.alignment = .leading
        summary.spacing = 2
        targets.target = self
        targets.action = #selector(changeView)
        targets.setAccessibilityLabel(localized("查看设备"))
        targets.widthAnchor.constraint(lessThanOrEqualToConstant: 132).isActive = true
        summary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar = NSStackView(views: [summary, NSView(), targets])
        bar.alignment = .centerY

        barDivider = NSBox()
        barDivider.boxType = .separator

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.intercellSpacing = NSSize(width: 0, height: 4)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        overview.documentView = table

        details.isEditable = false
        details.isRichText = false
        details.drawsBackground = false
        details.isVerticallyResizable = true
        details.autoresizingMask = [.width]
        details.textContainer?.widthTracksTextView = true
        details.textContainerInset = NSSize(width: 10, height: 10)
        details.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        raw.documentView = details

        let card = NSBox()
        card.boxType = .custom
        card.cornerRadius = 10
        card.borderWidth = 1
        card.borderColor = .fleetBorder
        card.fillColor = .fleetSurface
        card.titlePosition = .noTitle
        card.contentViewMargins = .zero

        let body = NSView()
        body.heightAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true

        let cardContent = NSStackView(views: [bar, barDivider, body])
        cardContent.orientation = .vertical
        cardContent.alignment = .leading
        cardContent.spacing = 8
        cardContent.translatesAutoresizingMaskIntoConstraints = false
        let cardHost = card.contentView!
        cardHost.addSubview(cardContent)
        NSLayoutConstraint.activate([
            cardContent.leadingAnchor.constraint(equalTo: cardHost.leadingAnchor, constant: 10),
            cardContent.trailingAnchor.constraint(equalTo: cardHost.trailingAnchor, constant: -10),
            cardContent.topAnchor.constraint(equalTo: cardHost.topAnchor, constant: 8),
            cardContent.bottomAnchor.constraint(equalTo: cardHost.bottomAnchor, constant: -8),
            bar.widthAnchor.constraint(equalTo: cardContent.widthAnchor),
            barDivider.widthAnchor.constraint(equalTo: cardContent.widthAnchor),
            body.widthAnchor.constraint(equalTo: cardContent.widthAnchor)
        ])

        addArrangedSubview(card)
        for child in [header, card] {
            child.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        for scroll in [overview, raw] {
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: body.trailingAnchor),
                scroll.topAnchor.constraint(equalTo: body.topAnchor),
                scroll.bottomAnchor.constraint(equalTo: body.bottomAnchor)
            ])
        }
        emptyState = fleetEmptyState(symbol: "doc.text", text: localized("选择一条任务以查看结果"), overlaying: body)
        show(nil)
    }

    required init?(coder: NSCoder) { nil }

    func show(_ selected: AdminJob?) {
        let sameJob = job?.id == selected?.id
        let previousTarget = sameJob ? targets.indexOfSelectedItem : 0
        job = selected
        var remaining = selected?.results ?? []
        entries = (selected?.devices ?? []).map { device in
            let match = remaining.firstIndex { $0.deviceID == device.id || ($0.deviceID == nil && $0.host == device.label) }
            return Entry(name: device.label, device: device, result: match.map { remaining.remove(at: $0) })
        }
        entries += remaining.map { Entry(name: $0.host, device: nil, result: $0) }
        targets.removeAllItems()
        targets.addItem(withTitle: localized("全部设备"))
        for (index, entry) in entries.enumerated() {
            targets.addItem(withTitle: String(index))
            targets.lastItem?.title = entry.name
        }
        targets.selectItem(at: max(0, min(previousTarget, entries.count)))
        targets.isHidden = entries.count < 2
        headline.stringValue = selected?.plan.action.title ?? ""
        headline.isHidden = selected == nil
        status.isHidden = selected == nil
        modes.isEnabled = selected != nil
        emptyState.isHidden = selected != nil
        if !sameJob { modes.selectedSegment = 0 }
        changeView()
    }

    @objc private func changeView() {
        let showRaw = modes.selectedSegment == 1
        let hideBar = job == nil || (entries.count < 2 && showRaw)
        bar.isHidden = hideBar
        barDivider.isHidden = hideBar
        overview.isHidden = job == nil || showRaw
        raw.isHidden = job == nil || !showRaw
        guard let job else {
            rows = []
            launchTargets = [:]
            table.reloadData()
            details.string = ""
            status.stringValue = ""
            return
        }
        let selected = targets.indexOfSelectedItem - 1
        let visible = entries.indices.contains(selected) ? [entries[selected]] : entries
        let successful = visible.filter { $0.result?.succeeded == true }.count
        let failed = visible.filter { $0.result?.succeeded == false }.count
        let pending = visible.count - successful - failed
        var totals = [localized("%1$@ 成功", String(describing: successful)), localized("%1$@ 失败", String(describing: failed))]
        if pending > 0 { totals.append("\(pending) \(job.finished == nil ? localized("待完成") : localized("未运行"))") }
        status.stringValue = totals.joined(separator: localized(" · "))
        if showRaw {
            let title = localized("%1$@ · %2$@", String(describing: job.plan.action.title), String(describing: visible.map(\.name).joined(separator: localized("、"))))
            details.string = ([title] + visible.compactMap { entry in
                entry.result.map { localized("\n%1$@ · %2$@\n%3$@", String(describing: entry.name), String(describing: $0.succeeded ? localized("成功") : localized("失败")), String(describing: $0.output)) }
            }).joined(separator: "\n")
            return
        }

        var nextRows: [TaskReportRow] = []
        var nextTargets: [Int: (device: ManagedMac, name: String, path: String)] = [:]
        for entry in visible {
            guard let result = entry.result else {
                nextRows.append(TaskReportRow(title: entry.name, value: job.finished != nil ? localized("未运行") : localized("待完成"),
                                              symbol: "clock", section: true))
                continue
            }
            nextRows.append(TaskReportRow(title: entry.name, value: result.succeeded ? localized("成功") : localized("失败"),
                                          symbol: result.succeeded ? "checkmark.circle" : "exclamationmark.circle",
                                          succeeded: result.succeeded, section: true))
            let report = TaskReport.rows(for: job.plan.action, output: result.output)
            if report.isEmpty {
                let first = result.output.split(whereSeparator: \.isNewline).first.map(String.init) ?? localized("无输出")
                nextRows.append(TaskReportRow(title: first, detail: localized("可切换到「原始输出」查看详情"), symbol: "doc.text"))
                continue
            }
            for row in report {
                let rowIndex = nextRows.count
                nextRows.append(row)
                if job.plan.action == .software, let device = entry.device, let path = row.detail, !path.isEmpty {
                    nextTargets[rowIndex] = (device, row.title, path)
                }
            }
        }
        rows = nextRows
        launchTargets = nextTargets
        table.reloadData()
    }

    @objc private func launchRowApp(_ sender: NSButton) {
        guard let target = launchTargets[sender.tag] else { return }
        onLaunchApp?(target.device, target.name, target.path)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if rows[row].usage != nil { return 61 }
        return rows[row].detail == nil ? 30 : 52
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = rows[row]
        let name = label(item.title, size: 13, weight: item.section ? .semibold : .regular)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let value = label(item.value, size: 12)
        value.textColor = .secondaryLabelColor
        value.setContentHuggingPriority(.required, for: .horizontal)
        let icon = NSImageView(image: NSImage(systemSymbolName: item.symbol ?? "doc", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = item.succeeded.map { $0 ? .systemGreen : .systemRed } ?? .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        var headerViews: [NSView] = [icon, name, NSView(), value]
        if launchTargets[row] != nil {
            value.isHidden = item.value.isEmpty
            let launch = FleetButton(localized("启动"), kind: .secondary, symbol: "play.fill",
                                     compact: true, target: self, action: #selector(launchRowApp(_:)))
            launch.tag = row
            launch.toolTip = localized("启动并打开窗口")
            headerViews.append(launch)
        }
        let header = NSStackView(views: headerViews)
        header.alignment = .centerY
        header.spacing = 7
        let stack = NSStackView(views: [header])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let detail = item.detail {
            let description = label(detail, size: 11)
            description.textColor = .secondaryLabelColor
            stack.addArrangedSubview(description)
            description.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        }
        if let usage = item.usage {
            let meter = NSLevelIndicator()
            meter.levelIndicatorStyle = .continuousCapacity
            meter.maxValue = 1
            meter.doubleValue = usage
            meter.warningValue = 0.85
            meter.criticalValue = 0.95
            meter.setAccessibilityLabel(localized("%1$@的使用比例", String(describing: item.title)))
            meter.heightAnchor.constraint(equalToConstant: 8).isActive = true
            stack.addArrangedSubview(meter)
            meter.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let cell = NSView()
        cell.toolTip = [item.title, item.value, item.detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        if item.section {
            let background = NSBox()
            background.boxType = .custom
            background.cornerRadius = 7
            background.borderWidth = 0
            background.fillColor = .fleetSelection
            background.frame = cell.bounds
            background.autoresizingMask = [.width, .height]
            cell.addSubview(background)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -9),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.lineBreakMode = .byTruncatingTail
        return field
    }
}
