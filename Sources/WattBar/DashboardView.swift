import Cocoa

/// Shared geometry for the view-backed rows of the status menu. Native menu
/// item titles sit in a text field framed 14 pt from the menu's edge; a label
/// field's alignment edge is 2 pt inside its frame, so a 16 pt inset puts
/// these labels exactly where the native titles are.
enum PanelMetrics {
    static let width: CGFloat = 320
    static let inset: CGFloat = 16
    static var contentWidth: CGFloat { width - inset * 2 }
    static var menuFontSize: CGFloat { NSFont.menuFont(ofSize: 0).pointSize }
    /// Quiet fill behind the empty chart. A dynamic colour, so it resolves
    /// for the current appearance whenever it is drawn.
    static let tint = NSColor(name: "WattBarPanelTint") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.05)
    }
}

private struct MonospacedFontKey: Hashable {
    let size: CGFloat
    let weight: CGFloat
}

private var cachedMonospacedFonts: [MonospacedFontKey: NSFont] = [:]

private func cachedMonospacedDigitFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
    let key = MonospacedFontKey(size: size, weight: weight.rawValue)
    if let font = cachedMonospacedFonts[key] { return font }
    let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    cachedMonospacedFonts[key] = font
    return font
}

func panelLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = cachedMonospacedDigitFont(size: size, weight: weight)
    field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    field.setAccessibilityElement(false)
    return field
}

/// A single-line label for attributed text. NSTextField(labelWithAttributedString:)
/// wraps, so its natural width follows its current frame and Auto Layout can
/// squeeze it to nothing; this one keeps the width of its text.
func attributedLabel(_ text: NSAttributedString) -> NSTextField {
    let field = NSTextField(labelWithAttributedString: text)
    field.maximumNumberOfLines = 1
    field.cell?.wraps = false
    field.cell?.truncatesLastVisibleLine = true
    field.lineBreakMode = .byTruncatingTail
    field.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    field.setAccessibilityElement(false)
    return field
}

/// A big value with a smaller dimmed unit after it, e.g. "42 W".
func valueWithUnit(_ value: String, unit: String, size: CGFloat, weight: NSFont.Weight) -> NSAttributedString {
    let text = NSMutableAttributedString(string: value, attributes: [
        .font: cachedMonospacedDigitFont(size: size, weight: weight),
        .foregroundColor: NSColor.labelColor
    ])
    guard !unit.isEmpty else { return text }
    text.append(NSAttributedString(string: " " + unit, attributes: [
        .font: NSFont.systemFont(ofSize: max(11, (size * 0.5).rounded()), weight: .medium),
        .foregroundColor: NSColor.secondaryLabelColor
    ]))
    return text
}

/// An inline SF Symbol for attributed labels, centred on the font's capitals.
/// Nil when the symbol is unavailable on this macOS, so callers drop the icon.
func symbolAttachment(_ name: String, font: NSFont, color: NSColor, scale: CGFloat = 1) -> NSAttributedString? {
    let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize * scale, weight: .semibold)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(configuration) else { return nil }
    let attachment = NSTextAttachment()
    attachment.image = image
    attachment.bounds = NSRect(x: 0, y: ((font.capHeight - image.size.height) / 2).rounded(),
                               width: image.size.width, height: image.size.height)
    return NSAttributedString(attachment: attachment)
}

/// Makes a panel view the shared width and the height its content needs. The
/// width is only preferred, so a wider menu can still stretch the row.
private func sizeToFit(_ view: NSView, height: CGFloat? = nil) {
    view.frame = NSRect(x: 0, y: 0, width: PanelMetrics.width, height: height ?? 0)
    if height == nil {
        let width = view.widthAnchor.constraint(equalToConstant: PanelMetrics.width)
        width.priority = .defaultHigh
        width.isActive = true
        view.frame.size.height = ceil(view.fittingSize.height)
        width.isActive = false
    }
    view.autoresizingMask = [.width]
}

