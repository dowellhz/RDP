import AppKit

enum WindowStreamChoice: Int, CaseIterable {
    case video
    case jpeg
    case text

    init(settings: WindowVideoSettings) {
        self = settings.useText ? .text : settings.useH264 ? .video : .jpeg
    }

    var title: String {
        switch self {
        case .video: return localized("高性能 · H.264")
        case .jpeg: return localized("兼容 · Tight JPEG")
        case .text: return localized("文本 · 低带宽")
        }
    }

    func setMode(in settings: inout WindowVideoSettings) {
        settings.useH264 = self != .jpeg
        settings.textMode = self == .text ? true : nil
    }
}

extension RemoteWindow {
    var prefersLosslessText: Bool {
        ["terminal", "终端", "終端", "iterm", "iterm2", "ghostty", "wezterm", "kitty", "alacritty"]
            .contains(app.lowercased())
    }
}

extension WindowCaptureQuality {
    var selectionTitle: String {
        switch self {
        case .standard: return localized("标准 · 长边最多 1600 像素")
        case .high: return localized("高清 · Retina，长边最多 2560 像素")
        }
    }
}

@MainActor
final class WindowVideoSettingsForm: NSStackView {
    private let mode = NSPopUpButton()
    private let quality = NSPopUpButton()
    private let bitrate = NSTextField()
    private let bitrateLabel = NSTextField(labelWithString: localized("目标码率"))
    private let grid: NSGridView
    private var qualityWasSelected = false
    private var modeWasSelected = false
    private var preferredTextRows: Set<Int> = []

    init(supportsHighResolution: Bool = false) {
        var rows = [[NSTextField(labelWithString: localized("画面模式")), mode]]
        if supportsHighResolution {
            rows.append([NSTextField(labelWithString: localized("清晰度")), quality])
        }
        rows.append([bitrateLabel, bitrate])
        grid = NSGridView(views: rows)
        super.init(frame: .zero)
        addArrangedSubview(grid)
        mode.addItems(withTitles: WindowStreamChoice.allCases.map(\.title))
        if supportsHighResolution {
            quality.addItems(withTitles: [WindowCaptureQuality.standard.selectionTitle, WindowCaptureQuality.high.selectionTitle])
            quality.target = self
            quality.action = #selector(selectQuality)
        }
        mode.target = self
        mode.action = #selector(selectMode)
        bitrate.placeholderString = localized("自动，或输入 kbps")
        bitrate.widthAnchor.constraint(equalToConstant: 235).isActive = true
        grid.columnSpacing = 12
        grid.rowSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
    }

    required init?(coder: NSCoder) { nil }

    func followWindowSelection(_ choices: NSPopUpButton, windows: [RemoteWindow]) {
        preferredTextRows = Set(windows.indices.filter { windows[$0].prefersLosslessText })
        choices.target = self
        choices.action = #selector(suggestMode(_:))
        suggestMode(choices)
    }

    func settings() throws -> WindowVideoSettings {
        let choice = WindowStreamChoice(rawValue: mode.indexOfSelectedItem) ?? .video
        var result = WindowVideoSettings(captureQuality: quality.indexOfSelectedItem == 1 ? .high : nil)
        choice.setMode(in: &result)
        guard choice == .video else { return result }
        let value = bitrate.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return result }
        guard let kbps = Int(value) else { throw RemoteError(localized("目标码率请输入 300–20000 kbps。")) }
        result.bitrateKbps = kbps
        try result.validate()
        return result
    }

    @objc private func suggestMode(_ choices: NSPopUpButton) {
        guard !modeWasSelected else { return }
        let choice: WindowStreamChoice = preferredTextRows.contains(choices.indexOfSelectedItem) ? .text : .video
        mode.selectItem(at: choice.rawValue)
        updateControls()
    }

    @objc private func selectMode() {
        modeWasSelected = true
        updateControls()
    }

    private func updateControls() {
        bitrate.isEnabled = mode.indexOfSelectedItem == WindowStreamChoice.video.rawValue
        if !qualityWasSelected && quality.numberOfItems > 1 {
            quality.selectItem(at: mode.indexOfSelectedItem == WindowStreamChoice.text.rawValue ? 1 : 0)
        }
    }

    @objc private func selectQuality() { qualityWasSelected = true }
}
