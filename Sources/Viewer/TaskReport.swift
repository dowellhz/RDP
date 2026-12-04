import Foundation

struct TaskReportRow {
    let title: String
    var value = ""
    var detail: String?
    var symbol: String?
    var succeeded: Bool?
    var usage: Double?
    var section = false
}

enum TaskReport {
    static func rows(for action: AdminAction, output: String) -> [TaskReportRow] {
        switch action {
        case .check: return ports(output)
        case .inventory: return inventory(output)
        case .storage: return volumes(output)
        case .software: return applications(output)
        case .find: return files(output)
        default: return []
        }
    }

    private static func ports(_ output: String) -> [TaskReportRow] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.components(separatedBy: " · ")
            guard parts.count == 2, parts[0].hasPrefix("VNC") || parts[0].hasPrefix("SSH") else { return nil }
            let result = parts[1]
            let reachable = result.hasPrefix("可达") || result.hasPrefix("Reachable")
            let value: String
            if reachable, let start = result.firstIndex(where: { $0 == "(" || $0 == "（" }) {
                value = localized("可达（%1$@ ms）", String(result[result.index(after: start)...].prefix(while: { !$0.isWhitespace })))
            } else {
                value = localized(reachable ? "可达" : "不可达")
            }
            return TaskReportRow(title: parts[0], value: value,
                                 detail: reachable ? nil : parts[1], symbol: "network", succeeded: reachable)
        }
    }

    private static func inventory(_ output: String) -> [TaskReportRow] {
        let types = profiler(output)
        let hardware = types["SPHardwareDataType"]?.first ?? [:]
        let software = types["SPSoftwareDataType"]?.first ?? [:]
        let graphics = types["SPDisplaysDataType"]?.compactMap { $0["sppci_model"] as? String ?? $0["_name"] as? String }
        let fields: [(String, String?, String)] = [
            (localized("机型"), hardware["machine_name"] as? String ?? oldField("Model Name", in: output), "desktopcomputer"),
            (localized("型号标识"), hardware["machine_model"] as? String ?? oldField("Model Identifier", in: output), "tag"),
            (localized("芯片"), hardware["chip_type"] as? String ?? hardware["cpu_type"] as? String
                ?? oldField("Chip", in: output) ?? oldField("Processor Name", in: output), "cpu"),
            (localized("内存"), hardware["physical_memory"] as? String ?? oldField("Memory", in: output), "memorychip"),
            ("macOS", software["os_version"] as? String ?? oldField("ProductVersion", in: output), "apple.logo"),
            (localized("系统构建"), oldField("BuildVersion", in: output), "tag"),
            (localized("图形处理器"), graphics?.joined(separator: localized("、")) ?? oldField("Chipset Model", in: output), "display")
        ]
        return fields.compactMap { label, value, symbol in
            guard let value, !value.isEmpty else { return nil }
            return TaskReportRow(title: label, value: value, symbol: symbol)
        }
    }

    private static func volumes(_ output: String) -> [TaskReportRow] {
        let lines = output.split(whereSeparator: \.isNewline)
        let kilobytes = lines.first?.contains("1024-blocks") == true
        return lines.dropFirst().compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let percentIndex = parts.firstIndex(where: { $0.hasSuffix("%") }), percentIndex >= 4,
                  let percent = Double(parts[percentIndex].dropLast()), percent.isFinite, percent >= 0 else { return nil }
            let next = percentIndex + 1
            let mountIndex = next + 2 < parts.count && parts[next + 2].hasSuffix("%") ? next + 3 : next
            guard mountIndex < parts.count else { return nil }
            let mount = parts[mountIndex...].joined(separator: " ")
            let filesystem = parts[..<(percentIndex - 3)].joined(separator: " ")
            guard filesystem.hasPrefix("/dev/") || mount.hasPrefix("/Volumes/"),
                  !mount.hasPrefix("/System/Volumes/") || mount == "/System/Volumes/Data" else { return nil }
            let title = mount == "/System/Volumes/Data" ? localized("数据卷") : mount == "/" ? localized("启动卷") : mount
            func capacity(_ index: Int) -> String {
                let text = String(parts[index])
                guard kilobytes, let blocks = Int64(text), blocks >= 0, blocks <= Int64.max / 1024 else { return text }
                return ByteCountFormatter.string(fromByteCount: blocks * 1024, countStyle: .file)
            }
            return TaskReportRow(title: title, value: localized("%1$@ 已用", String(describing: parts[percentIndex])),
                                 detail: localized("%1$@ 已用 · %2$@ 可用", String(describing: capacity(percentIndex - 2)), String(describing: capacity(percentIndex - 1))),
                                 symbol: "internaldrive", usage: min(percent / 100, 1))
        }
    }

    private static func applications(_ output: String) -> [TaskReportRow] {
        let applications = output.split(whereSeparator: \.isNewline).compactMap { line -> TaskReportRow? in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1].hasPrefix("/"), parts[1].hasSuffix(".app") else { return nil }
            let url = URL(fileURLWithPath: String(parts[1]))
            return TaskReportRow(title: url.deletingPathExtension().lastPathComponent,
                                 value: String(parts[0]), detail: url.path, symbol: "app")
        }
        if !applications.isEmpty { return applications.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
        // Earlier versions saved the human-readable profiler report.
        var rows: [TaskReportRow] = []
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("    "), !line.hasPrefix("     "), line.hasSuffix(":") {
                rows.append(TaskReportRow(title: String(line.dropLast()).trimmingCharacters(in: .whitespaces), symbol: "app"))
            } else if !rows.isEmpty {
                if let version = oldField("Version", in: String(line)) { rows[rows.count - 1].value = version }
                if let path = oldField("Location", in: String(line)) { rows[rows.count - 1].detail = path }
            }
        }
        return rows
    }

    private static func files(_ output: String) -> [TaskReportRow] {
        output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("/") }.map { line in
            let url = URL(fileURLWithPath: String(line))
            return TaskReportRow(title: url.lastPathComponent, detail: url.path, symbol: "doc")
        }
    }

    private static func profiler(_ output: String) -> [String: [[String: Any]]] {
        guard output.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
              let types = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: [[String: Any]]] else { return [:] }
        return types
    }

    private static func oldField(_ label: String, in output: String) -> String? {
        let prefix = label + ":"
        return output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix(prefix) }?
            .dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    }
}