/// A menu-item control consumes mouseDown and acts once on mouseUp. Returning
/// itself from hitTest prevents its noneditable labels swallowing the click.
class GraphActionView: NSView {
    var onPress: (() -> Void)? { didSet { setAccessibilityRole(onPress == nil ? .group : .button) } }
    var graphSelected = false {
        didSet {
            guard graphSelected != oldValue else { return }
            setAccessibilityValue(graphSelected ? 1 : 0); setAccessibilitySelected(graphSelected); needsDisplay = true
        }
    }
    private(set) var hovered = false
    private var pressed = false
    private var hoverArea: NSTrackingArea?
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return onPress == nil ? hit : self
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
            owner: self)
        addTrackingArea(area)
        hoverArea = area
    }
    func updateHover(_ inside: Bool) {
        guard hovered != inside else { return }
        hovered = inside; needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) { updateHover(true) }
    override func mouseExited(with event: NSEvent) { updateHover(false) }
    override func mouseDown(with event: NSEvent) { pressed = onPress != nil }
    override func mouseUp(with event: NSEvent) {
        let activate = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if activate { onPress?() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress(); return true
    }
    override func draw(_ dirtyRect: NSRect) {
        if onPress != nil && hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        }
        if graphSelected {
            NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 7, yRadius: 7)
            path.lineWidth = 1.5; path.stroke()
        }
    }
}

/// Geometry and the set of sensors are chosen once, when the menu opens.
final class DashboardView: NSView {
    let heroBlock = GraphActionView()
    let temperatureBlock = GraphActionView()
    let flowBlock = GraphActionView()
    let cpu = TileView(title: "CPU")
    let memory = TileView(title: "Memory")
    let gpu = TileView(title: "GPU")
    private let fan: TileView?
    let powerDial = PowerDialView()
    let temperature = attributedLabel(NSAttributedString())
    private let state = panelLabel("", size: 11, color: .secondaryLabelColor)
    private let source = panelLabel("", size: 11, color: .secondaryLabelColor)
    private let chart: TemperatureHistoryView
    var onSelectMetric: ((GraphMetric) -> Void)?
    private(set) var selected: GraphMetric = .off
    private var cpuReadingLabel = ""
    private var cpuUsage: Double?

