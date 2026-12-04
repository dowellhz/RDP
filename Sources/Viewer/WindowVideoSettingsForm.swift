import AppKit

@MainActor
final class WindowVideoSettingsForm: NSStackView {
    private let mode = NSPopUpButton()
    private let quality = NSPopUpButton()
    private let bitrate = NSTextField()
    private let bitrateLabel = NSTextField(labelWithString: localized("目标码率"))
    private let grid: NSGridView

    init(supportsHighResolution: Bool = false) {
        var rows = [[NSTextField(labelWithString: localized("画面模式")), mode]]
        if supportsHighResolution {
            rows.append([NSTextField(labelWithString: localized("清晰度")), quality])
        }
        rows.append([bitrateLabel, bitrate])
        grid = NSGridView(views: rows)
        super.init(frame: .zero)
        addArrangedSubview(grid)
        mode.addItems(withTitles: [localized("高性能 · H.264"), localized("兼容 · Tight JPEG")])
        if supportsHighResolution {
            quality.addItems(withTitles: [localized("标准 · 长边最多 1600 像素"), localized("高清 · Retina，长边最多 2560 像素")])
        }
        mode.target = self
        mode.action = #selector(updateControls)
        bitrate.placeholderString = localized("自动，或输入 kbps")
        bitrate.widthAnchor.constraint(equalToConstant: 235).isActive = true
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
    }

    required init?(coder: NSCoder) { nil }

    func settings() throws -> WindowVideoSettings {
        var result = WindowVideoSettings(useH264: mode.indexOfSelectedItem == 0,
                                         captureQuality: quality.indexOfSelectedItem == 1 ? .high : nil)
        guard result.useH264 else { return result }
        let value = bitrate.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return result }
        guard let kbps = Int(value) else { throw RemoteError(localized("目标码率请输入 300–20000 kbps。")) }
        result.bitrateKbps = kbps
        try result.validate()
        return result
    }

    @objc private func updateControls() {
        bitrate.isEnabled = mode.indexOfSelectedItem == 0
    }
}
