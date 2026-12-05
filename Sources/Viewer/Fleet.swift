import AppKit
import UniformTypeIdentifiers

@MainActor
final class Fleet: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 665),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    private let devices = NSTableView()
    private let tasks = NSTableView()
    private let filter = NSSearchField()
    private let group = NSPopUpButton()
    private let taskResults = TaskResultsPanel()
    private let status = NSTextField(labelWithString: "")
    private let actions = NSPopUpButton()
    private let deviceName = NSTextField(labelWithString: "")
    private let deviceAddress = NSTextField(labelWithString: "")
    private let deviceGroup = NSTextField(labelWithString: "")
    private let deviceSSH = NSTextField(labelWithString: "")
    private let deviceNotes = NSTextField(labelWithString: "")
    private let deviceImage = NSImageView()
    private let macMiniImage = NSImage(contentsOfFile:
        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/com.apple.macmini-2020.icns")
    private var deviceMetadata: NSGridView!
    private var deviceButtons: [NSControl] = []
    private var deviceMenuButton: FleetButton!
    private var otherConnectionButton: FleetButton!
    private var remoteWindowButton: FleetButton!
    private var runTaskButton: FleetButton!
    private var scheduleTaskButton: FleetButton!
    private var taskCancelButton: FleetButton!
    private var taskExportButton: FleetButton!
    private var emptyDevices: NSView!
    private var emptyTasks: NSView!
    private var selectedDeviceIDs = Set<UUID>()
    private var reloadingDevices = false
    private var data = FleetData()
    private var timer: Timer?
    private var browser: NetServiceBrowser?
    private var resolvedServices: [NetService] = []
    private var discovered: [ManagedMac] = []
    private var running: Task<Void, Never>?
    private var loginPromptActive = false
    private let sshLogin = SSHLoginManager()
    private let connect: (ManagedMac, DesktopLogin, Bool) -> Void
    private let grid: ([(ManagedMac, DesktopLogin)]) -> Void
    private let quick: () -> Void
    private let tunnelDesktop: (ManagedMac, DesktopLogin, SSHLogin) -> Void
    private let tunnelWindow: (ManagedMac, SSHLogin) -> Void
    private let focusConnection: (String) -> Bool

    init(connect: @escaping (ManagedMac, DesktopLogin, Bool) -> Void,
         grid: @escaping ([(ManagedMac, DesktopLogin)]) -> Void, quick: @escaping () -> Void,
         tunnelDesktop: @escaping (ManagedMac, DesktopLogin, SSHLogin) -> Void,
         tunnelWindow: @escaping (ManagedMac, SSHLogin) -> Void,
         focusConnection: @escaping (String) -> Bool = { _ in false }) {
        self.connect = connect
        self.grid = grid
        self.quick = quick
        self.tunnelDesktop = tunnelDesktop
        self.tunnelWindow = tunnelWindow
        self.focusConnection = focusConnection
        super.init()
        window.title = localized("设备与任务")
        window.minSize = NSSize(width: 900, height: 600)
        window.isReleasedWhenClosed = false
        makeLayout()
        load()
        refresh()
        window.center()
        timer = Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(runNext), userInfo: nil, repeats: true)
    }

    func show() { window.makeKeyAndOrderFront(nil) }

    var cliDevices: [ManagedMac] { data.devices }

    func cliTasks(for mac: ManagedMac) -> [CLITask] {
        data.jobs.reversed().compactMap { job in
            guard job.devices.contains(where: { $0.id == mac.id }) else { return nil }
            let result = job.results.first { $0.deviceID == mac.id }
            let state = job.finished != nil ? (job.started == nil ? "canceled" : "finished") :
                (job.started == nil ? "pending" : "running")
            return CLITask(id: job.id, action: job.plan.action.rawValue, state: state,
                           scheduledAt: Int64(job.scheduled.timeIntervalSince1970), succeeded: result?.succeeded)
        }
    }

    func cliSSHLogin(_ mac: ManagedMac) async throws -> SSHLogin? {
        try await sshLogin.reusableLogin(to: mac)
    }

    private var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Remote Window", isDirectory: true)
            .appendingPathComponent("fleet.json")
    }

    private func load() {
        do {
            data = try JSONDecoder().decode(FleetData.self, from: Data(contentsOf: fileURL))
            var interrupted = false
            for index in data.jobs.indices {
                guard data.jobs[index].started != nil, data.jobs[index].finished == nil else { continue }
                data.jobs[index].finished = Date()
                interrupted = true
                data.jobs[index].results.append(TaskResult(host: localized("客户端"), succeeded: false,
                    output: localized("上次运行中断。请核对远端状态后手动重试未确认的目标。")))
            }
            if interrupted { _ = save() }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        } catch {
            alert(localized("无法读取设备和任务"), error.localizedDescription)
        }
    }

    @discardableResult
    private func save() -> Bool {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(data).write(to: fileURL, options: .atomic)
            return true
        } catch {
            status.stringValue = localized("无法保存设备和任务。%1$@", String(describing: error.localizedDescription))
            return false
        }
    }

    private func button(_ title: String, _ action: Selector, kind: FleetButton.Kind = .plain,
                        symbol: String? = nil) -> FleetButton {
        FleetButton(title, kind: kind, symbol: symbol, target: self, action: action)
    }

    private func stack(_ views: [NSView], vertical: Bool = false, spacing: CGFloat = 10) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = spacing
        if vertical {
            stack.orientation = .vertical
            stack.alignment = .leading
        } else {
            stack.alignment = .centerY
        }
        return stack
    }

    private func label(_ text: String, size: CGFloat = 14, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        return field
    }

    private func scroll(_ table: NSTableView, columns: [(String, CGFloat)]) -> NSScrollView {
        for (key, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = localized(key)
            column.width = width
            column.minWidth = key == "最近诊断" ? 82 : 54
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.style = .plain
        table.rowHeight = table === devices ? 37 : 32
        table.intercellSpacing = NSSize(width: 10, height: 2)
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        return scroll
    }

    private func makeLayout() {
        window.backgroundColor = .fleetBackground
        window.titlebarAppearsTransparent = true
        let quickButton = button(localized("快速连接"), #selector(openQuick), symbol: "arrow.up.right")
        let titleAction = NSTitlebarAccessoryViewController()
        titleAction.layoutAttribute = .right
        quickButton.frame = CGRect(origin: .zero, size: quickButton.intrinsicContentSize)
        titleAction.view = quickButton
        window.addTitlebarAccessoryViewController(titleAction)

        status.font = .systemFont(ofSize: 13)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        let heading = stack([label(localized("远程设备"), size: 27, weight: .bold), status], vertical: true, spacing: 3)
        let top = stack([heading, NSView(), button(localized("发现设备"), #selector(discover)),
                         button(localized("添加设备"), #selector(add), kind: .secondary, symbol: "plus")], spacing: 12)

        let deviceSection = makeDeviceList()
        let inspector = makeInspector()
        let upper = columns(left: deviceSection, right: inspector, leftRatio: 0.55, spacing: 31)
        upper.heightAnchor.constraint(greaterThanOrEqualToConstant: 237).isActive = true

        taskCancelButton = button(localized("取消待运行任务"), #selector(cancelJob))
        taskExportButton = button(localized("导出结果"), #selector(exportResults))
        let history = stack([label(localized("任务记录"), size: 22, weight: .bold), NSView(),
                             taskCancelButton, taskExportButton], spacing: 14)
        let lower = makeTaskPanels()
        lower.heightAnchor.constraint(greaterThanOrEqualToConstant: 153).isActive = true

        let content = stack([top, upper, history, lower], vertical: true, spacing: 13)
        content.setCustomSpacing(20, after: top)
        content.setCustomSpacing(23, after: upper)
        content.translatesAutoresizingMaskIntoConstraints = false
        let root = window.contentView!
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 15),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            top.widthAnchor.constraint(equalTo: content.widthAnchor),
            upper.widthAnchor.constraint(equalTo: content.widthAnchor),
            history.widthAnchor.constraint(equalTo: content.widthAnchor),
            lower.widthAnchor.constraint(equalTo: content.widthAnchor)
        ])
        let height = upper.heightAnchor.constraint(equalTo: root.heightAnchor, multiplier: 0.43)
        height.priority = .defaultHigh
        height.isActive = true
    }

    private func makeDeviceList() -> NSView {
        filter.placeholderString = localized("搜索设备、地址或标签")
        filter.delegate = self
        filter.setContentHuggingPriority(.defaultLow, for: .horizontal)
        group.target = self
        group.action = #selector(refilter)
        group.widthAnchor.constraint(equalToConstant: 132).isActive = true
        let filters = stack([filter, group], spacing: 12)
        devices.allowsMultipleSelection = true
        devices.registerForDraggedTypes([.fileURL])
        devices.target = self
        devices.doubleAction = #selector(control)
        let deviceScroll = scroll(devices, columns: [("设备", 192), ("地址与端口", 165), ("最近诊断", 111)])
        let devicePanel = scrollPanel(deviceScroll)
        let panel = stack([filters, devicePanel], vertical: true, spacing: 10)
        filters.widthAnchor.constraint(equalTo: panel.widthAnchor).isActive = true
        devicePanel.widthAnchor.constraint(equalTo: panel.widthAnchor).isActive = true
        devicePanel.heightAnchor.constraint(greaterThanOrEqualToConstant: 125).isActive = true
        emptyDevices = fleetEmptyState(symbol: "desktopcomputer", text: localized("暂无设备"), overlaying: devicePanel)
        return panel
    }

    private func makeInspector() -> NSView {
        deviceName.font = .systemFont(ofSize: 23, weight: .semibold)
        deviceAddress.font = .systemFont(ofSize: 14)
        deviceAddress.textColor = .secondaryLabelColor
        for field in [deviceName, deviceAddress, deviceGroup, deviceSSH, deviceNotes] {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        deviceNotes.font = .systemFont(ofSize: 12)
        deviceNotes.textColor = .secondaryLabelColor

        let metadata = NSGridView(views: [
            [label(localized("分组"), size: 13, color: .secondaryLabelColor), deviceGroup],
            [label(localized("SSH 账号"), size: 13, color: .secondaryLabelColor), deviceSSH]
        ])
        metadata.columnSpacing = 16
        metadata.rowSpacing = 3
        metadata.column(at: 0).xPlacement = .leading
        deviceMetadata = metadata
        let texts = stack([deviceName, deviceAddress, metadata, deviceNotes], vertical: true, spacing: 5)
        texts.setCustomSpacing(9, after: deviceAddress)
        deviceImage.symbolConfiguration = .init(pointSize: 54, weight: .light, scale: .large)
        deviceImage.contentTintColor = .secondaryLabelColor
        deviceImage.imageScaling = .scaleProportionallyDown
        deviceImage.widthAnchor.constraint(equalToConstant: 85).isActive = true
        deviceImage.heightAnchor.constraint(equalToConstant: 70).isActive = true
        deviceMenuButton = button(localized("设备设置"), #selector(showDeviceMenu(_:)), symbol: "ellipsis")
        deviceMenuButton.imagePosition = .imageTrailing
        deviceMenuButton.toolTip = localized("编辑设备资料或移除设备")
        let hero = stack([deviceImage, texts, NSView(), deviceMenuButton], spacing: 10)
        hero.alignment = .top

        let control = button(localized("控制桌面"), #selector(control), kind: .primary)
        control.toolTip = localized("打开完整远程桌面并使用本机鼠标和键盘操作")
        control.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
        let observe = button(localized("查看桌面"), #selector(observe))
        observe.toolTip = localized("只查看远端桌面画面，支持同时查看多台设备")
        otherConnectionButton = button(localized("其他连接"), #selector(showOtherConnections(_:)), symbol: "chevron.down")
        otherConnectionButton.imagePosition = .imageTrailing
        otherConnectionButton.toolTip = localized("通过 SSH 连接，或在苹果屏幕共享中打开")
        let sessionActions = stack([control, observe, otherConnectionButton], spacing: 8)
        remoteWindowButton = button(localized("打开远端窗口"), #selector(sshWindow), symbol: "macwindow")
        remoteWindowButton.toolTip = localized("选择远端 Mac 上已打开的应用窗口，在本机独立显示")

        configureTaskPicker()
        runTaskButton = button(localized("运行"), #selector(performAction))
        scheduleTaskButton = button(localized("定时"), #selector(schedule))
        let jobTemplates = button(localized("模板"), #selector(templates))
        let taskActions = stack([actions, NSView(), runTaskButton, scheduleTaskButton, jobTemplates], spacing: 5)
        let taskSection = stack([label(localized("管理任务"), size: 14, weight: .semibold), taskActions], vertical: true, spacing: 5)
        taskActions.widthAnchor.constraint(equalTo: taskSection.widthAnchor).isActive = true
        let separator = NSBox()
        separator.boxType = .separator
        let inspector = stack([hero, sessionActions, remoteWindowButton, separator, taskSection, NSView()], vertical: true, spacing: 9)
        inspector.setCustomSpacing(13, after: hero)
        inspector.setCustomSpacing(13, after: remoteWindowButton)
        for item in [hero, separator, taskSection] {
            item.widthAnchor.constraint(equalTo: inspector.widthAnchor).isActive = true
        }
        deviceButtons = [control, observe, actions]
        return inspector
    }

    private func configureTaskPicker() {
        actions.addItem(withTitle: localized("选择任务…"))
        for category in AdminAction.Category.allCases {
            actions.menu?.addItem(.sectionHeader(title: category.title))
            for action in AdminAction.allCases where action.category == category {
                actions.addItem(withTitle: action.title)
                actions.lastItem?.representedObject = action.rawValue
            }
        }
        actions.selectItem(at: 0)
        actions.target = self
        actions.action = #selector(updateTaskButtons)
        actions.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private var chosenTask: AdminAction? {
        (actions.selectedItem?.representedObject as? String).flatMap(AdminAction.init(rawValue:))
    }

    @objc private func updateTaskButtons() {
        let selected = selectedDevices
        let enabled = chosenTask != nil && !selected.isEmpty
        runTaskButton.isEnabled = enabled
        scheduleTaskButton.isEnabled = enabled
        let needsSetup = chosenTask?.requiresSSH == true && selected.contains { !$0.validSSH }
        let hint = needsSetup ? localized("先填写所选设备的 SSH 账号，再继续任务") : nil
        runTaskButton.toolTip = hint
        scheduleTaskButton.toolTip = hint
    }

    private func makeTaskPanels() -> NSView {
        let taskScroll = scroll(tasks, columns: [("计划时间", 146), ("任务", 142), ("目标", 75), ("状态", 80)])
        let taskPanel = scrollPanel(taskScroll)
        emptyTasks = fleetEmptyState(symbol: "tray", text: localized("暂无任务记录"), overlaying: taskPanel)
        return columns(left: taskPanel, right: taskResults, leftRatio: 0.56, spacing: 24)
    }

    private func scrollPanel(_ scroll: NSScrollView) -> NSView {
        let panel = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: panel.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor)
        ])
        return panel
    }

    private func columns(left: NSView, right: NSView, leftRatio: CGFloat, spacing: CGFloat) -> NSView {
        let columnView = NSView()
        for view in [left, right] {
            view.translatesAutoresizingMaskIntoConstraints = false
            columnView.addSubview(view)
        }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: columnView.leadingAnchor),
            left.topAnchor.constraint(equalTo: columnView.topAnchor),
            left.bottomAnchor.constraint(equalTo: columnView.bottomAnchor),
            left.widthAnchor.constraint(equalTo: columnView.widthAnchor, multiplier: leftRatio),
            right.leadingAnchor.constraint(equalTo: left.trailingAnchor, constant: spacing),
            right.trailingAnchor.constraint(equalTo: columnView.trailingAnchor),
            right.topAnchor.constraint(equalTo: columnView.topAnchor),
            right.bottomAnchor.constraint(equalTo: columnView.bottomAnchor)
        ])
        return columnView
    }

    private var showing: [ManagedMac] {
        let needle = filter.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedGroup = group.indexOfSelectedItem > 0 ? group.titleOfSelectedItem : nil
        return data.devices.filter { mac in
            (selectedGroup == nil || mac.groupNames.contains(selectedGroup!)) &&
            (needle.isEmpty || [mac.name, mac.host, mac.groups, mac.notes].contains { $0.localizedCaseInsensitiveContains(needle) })
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    private var selectedDevices: [ManagedMac] {
        let rows = showing
        return devices.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    private var history: [AdminJob] { Array(data.jobs.reversed()) }
    private var selectedJob: AdminJob? { history.indices.contains(tasks.selectedRow) ? history[tasks.selectedRow] : nil }

    private func refresh() {
        let selectedGroup = group.titleOfSelectedItem
        group.removeAllItems()
        group.addItem(withTitle: localized("所有设备"))
        let names = Set(data.devices.flatMap(\.groupNames)).filter { $0 != localized("所有设备") }
        group.addItems(withTitles: names.sorted())
        if let selectedGroup { group.selectItem(withTitle: selectedGroup) }
        reloadDevices()
        refreshTasks()
    }

    private func reloadDevices() {
        let current = showing
        var selection = IndexSet(current.enumerated().compactMap { selectedDeviceIDs.contains($0.element.id) ? $0.offset : nil })
        if selection.isEmpty && !current.isEmpty { selection.insert(0) }
        reloadingDevices = true
        devices.reloadData()
        devices.selectRowIndexes(selection, byExtendingSelection: false)
        reloadingDevices = false
        selectedDeviceIDs = Set(selectedDevices.map(\.id))
        status.stringValue = localized("%1$@ 台设备", String(describing: current.count))
        emptyDevices.isHidden = !current.isEmpty
        showDevice()
    }

    private func endpointLabel(_ mac: ManagedMac) -> String {
        let host = mac.host.contains(":") ? "[\(mac.host)]" : mac.host
        return "\(host):\(mac.vncPort)"
    }

    private func hardwareImage(_ mac: ManagedMac?) -> NSImage? {
        let name = mac?.label.lowercased() ?? ""
        let symbol: String
        if name.contains("mac mini") || name.contains("macmini") {
            if let macMiniImage { return macMiniImage }
            symbol = "macmini.fill"
        }
        else if name.contains("macbook") { symbol = "laptopcomputer" }
        else { symbol = "desktopcomputer" }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
    }

    private func showDevice() {
        let selection = selectedDevices
        let mac = selection.count == 1 ? selection.first : nil
        if let mac { deviceName.stringValue = mac.label }
        else { deviceName.stringValue = selection.isEmpty ? localized("选择设备") : localized("已选 %1$@ 台设备", String(describing: selection.count)) }
        deviceAddress.stringValue = mac.map(endpointLabel) ?? ""
        deviceAddress.isHidden = mac == nil
        deviceMetadata.isHidden = mac == nil
        deviceGroup.stringValue = mac.flatMap { $0.groups.isEmpty ? nil : $0.groups } ?? "—"
        deviceSSH.stringValue = mac.map { $0.validSSH ? $0.sshUser : localized("未配置") } ?? ""
        deviceNotes.stringValue = mac?.notes ?? ""
        deviceNotes.toolTip = mac?.notes
        deviceNotes.isHidden = deviceNotes.stringValue.isEmpty
        deviceImage.image = hardwareImage(mac)
        for control in deviceButtons { control.isEnabled = !selection.isEmpty }
        deviceMenuButton.isEnabled = !selection.isEmpty
        otherConnectionButton.isEnabled = selection.count == 1
        remoteWindowButton.isEnabled = selection.count == 1
        updateTaskButtons()
    }

    @objc private func showDeviceMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let editItem = menu.addItem(withTitle: localized("编辑设备"), action: #selector(edit), keyEquivalent: "")
        editItem.target = self
        editItem.isEnabled = selectedDevices.count == 1
        let removeItem = menu.addItem(withTitle: selectedDevices.count > 1 ? localized("移除所选设备") : localized("移除设备"),
                                      action: #selector(remove), keyEquivalent: "")
        removeItem.target = self
        removeItem.isEnabled = !selectedDevices.isEmpty
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 3), in: sender)
    }

    private func refreshTasks(select id: UUID? = nil) {
        let selection = id ?? selectedJob?.id
        tasks.reloadData()
        if let selection, let row = history.firstIndex(where: { $0.id == selection }) {
            tasks.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        showTask()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === devices ? showing.count : history.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        FleetRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let key = column?.identifier.rawValue else { return nil }
        if tableView === devices {
            let rows = showing
            guard rows.indices.contains(row) else { return nil }
            let mac = rows[row]
            switch key {
            case "设备":
                let icon = NSImageView(image: hardwareImage(mac) ?? NSImage())
                icon.symbolConfiguration = .init(pointSize: 24, weight: .regular, scale: .medium)
                icon.contentTintColor = .secondaryLabelColor
                icon.imageScaling = .scaleProportionallyDown
                icon.widthAnchor.constraint(equalToConstant: 40).isActive = true
                icon.heightAnchor.constraint(equalToConstant: 25).isActive = true
                return cell([icon, label(mac.label, size: 14, weight: .medium)], trailingText: mac.label, inset: 15)
            case "地址与端口":
                let address = endpointLabel(mac)
                let text = label(address, color: .secondaryLabelColor)
                text.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
                return cell([text], trailingText: address)
            default:
                let result = data.jobs.reversed().lazy.filter({ $0.plan.action == .check })
                    .compactMap { $0.results.first { $0.deviceID == mac.id } }.first
                let text = result.map { $0.succeeded ? localized("端口可达") : localized("连接失败") } ?? localized("未检查")
                let dot = NSImageView(image: NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil) ?? NSImage())
                dot.symbolConfiguration = .init(pointSize: 7, weight: .regular)
                dot.contentTintColor = result.map { $0.succeeded ? .systemGreen : .systemRed } ?? .tertiaryLabelColor
                return cell([dot, label(text, size: 13, color: .secondaryLabelColor)], trailingText: text, inset: 1)
            }
        }
        let rows = history
        guard rows.indices.contains(row) else { return nil }
        let job = rows[row]
        let text: String
        switch key {
        case "计划时间": text = job.scheduled.formatted(date: .abbreviated, time: .shortened)
        case "任务": text = job.plan.action.title
        case "目标": text = String(job.devices.count)
        default:
            if job.finished != nil {
                if job.started == nil { text = localized("已取消") }
                else { text = job.results.allSatisfy(\.succeeded) ? localized("成功") : localized("有失败") }
            } else { text = job.started == nil ? localized("等待") : localized("运行中") }
        }
        return cell([label(text, size: 13)], trailingText: text, inset: key == "计划时间" ? 15 : 2)
    }

    private func cell(_ views: [NSView], trailingText: String, inset: CGFloat = 2) -> NSView {
        let view = NSView()
        view.toolTip = trailingText
        for case let field as NSTextField in views {
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let row = stack(views, spacing: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            row.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -3),
            row.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if notification.object as? NSTableView === tasks {
            showTask()
        } else if !reloadingDevices {
            selectedDeviceIDs = Set(selectedDevices.map(\.id))
            showDevice()
        }
    }

    private func showTask() {
        emptyTasks.isHidden = !data.jobs.isEmpty
        let current = selectedJob
        taskCancelButton.isEnabled = current.map { $0.started == nil && $0.finished == nil } ?? false
        taskExportButton.isEnabled = current.map { !$0.results.isEmpty } ?? false
        taskResults.show(current)
    }

    func controlTextDidChange(_ notification: Notification) { refilter() }
    @objc private func refilter() { reloadDevices() }
    @objc private func openQuick() { quick() }
    @objc private func add() { editDevice(nil) }
    @objc private func edit() {
        guard selectedDevices.count == 1, let mac = selectedDevices.first else { alert(localized("请选择一台设备")); return }
        editDevice(mac)
    }

    private func editDevice(_ mac: ManagedMac?) {
        let labels = [localized("名称"), localized("主机或 IP"), localized("VNC 端口"), localized("SSH 账号"), localized("SSH 端口"), localized("分组（逗号分隔）"), localized("备注"), localized("唤醒用 MAC 地址"), localized("唤醒广播 IP")]
        let values = [mac?.name ?? "", mac?.host ?? "", String(mac?.vncPort ?? 5900),
                      mac?.sshUser ?? "", String(mac?.sshPort ?? 22), mac?.groups ?? "", mac?.notes ?? "",
                      mac?.wakeMAC ?? "", mac?.wakeBroadcast ?? ""]
        let fields = values.map { NSTextField(string: $0) }
        let grid = NSGridView(views: zip(labels, fields).map { [NSTextField(labelWithString: $0.0), $0.1] })
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        fields[0].widthAnchor.constraint(equalToConstant: 240).isActive = true
        var updated: ManagedMac?
        let form = FleetFormPanel(title: mac == nil ? localized("添加远程设备") : localized("编辑设备"),
                                  explanation: "", form: grid, primary: localized("保存"), firstResponder: fields[0]) {
            let valuesInForm = fields.map { $0.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let vnc = UInt16(valuesInForm[2]), let ssh = UInt16(valuesInForm[4]), vnc > 0, ssh > 0 else {
                throw RemoteError(localized("请输入 1–65535 之间的端口。"))
            }
            let item = ManagedMac(id: mac?.id ?? UUID(), name: valuesInForm[0], host: valuesInForm[1], vncPort: vnc,
                                  sshUser: valuesInForm[3], sshPort: ssh, groups: valuesInForm[5], notes: valuesInForm[6],
                                  wakeMAC: valuesInForm[7].isEmpty ? nil : valuesInForm[7],
                                  wakeBroadcast: valuesInForm[8].isEmpty ? nil : valuesInForm[8])
            guard item.validHost, item.sshUser.isEmpty || item.validSSH else {
                throw RemoteError(localized("主机地址或 SSH 账号无效。"))
            }
            updated = item
        }
        guard form.runModal(), let item = updated else { return }
        if let index = data.devices.firstIndex(where: { $0.id == item.id }) { data.devices[index] = item }
        else { data.devices.append(item) }
        selectedDeviceIDs = [item.id]
        _ = save()
        refresh()
    }

    @objc private func remove() {
        let ids = Set(selectedDevices.map(\.id))
        if ids.isEmpty { return }
        data.devices.removeAll { ids.contains($0.id) }
        _ = save()
        refresh()
    }

    @objc private func control() { openScreens(observe: false) }
    @objc private func observe() { openScreens(observe: true) }

    private func openScreens(observe: Bool) {
        let selection = selectedDevices
        guard !selection.isEmpty else { alert(localized("请选择设备")); return }
        guard !loginPromptActive else { return }
        let selected = selection.filter { !focusConnection($0.host) }
        guard !selected.isEmpty else { return }
        if observe && selected.count > 12 { alert(localized("一次最多观察 12 台设备")); return }
        loginPromptActive = true
        Task {
            defer { loginPromptActive = false }
            let title = observe ? localized("查看远程桌面") : localized("控制远程桌面")
            let targets: [(ManagedMac, DesktopLogin)]
            if selected.count == 1, let mac = selected.first {
                let endpoint = DesktopEndpoint(host: mac.host, port: mac.vncPort)
                guard let login = await promptDesktopLogin(in: window, title: title, message: mac.label,
                                                            endpoint: endpoint, username: mac.sshUser) else { return }
                targets = [(mac, login)]
            } else {
                var stored: [(ManagedMac, DesktopLogin)] = []
                for mac in selected {
                    let endpoint = DesktopEndpoint(host: mac.host, port: mac.vncPort)
                    guard let login = try? await DesktopCredentials.shared.read(for: endpoint) else { break }
                    stored.append((mac, login))
                }
                if stored.count == selected.count {
                    let choice = NSAlert()
                    choice.messageText = title
                    choice.informativeText = localized("%1$@ 台设备已有各自的登录资料。", String(describing: selected.count))
                    choice.addButton(withTitle: localized("使用已保存的账号"))
                    choice.addButton(withTitle: localized("手动输入"))
                    choice.addButton(withTitle: localized("取消"))
                    let result = choice.runModal()
                    if result == .alertThirdButtonReturn { return }
                    if result == .alertFirstButtonReturn {
                        openScreens(stored, observe: observe)
                        return
                    }
                }
                guard let login = await promptDesktopLogin(in: window, title: title,
                    message: localized("向所选设备使用同一组登录资料。可逐台连接并保存各自的账号。")) else { return }
                targets = selected.map { ($0, login) }
            }
            openScreens(targets, observe: observe)
        }
    }

    private func openScreens(_ targets: [(ManagedMac, DesktopLogin)], observe: Bool) {
        if observe && targets.count > 1 { grid(targets) }
        else { for (mac, login) in targets { connect(mac, login, observe) } }
    }

    @objc private func showOtherConnections(_ sender: NSButton) {
        let menu = NSMenu()
        for (title, action) in [(localized("SSH · 完整桌面"), #selector(sshDesktop)),
                                (localized("苹果屏幕共享"), #selector(systemSharing))] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 3), in: sender)
    }

    @objc private func sshDesktop() {
        guard !loginPromptActive, selectedDevices.count == 1, let selected = selectedDevices.first,
              !focusConnection(selected.host) else { return }
        loginPromptActive = true
        Task {
            defer { loginPromptActive = false }
            guard let mac = configureSSH(for: [selected], operation: localized("连接远程桌面"))?.first else { return }
            guard let ssh = await connectSSH(mac) else { return }
            let endpoint = DesktopEndpoint(host: mac.host, port: mac.vncPort)
            if let login = await promptDesktopLogin(in: window, title: localized("SSH · 完整桌面"), message: mac.label,
                                                    endpoint: endpoint, username: mac.sshUser) {
                tunnelDesktop(mac, login, ssh)
            }
        }
    }

    @objc private func sshWindow() {
        guard !loginPromptActive, selectedDevices.count == 1, let selected = selectedDevices.first else { return }
        loginPromptActive = true
        Task {
            defer { loginPromptActive = false }
            guard let mac = configureSSH(for: [selected], operation: localized("打开远端窗口"))?.first,
                  let ssh = await connectSSH(mac) else { return }
            tunnelWindow(mac, ssh)
        }
    }

    func connectSSH(_ mac: ManagedMac) async -> SSHLogin? {
        do { return try await sshLogin.login(to: mac) }
        catch {
            alert(localized("无法连接 SSH"), error.localizedDescription)
            return nil
        }
    }

    func promptWindowPairing(_ mac: ManagedMac) async -> String? {
        let token = NSSecureTextField()
        token.placeholderString = localized("配对码")
        token.widthAnchor.constraint(equalToConstant: 350).isActive = true
        var code = ""
        let pairing = FleetFormPanel(title: localized("打开远端窗口"),
            explanation: localized("请在 %1$@ 的 Remote Window Host 点击「开始共享」，然后输入配对码。可以切回整桌面窗口查看。", String(describing: mac.label)),
            form: token, primary: localized("查找窗口"), firstResponder: token) {
            code = token.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { throw RemoteError(localized("请输入配对码。")) }
        }
        return await pairing.present(on: window) ? code : nil
    }

    private func configureSSH(for targets: [ManagedMac], operation: String) -> [ManagedMac]? {
        var configured = targets
        for index in targets.indices where !targets[index].validSSH {
            let mac = targets[index]
            guard mac.validHost else {
                alert(localized("远端地址无效"), localized("请在「设备设置 → 编辑设备」中更新 %1$@ 的地址。", String(describing: mac.label)))
                return nil
            }
            let account = NSTextField(string: mac.sshUser)
            account.placeholderString = localized("远端 Mac 的登录短名称")
            let port = NSTextField(string: String(mac.sshPort == 0 ? 22 : mac.sshPort))
            let form = NSGridView(views: [
                [NSTextField(labelWithString: localized("SSH 账号")), account],
                [NSTextField(labelWithString: localized("SSH 端口")), port]
            ])
            form.columnSpacing = 12
            form.rowSpacing = 9
            form.column(at: 0).xPlacement = .trailing
            form.column(at: 1).xPlacement = .fill
            account.widthAnchor.constraint(equalToConstant: 235).isActive = true
            var item = mac
            let prompt = FleetFormPanel(title: localized("为 %1$@ 配置 SSH", String(describing: mac.label)),
                explanation: localized("要继续「%1$@」，请在远端 Mac 的「系统设置 → 通用 → 共享」中开启远程登录，并填写登录短名称。", String(describing: operation)),
                form: form, primary: localized("保存并继续"), firstResponder: account) {
                item.sshUser = account.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                item.sshPort = UInt16(port.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                guard item.validSSH else {
                    throw RemoteError(localized("请输入有效的 SSH 账号和 1–65535 之间的端口。"))
                }
            }
            guard prompt.runModal() else { return nil }
            configured[index] = item
        }
        let updates = zip(targets, configured).filter { !$0.0.validSSH }.map { $0.1 }
        guard !updates.isEmpty else { return configured }
        let previous = data.devices
        for item in updates {
            guard let index = data.devices.firstIndex(where: { $0.id == item.id }) else {
                data.devices = previous
                return nil
            }
            data.devices[index] = item
        }
        guard save() else {
            data.devices = previous
            alert(localized("无法保存 SSH 配置"), status.stringValue)
            return nil
        }
        reloadDevices()
        return configured
    }

    @objc private func systemSharing() {
        guard selectedDevices.count == 1, let mac = selectedDevices.first else { alert(localized("请选择一台设备")); return }
        guard !focusConnection(mac.host) else { return }
        Task {
            do { try await openSystemScreenSharing(DesktopEndpoint(host: mac.host, port: mac.vncPort)) }
            catch { alert(localized("系统屏幕共享无法启动"), error.localizedDescription) }
        }
    }

    @objc private func discover() {
        guard browser == nil else { return }
        discovered = []
        let browser = NetServiceBrowser()
        self.browser = browser
        browser.delegate = self
        browser.searchForServices(ofType: "_rfb._tcp.", inDomain: "local.")
        status.stringValue = localized("正在发现局域网中提供 VNC 的设备…")
        Task {
            try? await Task.sleep(for: .seconds(5))
            browser.stop()
            for service in resolvedServices { service.stop() }
            resolvedServices = []
            self.browser = nil
            offerDiscovered()
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        resolvedServices.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let hostname = sender.hostName, let port = UInt16(exactly: sender.port), port > 0 else { return }
        let item = ManagedMac(name: sender.name, host: hostname, vncPort: port, sshUser: "", groups: "", notes: "")
        if item.validHost && !discovered.contains(where: { $0.host == hostname && $0.vncPort == port }) {
            discovered.append(item)
        }
    }

    private func offerDiscovered() {
        let new = discovered.filter { found in !data.devices.contains { $0.host == found.host && $0.vncPort == found.vncPort } }
        status.stringValue = localized("%1$@ 台可添加设备", String(describing: new.count))
        guard !new.isEmpty else { return }
        let prompt = NSAlert()
        prompt.messageText = localized("添加发现的设备")
        prompt.informativeText = new.map { localized("%1$@ · %2$@", String(describing: $0.label), String(describing: $0.host)) }.joined(separator: "\n")
        prompt.addButton(withTitle: localized("全部添加"))
        prompt.addButton(withTitle: localized("取消"))
        if prompt.runModal() == .alertFirstButtonReturn {
            data.devices.append(contentsOf: new)
            _ = save()
            refresh()
        }
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo,
                   proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        guard tableView === devices, showing.indices.contains(row), showing[row].validSSH,
              droppedFile(info) != nil else { return [] }
        tableView.setDropRow(row, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard tableView === devices, showing.indices.contains(row), let file = droppedFile(info) else { return false }
        let mac = showing[row]
        Task {
            let prompt = NSAlert()
            prompt.messageText = localized("上传 %1$@", String(describing: file.lastPathComponent))
            prompt.informativeText = localized("输入 %1$@ 上的远端目标目录。", String(describing: mac.label))
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            field.placeholderString = "/Users/\(mac.sshUser)/Downloads"
            prompt.accessoryView = field
            prompt.addButton(withTitle: localized("上传"))
            prompt.addButton(withTitle: localized("取消"))
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            let plan = AdminPlan(action: .upload, argument: field.stringValue, localPath: file.path)
            do { try plan.validate(); queue(plan, devices: [mac], scheduled: false) }
            catch { alert(localized("任务参数无效"), error.localizedDescription) }
        }
        return true
    }

    private func droppedFile(_ info: any NSDraggingInfo) -> URL? {
        let files = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return files?.count == 1 ? files?.first : nil
    }

    @objc private func performAction() { prepare(scheduled: false) }
    @objc private func schedule() { prepare(scheduled: true) }

    private func prepare(scheduled: Bool) {
        guard let action = chosenTask else { return }
        if selectedDevices.isEmpty { alert(localized("请选择任务目标")); return }
        var plan = AdminPlan(action: action)
        let prompt = NSAlert()
        prompt.messageText = action.title
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 350, height: 24))
        if let label = action.argumentLabel {
            prompt.informativeText = label
            prompt.accessoryView = field
            prompt.addButton(withTitle: localized("继续"))
            prompt.addButton(withTitle: localized("取消"))
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            plan.argument = field.stringValue
        }
        if action.requiresLocalItem {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = action != .install
            panel.canChooseFiles = action != .download
            panel.message = action == .download ? localized("选择下载保存目录") : localized("选择要发送的本地文件")
            if action == .install { panel.allowedContentTypes = [UTType(filenameExtension: "pkg") ?? .package] }
            guard panel.runModal() == .OK else { return }
            plan.localPath = panel.url?.path
        }
        do { try plan.validate() }
        catch { alert(localized("任务参数无效"), error.localizedDescription); return }
        queue(plan, devices: selectedDevices, scheduled: scheduled)
    }

    private func queue(_ plan: AdminPlan, devices: [ManagedMac], scheduled: Bool) {
        guard !devices.isEmpty else { alert(localized("请选择任务目标")); return }
        guard let targets = plan.action.requiresSSH ? configureSSH(for: devices, operation: plan.action.title) : devices else { return }
        var date = Date()
        if scheduled || plan.action.needsConfirmation {
            let prompt = NSAlert()
            prompt.messageText = scheduled ? localized("安排%1$@", String(describing: plan.action.title)) : localized("确认%1$@", String(describing: plan.action.title))
            prompt.informativeText = targets.map(\.label).joined(separator: localized("、"))
            let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 280, height: 28))
            if scheduled {
                picker.datePickerElements = [.yearMonthDay, .hourMinute]
                picker.dateValue = Date().addingTimeInterval(300)
                picker.minDate = Date()
                prompt.accessoryView = picker
            }
            prompt.addButton(withTitle: scheduled ? localized("保存任务") : localized("运行"))
            prompt.addButton(withTitle: localized("取消"))
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            if scheduled { date = picker.dateValue }
        }
        let job = AdminJob(plan: plan, devices: targets, scheduled: date)
        data.jobs.append(job)
        if !save() { data.jobs.removeLast(); return }
        refreshTasks(select: job.id)
        runNext()
    }

    @objc private func templates() {
        let prompt = NSAlert()
        prompt.messageText = localized("任务模板")
        prompt.informativeText = localized("可将选中的任务记录保存为模板。选择现有模板可在当前选中的设备上运行。")
        let list = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 310, height: 26))
        list.addItems(withTitles: data.templates.map(\.name))
        prompt.accessoryView = list
        prompt.addButton(withTitle: localized("运行模板"))
        prompt.addButton(withTitle: localized("保存所选记录"))
        prompt.addButton(withTitle: localized("取消"))
        switch prompt.runModal() {
        case .alertFirstButtonReturn:
            if data.templates.indices.contains(list.indexOfSelectedItem) {
                queue(data.templates[list.indexOfSelectedItem].plan, devices: selectedDevices, scheduled: false)
            }
        case .alertSecondButtonReturn:
            if let job = selectedJob { saveTemplate(job.plan) }
        default: break
        }
    }

    private func saveTemplate(_ plan: AdminPlan) {
        let prompt = NSAlert()
        prompt.messageText = localized("保存任务模板")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 270, height: 24))
        field.stringValue = plan.action.title
        prompt.accessoryView = field
        prompt.addButton(withTitle: localized("保存"))
        prompt.addButton(withTitle: localized("取消"))
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        data.templates.removeAll { $0.name == name }
        data.templates.append(AdminTemplate(name: name, plan: plan))
        _ = save()
    }

    @objc private func runNext() {
        guard running == nil, let index = data.jobs.indices.filter({ data.jobs[$0].started == nil &&
            data.jobs[$0].finished == nil && data.jobs[$0].scheduled <= Date() })
            .min(by: { data.jobs[$0].scheduled < data.jobs[$1].scheduled }) else { return }
        data.jobs[index].started = Date()
        if !save() { data.jobs[index].started = nil; return }
        let job = data.jobs[index]
        refreshTasks()
        running = Task {
            await withTaskGroup(of: TaskResult.self) { group in
                var targets = job.devices.makeIterator()
                for _ in 0..<min(4, job.devices.count) {
                    if let mac = targets.next() { group.addTask { await self.run(job.plan, on: mac) } }
                }
                for await result in group {
                    if let i = data.jobs.firstIndex(where: { $0.id == job.id }) {
                        data.jobs[i].results.append(result)
                        _ = save()
                        refreshTasks()
                        if job.plan.action == .check {
                            devices.reloadData(forRowIndexes: IndexSet(integersIn: 0..<devices.numberOfRows),
                                               columnIndexes: IndexSet(integer: 2))
                        }
                    }
                    if let mac = targets.next() { group.addTask { await self.run(job.plan, on: mac) } }
                }
            }
            if let i = data.jobs.firstIndex(where: { $0.id == job.id }) {
                data.jobs[i].finished = Date()
                _ = save()
            }
            running = nil
            refreshTasks()
            runNext()
        }
    }

    private func run(_ plan: AdminPlan, on mac: ManagedMac) async -> TaskResult {
        guard plan.action.requiresSSH && mac.validSSH else { return await RemoteAdmin.run(plan, on: mac) }
        do {
            guard let login = try await sshLogin.login(to: mac) else {
                return TaskResult(deviceID: mac.id, host: mac.label, succeeded: false, output: localized("已取消 SSH 连接。"))
            }
            return await RemoteAdmin.run(plan, on: mac, login: login)
        } catch {
            return TaskResult(deviceID: mac.id, host: mac.label, succeeded: false, output: error.localizedDescription)
        }
    }

    @objc private func cancelJob() {
        guard let job = selectedJob, job.started == nil, job.finished == nil,
              let index = data.jobs.firstIndex(where: { $0.id == job.id }) else { return }
        data.jobs[index].finished = Date()
        if !save() { data.jobs[index].finished = nil }
        refreshTasks()
    }

    @objc private func exportResults() {
        guard let job = selectedJob, !job.results.isEmpty else { alert(localized("请选择已有结果的任务")); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Remote Window Report.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        func field(_ value: String) -> String {
            let body = ["=", "+", "-", "@", "\t", "\r", "\n"].contains(String(value.first ?? " ")) ? "'" + value : value
            return "\"" + body.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        let rows = job.results.map { [field($0.host), field($0.succeeded ? localized("成功") : localized("失败")), field($0.output)].joined(separator: ",") }
        let csv = localized("﻿设备,状态,任务输出\r\n") + rows.joined(separator: "\r\n") + "\r\n"
        do { try csv.write(to: url, atomically: true, encoding: .utf8) }
        catch { alert(localized("无法导出任务结果"), error.localizedDescription) }
    }

    private func alert(_ title: String, _ explanation: String = "") {
        let box = NSAlert()
        box.messageText = title
        box.informativeText = explanation
        box.addButton(withTitle: localized("好"))
        box.runModal()
    }
}
