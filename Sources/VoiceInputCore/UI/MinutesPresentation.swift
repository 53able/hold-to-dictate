import AppKit
import DictationCore

@MainActor
final class MinutesSettingsMenu: NSObject {
    let menu = NSMenu(title: "議事録設定")
    private let overlay = NSMenuItem(title: "オーバーレイ（端末内AIで文脈を判定）", action: nil, keyEquivalent: "")
    private let presets = NSMenuItem(title: "無音時間のプリセット", action: nil, keyEquivalent: "")
    private let sliders = NSMenuItem()
    private let line = NSSlider(value: 8, minValue: 3, maxValue: 30, target: nil, action: nil)
    private let paragraph = NSSlider(value: 20, minValue: 10, maxValue: 50, target: nil, action: nil)
    private let lineLabel = NSTextField(labelWithString: "")
    private let paragraphLabel = NSTextField(labelWithString: "")
    private var shortcutItems: [NSMenuItem] = []
    var onOverlay: (() -> Void)?
    var onSilence: ((MinutesSilenceSettings) -> Void)?
    var onShortcut: ((MinutesShortcut) -> Void)?

    override init() {
        super.init()
        menu.autoenablesItems = false
        let lockNotice = NSMenuItem(title: "画面ロックだけでは録音が続く場合があります", action: nil, keyEquivalent: "")
        lockNotice.isEnabled = false
        menu.addItem(lockNotice)
        overlay.target = self
        overlay.action = #selector(toggleOverlay)
        menu.addItem(overlay)

        let presetMenu = NSMenu()
        let names = ["速い会話", "標準", "ゆっくり", "考えながら"]
        for (preset, title) in zip(MinutesSilenceSettings.Preset.allCases, names) {
            let item = NSMenuItem(title: title, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.tag = preset.rawValue
            item.target = self
            presetMenu.addItem(item)
        }
        presets.submenu = presetMenu
        menu.addItem(presets)

        line.setAccessibilityLabel("改行までの無音")
        paragraph.setAccessibilityLabel("段落分けまでの無音")
        let stack = NSStackView(views: [lineLabel, line, paragraphLabel, paragraph])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 16, bottom: 8, right: 16)
        stack.frame = NSRect(x: 0, y: 0, width: 230, height: 94)
        for slider in [line, paragraph] {
            slider.target = self
            slider.action = #selector(changeSliders)
            slider.isContinuous = false
            slider.widthAnchor.constraint(equalToConstant: 190).isActive = true
        }
        sliders.view = stack
        menu.addItem(sliders)

        let shortcut = NSMenuItem(title: "開始・停止のショートカット", action: nil, keyEquivalent: "")
        let shortcutMenu = NSMenu()
        for choice in MinutesShortcut.allCases {
            let item = NSMenuItem(title: choice.title, action: #selector(selectShortcut(_:)), keyEquivalent: "")
            item.tag = Int(choice.rawValue)
            item.target = self
            shortcutItems.append(item)
            shortcutMenu.addItem(item)
        }
        shortcut.submenu = shortcutMenu
        menu.addItem(shortcut)
    }

    func render(overlayEnabled: Bool, silence: MinutesSilenceSettings, shortcut: MinutesShortcut) {
        overlay.state = overlayEnabled ? .on : .off
        presets.isHidden = overlayEnabled
        sliders.isHidden = overlayEnabled
        line.integerValue = silence.lineTenths
        paragraph.minValue = Double(max(10, silence.lineTenths + 1))
        paragraph.integerValue = silence.paragraphTenths
        lineLabel.stringValue = "自動改行  \(Self.seconds(silence.lineTenths)) 秒"
        paragraphLabel.stringValue = "自動段落分け  \(Self.seconds(silence.paragraphTenths)) 秒"
        for item in shortcutItems {
            item.state = item.tag == Int(shortcut.rawValue) ? .on : .off
        }
    }

    @objc private func toggleOverlay() { onOverlay?() }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let preset = MinutesSilenceSettings.Preset(rawValue: sender.tag) else { return }
        onSilence?(MinutesSilenceSettings(preset: preset))
    }