    init(snapshot: MenuSnapshot, updated: String?, now: Date) {
        fan = snapshot.fanRPM == nil ? nil : TileView(title: "Fan (rpm)")
        chart = TemperatureHistoryView(history: snapshot.temperatureHistory, now: now)
        let chartTop: CGFloat = 139
        let height = chartTop + chart.frame.height + 6
        super.init(frame: NSRect(x: 0, y: 0, width: PanelMetrics.width, height: height))
        autoresizingMask = [.width]
        func place(_ view: NSView, x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat, in parent: NSView) {
            view.frame = NSRect(x: x, y: parent.bounds.height - top - height, width: width, height: height)
            parent.addSubview(view)
        }
        place(heroBlock, x: 10, top: 2, width: 70, height: 68, in: self)
        place(powerDial, x: 4, top: 3, width: 62, height: 62, in: heroBlock)
        place(temperatureBlock, x: 82, top: 10, width: 78, height: 52, in: self)
        place(panelLabel("CPU temp", size: 11, weight: .medium, color: .secondaryLabelColor),
              x: 5, top: 6, width: 68, height: 15, in: temperatureBlock)
        place(temperature, x: 5, top: 21, width: 70, height: 26, in: temperatureBlock)
        place(flowBlock, x: 162, top: 10, width: 148, height: 52, in: self)
        place(state, x: 4, top: 8, width: 138, height: 17, in: flowBlock)
        place(source, x: 4, top: 27, width: 138, height: 16, in: flowBlock)
        state.alignment = .right
        source.alignment = .right

        var sensors = [cpu, memory, gpu]
        if let fan { sensors.append(fan) }
        let row = NSStackView(views: sensors)
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 2
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            row.widthAnchor.constraint(equalToConstant: PanelMetrics.width - 20),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 77),
            row.heightAnchor.constraint(equalToConstant: 48),
        ])
        place(chart, x: 16, top: chartTop, width: 288, height: chart.frame.height, in: self)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        heroBlock.onPress = { [weak self] in self?.onSelectMetric?(.systemDraw) }
        temperatureBlock.onPress = { [weak self] in self?.onSelectMetric?(.cpuTemperature) }
        cpu.onPress = { [weak self] in
            guard let self else { return }
            self.onSelectMetric?(self.selected == .cpuUsage ? .cpuTemperature : .cpuUsage)
        }
        memory.onPress = { [weak self] in self?.onSelectMetric?(.memoryPressure) }
        gpu.onPress = { [weak self] in self?.onSelectMetric?(.gpuDraw) }
        update(snapshot: snapshot, updated: updated, now: now)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func select(_ metric: GraphMetric) {
        selected = metric
        heroBlock.graphSelected = metric == .systemDraw
        temperatureBlock.graphSelected = metric == .cpuTemperature
        flowBlock.graphSelected = metric == .batteryFlow && flowBlock.onPress != nil
        cpu.graphSelected = metric == .cpuUsage
        memory.graphSelected = metric == .memoryPressure
        gpu.graphSelected = metric == .gpuDraw
        refreshCPUTile()
        cpu.setAccessibilityLabel(
            (metric == .cpuUsage ? "Graph CPU temperature in the menu bar. " : "Graph CPU usage in the menu bar. ")
                + cpuReadingLabel)
    }

    func update(snapshot: MenuSnapshot, updated: String?, now: Date) {
        let reading = snapshot.reading
        powerDial.dial = PowerDial(watts: reading?.systemWatts.map { Int($0.rounded()) },
                                   temperature: snapshot.cpuTemperature.map { Int($0.rounded()) })
        let figure = NSMutableAttributedString(attributedString: valueWithUnit(
            powerDial.dial.temperature.map(String.init) ?? "–", unit: snapshot.cpuTemperature == nil ? "" : "°C",
            size: 20, weight: .semibold))
        figure.addAttribute(.foregroundColor, value: powerDial.dial.tint, range: NSRange(location: 0, length: figure.length))
        temperature.attributedStringValue = figure
        temperatureBlock.setAccessibilityElement(true)
        temperatureBlock.setAccessibilityLabel("Graph CPU temperature, \(formatCPUTemperature(snapshot.cpuTemperature))")
        let stateText = reading?.powerState ?? "Measuring…"
        state.attributedStringValue = Self.stateLabel(stateText == PowerReading.desktopState ? "Desktop" : stateText,
                                                     batteryFlowWatts: reading?.batteryFlowWatts)
        let stamp = updated.map { "Updated \($0)" } ?? ""
        source.stringValue = reading?.adapterInputWatts.map { "Adapter \(formatWholeWatts($0))" } ?? stamp
        let parts = reading.map { PowerFlow.summary(for: $0) } ?? []
        flowBlock.onPress = hasSystemBattery(reading) ? { [weak self] in self?.onSelectMetric?(.batteryFlow) } : nil
        heroBlock.setAccessibilityElement(true)
        heroBlock.setAccessibilityLabel("Graph System draw in the menu bar, \(formatWatts(reading?.systemWatts))")
        flowBlock.setAccessibilityElement(true)
        flowBlock.setAccessibilityLabel(
            (hasSystemBattery(reading) ? "Graph Battery charge or drain in the menu bar. " : "")
                + PowerFlow.summaryText(parts))
        cpuUsage = snapshot.cpuUsage
        cpuReadingLabel =
            "CPU load \(formatPercentage(snapshot.cpuUsage)), CPU temperature \(formatCPUTemperature(snapshot.cpuTemperature))"
        memory.status = snapshot.memoryPressure?.level
        memory.show(
            valueWithUnit(
                snapshot.memoryPressure.map { String(format: "%.0f", $0.percentage) } ?? "--",
                unit: snapshot.memoryPressure == nil ? "" : "%", size: 17, weight: .semibold),
            label: "Graph Memory pressure in the menu bar. \(formatMemoryPressure(snapshot.memoryPressure))")
        gpu.show(
            valueWithUnit(
                snapshot.gpuWatts.map { String(format: "%.1f", $0) } ?? "--", unit: snapshot.gpuWatts == nil ? "" : "W",
                size: 17, weight: .semibold),
            label: "Graph GPU draw in the menu bar. \(formatGPUWatts(snapshot.gpuWatts))")
        fan?.show(
            valueWithUnit(
                snapshot.fanRPM.map { $0 < 1 ? "off" : String(Int($0.rounded())) } ?? "--",
                unit: "", size: 17, weight: .semibold),
            label: "Fan \(formatFanSpeed(snapshot.fanRPM))")
        chart.update(history: snapshot.temperatureHistory, now: now)
        select(selected)
        setAccessibilityLabel(
            [
                "System draw \(formatWatts(reading?.systemWatts))", stateText, stamp,
                PowerFlow.summaryText(parts).replacingOccurrences(of: "→", with: "to"), cpu.accessibilityLabel() ?? "",
                "Memory pressure \(formatMemoryPressure(snapshot.memoryPressure))",
                "GPU \(formatGPUWatts(snapshot.gpuWatts))",
                fan?.accessibilityLabel() ?? "",
                TemperatureHistoryView.accessibilityText(snapshot.temperatureHistory),
            ].joined(separator: ". "))
    }

    /// The CPU shortcut still toggles usage and temperature. Each reading
    /// has its own selection outline and a direct click target.
    private func refreshCPUTile() {
        let usageGraphed = selected == .cpuUsage
        let figure = NSMutableAttributedString(attributedString: valueWithUnit(
            cpuUsage.map { String(format: "%.0f", $0) } ?? "--", unit: cpuUsage == nil ? "" : "%",
            size: 17, weight: .semibold))
        if usageGraphed {
            figure.addAttribute(.foregroundColor, value: NSColor.controlAccentColor,
                                range: NSRange(location: 0, length: figure.length))
        }
        cpu.figure.attributedStringValue = figure
    }

    /// A quiet SF Symbol for the power state, when available.
    static func powerStateSymbol(_ state: String) -> (name: String, charging: Bool)? {
        switch state {
        case "Plugged in, charging": return ("bolt.fill", true)
        case "Plugged in, full": return ("battery.100", false)
        case "Plugged in": return ("powerplug.fill", false)
        case "On battery": return ("battery.75", false)
        default: return nil
        }
    }

    private static let chargeColor = NSColor(name: "WattBarCharge") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.systemGreen : NSColor(srgbRed: 0, green: 0.46, blue: 0.2, alpha: 1)
    }

    static func stateLabel(_ state: String, batteryFlowWatts: Double? = nil) -> NSAttributedString {
        let font = cachedMonospacedDigitFont(size: 11, weight: .regular)
        let boldFont = cachedMonospacedDigitFont(size: 11, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString()
        if let symbol = powerStateSymbol(state),
           let glyph = symbolAttachment(symbol.name, font: font,
                                        color: symbol.charging ? chargeColor : .secondaryLabelColor, scale: 0.95) {
            text.append(glyph)
            text.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        if let battery = batteryFlowWatts, battery >= 0.5 {
            text.append(NSAttributedString(string: "Charging · ", attributes: [
                .font: font, .foregroundColor: NSColor.secondaryLabelColor
            ]))
            text.append(NSAttributedString(string: "+" + formatWholeWatts(battery), attributes: [
                .font: boldFont, .foregroundColor: chargeColor
            ]))
        } else if let battery = batteryFlowWatts, battery <= -0.5 {
            let drain = abs(battery)
            let highDrain = drain.rounded() >= StatusWarning.batteryDrainWatts
            text.append(NSAttributedString(string: state == "On battery" ? "On battery · " : "Battery · ", attributes: [
                .font: font, .foregroundColor: NSColor.secondaryLabelColor
            ]))
            text.append(NSAttributedString(string: "−" + formatWholeWatts(drain), attributes: [
                .font: boldFont, .foregroundColor: highDrain ? PowerDial.hot : NSColor.secondaryLabelColor
            ]))
        } else {
            text.append(NSAttributedString(string: state, attributes: [
                .font: font, .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        return text
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        for top: CGFloat in [73, 129] {
            NSRect(x: PanelMetrics.inset, y: bounds.maxY - top, width: PanelMetrics.contentWidth, height: 0.5).fill()
        }
    }
}

final class TileView: GraphActionView {
    var status: MemoryPressureLevel? { didSet { needsDisplay = true } }
    let figure = attributedLabel(NSAttributedString())
    init(title: String) {
        super.init(frame: .zero)
        let name = panelLabel(title, size: 11, color: .secondaryLabelColor)
        for view in [name, figure] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        figure.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            name.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            name.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            figure.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            figure.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            figure.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            figure.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
        ])
        setAccessibilityElement(true)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func show(_ text: NSAttributedString, label: String) {
        figure.attributedStringValue = text; setAccessibilityLabel(label)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if let status {
            let color: NSColor =
                status == .normal
                ? .systemGreen
                : status == .warning ? .systemYellow : status == .critical ? .systemRed : .secondaryLabelColor
            color.setFill();
            NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 14, y: bounds.maxY - 16, width: 6, height: 6)).fill()
        }
    }
}

/// Fixed-height two-line summary, updated without replacing the menu item.
final class SummaryRowView: GraphActionView {
    var actionLabel: String? { didSet { updateAccessibilityLabel() } }
    private var summaryLabel = ""
    private func updateAccessibilityLabel() {
        setAccessibilityLabel([actionLabel, summaryLabel].compactMap { $0 }.joined(separator: ". "))
    }
    private var cells: [NSTextField] = []
    init(title: String, value: String, detailTitle: String, detailValue: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: PanelMetrics.width, height: 39))
        autoresizingMask = [.width]
        cells = [
            panelLabel(title, size: PanelMetrics.menuFontSize), panelLabel(value, size: PanelMetrics.menuFontSize),
            panelLabel(detailTitle, size: 11, color: .secondaryLabelColor),
            panelLabel(detailValue, size: 11, color: .secondaryLabelColor),
        ]
        for cell in cells { addSubview(cell) }
        cells[1].alignment = .right; cells[3].alignment = .right
        setAccessibilityElement(true); setAccessibilityRole(.group)
        update(title: title, value: value, detailTitle: detailTitle, detailValue: detailValue)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    func update(title: String, value: String, detailTitle: String, detailValue: String) {
        for (cell, text) in zip(cells, [title, value, detailTitle, detailValue]) { cell.stringValue = text }
        summaryLabel = "\(title): \(value). \(detailTitle): \(detailValue)"
        updateAccessibilityLabel()
        needsLayout = true
    }
    override func layout() {
        super.layout()
        for row in 0..<2 {
            let left = cells[row * 2], right = cells[row * 2 + 1]
            let width = min(100, ceil((left.stringValue as NSString).size(withAttributes: [.font: left.font!]).width) + 4)
            left.frame = NSRect(x: 16, y: row == 0 ? 20 : 4, width: width, height: 16)
            right.frame = NSRect(x: 16 + width + 8, y: row == 0 ? 20 : 4, width: bounds.width - 40 - width, height: 16)
        }
    }
}

/// Heading for the busiest-apps list, with its column legend on the right.
final class AppHeaderView: NSView {
    init() {
        super.init(frame: .zero)
        let title = panelLabel("Busiest apps", size: 11, weight: .semibold, color: .secondaryLabelColor)
        let legend = panelLabel("CPU · memory", size: 11, color: .tertiaryLabelColor)
        for view in [title, legend] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1).isActive = true
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: PanelMetrics.inset),
            legend.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -PanelMetrics.inset)
        ])
        sizeToFit(self, height: 20)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Busiest apps, by CPU and memory")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// One busiest-app row: name, a CPU bar, CPU share and memory. Also carries