    @objc private func changeSliders() {
        onSilence?(MinutesSilenceSettings(lineTenths: Int(line.doubleValue.rounded()),
                                         paragraphTenths: Int(paragraph.doubleValue.rounded())))
    }

    @objc private func selectShortcut(_ sender: NSMenuItem) {
        guard let choice = MinutesShortcut(rawValue: Int64(sender.tag)) else { return }
        onShortcut?(choice)
    }

    private static func seconds(_ tenths: Int) -> String {
        (Double(tenths) / 10).formatted(.number.precision(.fractionLength(1)))
    }
}

@MainActor
final class MinutesOverlay: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private let showPanel: @MainActor (NSPanel) -> Void
    private let status = NSTextField(labelWithString: "")
    private let draft = NSTextField(wrappingLabelWithString: "")
    private let activityLabel = NSTextField(wrappingLabelWithString: "")
    private let warningLabel = NSTextField(wrappingLabelWithString: "")
    private let buttons = NSStackView()
    private var warning: MinutesStopPolicy.Warning?
    private var didPlacePanel = false
    private var isApplyingFrame = false
    /// The complete draft that `draft` currently shows the end of.
    private var shownPreview = ""
    private static let draftLines = 3
    private static let draftWidth: CGFloat = 355
    var onResponse: ((MinutesStopPolicy.Response, MinutesStopPolicy.Warning) -> Void)?

    init(showPanel: @escaping @MainActor (NSPanel) -> Void = { $0.orderFrontRegardless() }) {
        self.showPanel = showPanel
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.delegate = self
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        status.lineBreakMode = .byTruncatingTail
        draft.maximumNumberOfLines = Self.draftLines
        // A truncating line break mode would stop the label from wrapping at all.
        draft.lineBreakMode = .byWordWrapping
        draft.cell?.truncatesLastVisibleLine = true
        warningLabel.textColor = .labelColor
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [status, draft, activityLabel, warningLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            draft.widthAnchor.constraint(lessThanOrEqualToConstant: Self.draftWidth),
            activityLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 355),
            warningLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 355)
        ])
    }

    func render(status text: String, draft preview: String?, activityNote: String?,
                warning: MinutesStopPolicy.Warning?, showPreview: Bool,
                now: ContinuousClock.Instant = .now) {
        guard showPreview || warning != nil else {
            hide()
            return
        }
        setWarning(warning)
        let previewText = showPreview ? (preview ?? "") : ""
        let activityText = activityNote ?? ""
        var warningText = ""
        if let warning {
            let seconds = max(0, Int(ceil(now.duration(to: warning.deadline).timeInterval)))
            let message = warning.reason == .inactivity ? "5分間、発話がありません。" : "録音開始または延長から60分が経過しました。"
            warningText = "\(message) あと\(seconds)秒で停止します。"
        }
        guard !panel.isVisible || status.stringValue != text || shownPreview != previewText ||
                activityLabel.stringValue != activityText ||
                warningLabel.stringValue != warningText else { return }
        status.stringValue = text
        if shownPreview != previewText {
            shownPreview = previewText
            // The label has a little padding, so fit the text to less than its width.
            draft.stringValue = Self.draftTail(previewText, lines: Self.draftLines, width: Self.draftWidth - 8,
                                               font: draft.font ?? .systemFont(ofSize: NSFont.systemFontSize))
        }
        draft.isHidden = previewText.isEmpty
        activityLabel.stringValue = activityText
        activityLabel.isHidden = activityText.isEmpty
        buttons.isHidden = warning == nil
        warningLabel.isHidden = warning == nil
        warningLabel.stringValue = warningText
        panel.contentView?.layoutSubtreeIfNeeded()
        let fittedHeight = panel.contentView?.fittingSize.height ?? 50
        let compact = draft.isHidden && activityLabel.isHidden && warning == nil
        let size = NSSize(width: compact ? 300 : 390, height: max(42, fittedHeight))
        if let screen = (didPlacePanel ? panel.screen : nil) ?? NSScreen.main {
            let anchor = didPlacePanel ? panel.frame : nil
            didPlacePanel = true
            let frame = Self.positionedFrame(size: size, previousFrame: anchor, within: screen.visibleFrame)
            applyFrame(frame)
        } else {
            panel.setContentSize(size)
        }
        if !panel.isVisible { showPanel(panel) }
    }

    func windowDidMove(_ notification: Notification) {
        guard didPlacePanel, !isApplyingFrame else { return }
        let dragScreen = NSEvent.pressedMouseButtons & 1 != 0
            ? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            : nil
        guard let screen = dragScreen ?? panel.screen ?? NSScreen.main else { return }
        let clamped = Self.positionedFrame(size: panel.frame.size, previousFrame: panel.frame,
                                           within: screen.visibleFrame)
        applyFrame(clamped)
    }

    private func applyFrame(_ frame: NSRect) {
        guard panel.frame != frame else { return }
        isApplyingFrame = true
        defer { isApplyingFrame = false }
        panel.setFrame(frame, display: false)
    }

    nonisolated static func positionedFrame(size: NSSize, previousFrame: NSRect?, within visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let x = (previousFrame?.midX ?? visible.midX) - width / 2
        let y = previousFrame?.minY ?? visible.minY + 36
        return NSRect(x: min(max(x, visible.minX), visible.maxX - width),
                      y: min(max(y, visible.minY), visible.maxY - height),
                      width: width, height: height)
    }

    /// The end of a draft that does not fit, because the latest speech is what the speaker checks.
    static func draftTail(_ text: String, lines: Int, width: CGFloat, font: NSFont) -> String {
        func fits(_ candidate: String) -> Bool { lineCount(candidate, width: width, font: font) <= lines }
        guard !fits(text) else { return text }
        // No more than a few lines can be shown, so the search starts near the end.
        let tail = Array(text.suffix(400))
        var low = 1, high = tail.count
        while low < high {
            let middle = (low + high) / 2
            if fits("…" + String(tail[middle...])) { high = middle } else { low = middle + 1 }
        }
        return "…" + String(tail[low...]).trimmingCharacters(in: .whitespaces)
    }

    private static func lineCount(_ text: String, width: CGFloat, font: NSFont) -> Int {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var count = 0
        var glyph = 0
        while glyph < layout.numberOfGlyphs {
            var range = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            glyph = NSMaxRange(range)
            count += 1
        }
        return count
    }

    func hide() {
        setWarning(nil)
        status.stringValue = ""
        shownPreview = ""
        draft.stringValue = ""
        activityLabel.stringValue = ""
        panel.orderOut(nil)
    }

    private func setWarning(_ warning: MinutesStopPolicy.Warning?) {
        guard self.warning != warning else { return }
        self.warning = warning
        // Replace the controls when the warning changes so a click begun on an
        // older warning cannot be applied to the new generation.
        for button in buttons.arrangedSubviews {
            buttons.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        guard warning != nil else { return }
        buttons.addArrangedSubview(NSButton(title: "今すぐ停止", target: self, action: #selector(stop(_:))))
        buttons.addArrangedSubview(NSButton(title: "続ける", target: self, action: #selector(continueRecording(_:))))
    }

    private func respond(_ response: MinutesStopPolicy.Response, sender: NSButton) {
        guard buttons.arrangedSubviews.contains(where: { $0 === sender }), let warning else { return }
        onResponse?(response, warning)
    }

    @objc private func stop(_ sender: NSButton) { respond(.stopNow, sender: sender) }
    @objc private func continueRecording(_ sender: NSButton) { respond(.continueRecording, sender: sender) }

}

private extension Duration {
    var timeInterval: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