/// the loading and empty messages, so the row can be reused as results arrive.
final class AppRowView: NSView {
    static let height: CGFloat = 22

    private let name = panelLabel("", size: PanelMetrics.menuFontSize)
    private let cpu = panelLabel("", size: 12)
    private let memory = panelLabel("", size: 12, color: .secondaryLabelColor)
    let bar = BarView()

    init() {
        super.init(frame: .zero)
        cpu.alignment = .right
        memory.alignment = .right
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for view in [name, bar, cpu, memory] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        let inset = PanelMetrics.inset
        NSLayoutConstraint.activate([
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            name.trailingAnchor.constraint(lessThanOrEqualTo: bar.leadingAnchor, constant: -10),
            memory.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            memory.widthAnchor.constraint(equalToConstant: 56),
            cpu.trailingAnchor.constraint(equalTo: memory.leadingAnchor, constant: -2),
            cpu.widthAnchor.constraint(equalToConstant: 40),
            bar.trailingAnchor.constraint(equalTo: cpu.leadingAnchor, constant: -4),
            bar.widthAnchor.constraint(equalToConstant: 52),
            bar.heightAnchor.constraint(equalToConstant: 4)
        ])
        sizeToFit(self, height: Self.height)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(_ app: ActiveApp, description: String) {
        name.stringValue = app.name
        name.textColor = .labelColor
        cpu.stringValue = String(format: "%.0f%%", app.cpu)
        memory.stringValue = formatAppMemory(app.memoryMB)
        // One full core fills the bar; busier apps simply stay full.
        bar.fraction = CGFloat(max(0, min(1, app.cpu / 100)))
        bar.warning = BarView.isRunaway(cpu: app.cpu)
        for view in [bar, cpu, memory] as [NSView] { view.isHidden = false }
        setAccessibilityLabel(description)
    }

    func show(message: String) {
        name.stringValue = message
        name.textColor = .secondaryLabelColor
        for view in [bar, cpu, memory] as [NSView] { view.isHidden = true }
        setAccessibilityLabel(message)
    }
}

final class BarView: NSView {
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    /// Orange for apps burning a full core or more.
    var warning = false { didSet { needsDisplay = true } }
    static func isRunaway(cpu: Double) -> Bool { cpu.isFinite && cpu >= 100 }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.tertiaryLabelColor.withAlphaComponent(0.3).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard fraction > 0 else { return }
        var filled = bounds
        filled.size.width = max(bounds.height, bounds.width * fraction)
        (warning ? NSColor.systemOrange : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius).fill()
    }
}
