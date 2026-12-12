import Cocoa
import CoreText

final class StatusDisplayController {
    private let statusItem: NSStatusItem
    private let settings: AppSettings
    private struct LayoutSettings {
        let compact, label, charging, network: Bool
        let compactStyle: CompactStyle
        let metric: GraphMetric
        init(_ settings: AppSettings) {
            compact = settings.compactMenuBar; label = settings.showMenuBarLabel
            compactStyle = settings.compactStyle
            charging = settings.showChargingRate; network = settings.showNetworkSpeeds
            metric = settings.graphMetric
        }
    }
    private var trackingLayout: LayoutSettings?
    var isMenuTracking = false {
        didSet {
            guard isMenuTracking != oldValue else { return }
            trackingLayout = isMenuTracking ? LayoutSettings(settings) : nil
            contentView.isHighlighted = isMenuTracking
            if hasContent {
                renderImageToButton(force: true)
            }
        }
    }
    private var compact: Bool { trackingLayout?.compact ?? settings.compactMenuBar }
    private var compactStyle: CompactStyle { trackingLayout?.compactStyle ?? settings.compactStyle }
    private var showLabel: Bool { trackingLayout?.label ?? settings.showMenuBarLabel }
    private var showCharging: Bool { trackingLayout?.charging ?? settings.showChargingRate }
    private var showNetwork: Bool { trackingLayout?.network ?? settings.showNetworkSpeeds }
    private var graphMetric: GraphMetric {
        guard let trackingLayout else { return settings.graphMetric }
        if trackingLayout.metric == .off { return .off }
        return settings.graphMetric == .off
            ? (contentView.content.graph?.metric ?? trackingLayout.metric) : settings.graphMetric
    }
    private let statusFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private let emptyAttributedTitle = NSAttributedString()
    /// Holds the current rendered model and drawing implementation (also used directly by snapshot tests).
    /// We render into a CGImage-backed NSImage on `statusItem.button` rather than adding `contentView`
    /// as a subview, which avoids AppKit's multi-pass replicant `_cacheDisplayInRect` + CoreAutoLayout cycle.
    let contentView = StatusContentView()
    private var hasContent = false
    private var currentLength: CGFloat = 0
    private var lastAccessibilityLabel: String?
    private var lastRenderedSignature: RenderSignature?
    private var appearanceObservation: NSKeyValueObservation?
    private var transitionWindow: NSWindow?
    private var pendingImage: NSImage?

    private struct RenderSignature: Equatable {
        let appearance: NSAppearance.Name
        let scale: CGFloat
        let length: CGFloat
        let height: CGFloat
        let highlighted: Bool
    }

    private lazy var compactStatusImage: NSImage? = {
        guard let image = NSImage(
            systemSymbolName: "bolt.horizontal.circle",
            accessibilityDescription: "WattBar"
        ) else { return nil }

        let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        let configuredImage = image.withSymbolConfiguration(configuration) ?? image
        configuredImage.isTemplate = true
        return configuredImage
    }()

    private let availableWidth: () -> CGFloat
    private var transitionWidth: CGFloat?

    init(statusItem: NSStatusItem, settings: AppSettings, availableWidth: (() -> CGFloat)? = nil) {
        self.availableWidth = availableWidth ?? { [weak statusItem] in
            let window = statusItem?.button?.window
            guard let area = (window?.screen ?? NSScreen.main)?.auxiliaryTopRightArea else { return .infinity }
            // Allow for the gap beside the camera. Start narrow if macOS has
            // already hidden the item and no longer gives us a usable frame.
            guard let edge = window?.frame.maxX, edge > area.minX, edge <= area.maxX else { return 170 }
            return floor(edge - area.minX) - 32
        }
        self.statusItem = statusItem
        self.settings = settings
        if let button = statusItem.button {
            appearanceObservation = button.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                guard let self, self.hasContent else { return }
                self.renderImageToButton(force: false)
            }
        }
    }

    deinit {
        appearanceObservation?.invalidate()
        transitionWindow?.orderOut(nil)
    }

    /// macOS slides the status item from its old left edge when its width changes.
    /// Keep the smaller image at the fixed right edge until the new slot is ready.
    func transitionLayout(_ change: () -> Void) {
        // During a resize AppKit can briefly report the old origin with
        // the new width. Keep live samples from requesting a second resize.
        let limit = transitionWidth ?? availableWidth()
        finishTransition()
        transitionWidth = limit
        defer { if transitionWindow == nil { transitionWidth = nil } }
        guard hasContent, let button = statusItem.button, let window = button.window,
              let before = button.image, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            change()
            return
        }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        change()
        guard let after = button.image, before.size.width != after.size.width else { return }
        let compact = before.size.width < after.size.width ? before : after
        let frame = NSRect(x: anchor.maxX - compact.size.width, y: anchor.midY - compact.size.height / 2,
                           width: compact.size.width, height: compact.size.height)
        let overlay = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.animationBehavior = .none
        overlay.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        overlay.collectionBehavior = [.transient, .fullScreenAuxiliary, .ignoresCycle]
        overlay.contentView = NSImageView(image: compact)
        transitionWindow = overlay
        pendingImage = after
        button.image = NSImage(size: after.size, flipped: false) { _ in true }
        overlay.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self, weak overlay] in
            guard let self, let overlay, self.transitionWindow === overlay else { return }
            self.finishTransition()
        }
    }

    private func finishTransition() {
        guard let transitionWindow else { return }
        transitionWindow.alphaValue = 0
        transitionWindow.orderOut(nil)
        statusItem.button?.image = pendingImage
        pendingImage = nil
        self.transitionWindow = nil
        transitionWidth = nil
    }

    /// The readout as text, row by row; nil while the full readout is hidden.
    var displayedText: String? {
        !hasContent || contentView.content.compactTile != nil ? nil : contentView.content.text
    }

    func update(reading latestReading: PowerReading?, gpuWatts latestGPUWatts: Double?, cpuTemperature latestCPUTemperature: Double?, fanRPM latestFanRPM: Double?, network latestNetworkSpeed: NetworkSpeedReading?, uptime: TimeInterval, graph: GraphHistory = GraphHistory(), cpuUsage: Double? = nil, memoryPressure: MemoryPressureReading? = nil) {
        guard let reading = latestReading else {
            statusItem.button?.toolTip = nil
            applyStatusPresentation(
                length: compact ? compactStyle.width : NSStatusItem.variableLength,
                image: compact ? compactStatusImage : nil,
                attributedTitle: NSAttributedString(
                    string: compact ? "" : "WattBar",
                    attributes: [.font: statusFont]
                ),
                content: nil,
                accessibilityLabel: "WattBar"
            )
            return
        }

        let system = "System \(formatWatts(reading.systemWatts))"
        let temperature = formatCPUTemperature(latestCPUTemperature)
        let accessibleTitle = [
            system,
            "CPU temperature \(temperature)",
            "CPU usage \(formatPercentage(cpuUsage))",
            "Memory pressure \(formatMemoryPressure(memoryPressure))",
            "Fan \(formatFanSpeed(latestFanRPM))",
            formatMenuBarPowerFlow(
                adapterInputWatts: reading.adapterInputWatts,
                batteryFlowWatts: reading.batteryFlowWatts
            ),
            formatAccessibleNetworkSpeed(latestNetworkSpeed),
            "GPU \(formatGPUWatts(latestGPUWatts))",
            "Computer uptime \(formatSystemUptime(uptime))"
        ].joined(separator: " | ")

        if let button = statusItem.button {
            var tip: String?
            if compact && compactStyle == .dial {
                tip = "\(system) · CPU \(temperature)"
                if StatusWarning.cpuIsHot(latestCPUTemperature) {
                    tip?.append(" (hot)")
                }
                if let flow = reading.batteryFlowWatts, abs(flow) >= 0.5 {
                    tip?.append(" · \(formatBatteryFlow(flow))")
                }
                if let memoryPressure, memoryPressure.level == .warning || memoryPressure.level == .critical {
                    tip?.append(" · Memory pressure \(formatMemoryPressure(memoryPressure))")
                }
            }
            if button.toolTip != tip { button.toolTip = tip }
        }
        guard !compact else {
            let tile = compactTile(reading: reading, cpuTemperature: latestCPUTemperature, memoryPressure: memoryPressure)
            applyStatusPresentation(
                length: tile.style.width,
                image: nil,
                attributedTitle: emptyAttributedTitle,
                content: StatusContent(graph: nil, columns: [], compactTile: tile),
                accessibilityLabel: "WattBar \(accessibleTitle)"
            )
            return
        }
        let content = statusContent(reading: reading, gpuWatts: latestGPUWatts,
                                    cpuTemperature: latestCPUTemperature, network: latestNetworkSpeed, graph: graph,
                                    cpuUsage: cpuUsage, memoryPressure: memoryPressure)
        applyStatusPresentation(
            image: nil,
            attributedTitle: emptyAttributedTitle,
            content: content,
            accessibilityLabel: "WattBar \(accessibleTitle)"
        )
    }

    private func compactTile(reading: PowerReading, cpuTemperature: Double?,
                             memoryPressure: MemoryPressureReading?) -> StatusContent.CompactTile {
        let flow: StatusContent.CompactTile.Flow
        if let battery = reading.batteryFlowWatts, battery >= 0.5 {
            flow = .charging(Int(battery.rounded()))
        } else if let battery = reading.batteryFlowWatts, battery <= -0.5 {
            flow = .draining(Int(abs(battery).rounded()))
        } else {
            flow = .neutral
        }
        let tempHot = StatusWarning.cpuIsHot(cpuTemperature)
        let alert: StatusContent.CompactTile.Alert
        if tempHot || memoryPressure?.level == .critical {
            alert = .critical
        } else if memoryPressure?.level == .warning {
            alert = .warning
        } else {
            alert = .none
        }
        return StatusContent.CompactTile(
            style: compactStyle,
            flow: flow,
            systemWattsInt: reading.systemWatts.map { Int($0.rounded()) },
            cpuTemperatureInt: cpuTemperature.map { Int($0.rounded()) },
            tempHot: tempHot,
            alert: alert
        )
    }

    private func statusContent(reading: PowerReading, gpuWatts: Double?, cpuTemperature: Double?,
                               network: NetworkSpeedReading?, graph: GraphHistory,
                               cpuUsage: Double?, memoryPressure: MemoryPressureReading?) -> StatusContent {
        typealias Field = StatusContent.Field
        let cpuHot = StatusWarning.cpuIsHot(cpuTemperature)
        var drainHigh = false
        let gpu = gpuWatts.map { formatWholeWatts($0, compact: true) } ?? "--W"

        // Each column reserves room for its widest usual reading (digits are
        // monospaced, so "888" covers any three-digit value). Without this the
        // status item resizes, and shifts its neighbours, as values change.
        var columns: [StatusContent.Column] = []
        columns.reserveCapacity(4)
        if showLabel {
            columns.append(.init(top: Field("WATT", "", .primary), bottom: nil, reserve: []))
        }
        columns.append(.init(
            top: Field("SYS", reading.systemWatts.map { formatWholeWatts($0, compact: true) } ?? "--W", .primary),
            bottom: Field("CPU", formatCPUTemperature(cpuTemperature, unavailable: "--°", compact: true), .primary, warning: cpuHot),
            reserve: [Field("SYS", "888W", .primary), Field("CPU", "88°", .primary)]
        ))
        if showCharging {
            let flow = PowerFlow(adapterInputWatts: reading.adapterInputWatts, batteryFlowWatts: reading.batteryFlowWatts)
            drainHigh = StatusWarning.batteryDrainIsHigh(flow)
            let topField: Field
            if let charge = reading.batteryFlowWatts, charge >= 0.5 {
                topField = Field("CHG", "+" + formatWholeWatts(charge, compact: true), .secondary, positive: true)
            } else {
                topField = Field(flow.label, flow.compactValue, .secondary, warning: drainHigh)
            }
            columns.append(.init(
                top: topField,
                bottom: Field("GPU", gpu, .secondary),
                reserve: [
                    Field("IN", "888W", .secondary), Field("CHG", "+88W", .secondary),
                    Field("BAT", "−88W", .secondary), Field("GPU", "88W", .secondary)
                ]
            ))
        } else {
            // GPU keeps the top row, in line with SYS; the slot under it stays empty.
            columns.append(.init(top: Field("GPU", gpu, .secondary), bottom: nil,
                                 reserve: [Field("GPU", "88W", .secondary)]))
        }
        if showNetwork {
            columns.append(.init(
                top: Field("↓", formatStackedNetworkSpeed(network?.downloadBytesPerSecond), .secondary),
                bottom: Field("↑", formatStackedNetworkSpeed(network?.uploadBytesPerSecond), .secondary),
                reserve: [Field("↓", "888M", .secondary), Field("↑", "888M", .secondary)]
            ))
        }

        let metric = graphMetric.resolved(hasBattery: hasSystemBattery(reading))
        let style = settings.graphStyle
        let tint: StatusContent.Graph.Tint
        switch metric {
        case .cpuUsage: tint = StatusWarning.cpuUsageIsHigh(cpuUsage) ? .orange : .monochrome
        case .memoryPressure:
            switch memoryPressure?.level {
            case .warning: tint = .yellow
            case .critical: tint = .red
            default: tint = .monochrome
            }
        default: tint = cpuHot || drainHigh ? .orange : .monochrome
        }
        let graphContent = metric == .off ? nil : StatusContent.Graph(
            metric: metric,
            style: style,
            bars: style == .bars
                ? graph.bars(metric, now: reading.updatedAt)
                : graph.buckets(metric, now: reading.updatedAt,
                                duration: GraphHistory.lineBucketDuration(refreshInterval: settings.refreshInterval)),
            scale: graph.scale(metric),
            tint: tint
        )
        var content = StatusContent(graph: graphContent, columns: columns)
        let limit = transitionWidth ?? availableWidth()
        func fits() -> Bool {
            ceil(StatusContentView.layout(content).width) + StatusContentView.horizontalPadding <= limit
        }
        if limit.isFinite {
            if content.graph != nil && !fits() { content.graph = nil }
            if showLabel && !fits() { content.columns.removeFirst() }
            while content.columns.count > 1 && !fits() { content.columns.removeLast() }
        }
        return content
    }

    private func applyStatusPresentation(
        length explicitLength: CGFloat? = nil,
        image: NSImage?,
        attributedTitle: NSAttributedString,
        content: StatusContent?,
        accessibilityLabel: String
    ) {
        guard let button = statusItem.button else { return }

        let contentChanged: Bool
        let layout: StatusContentView.Layout?
        if let content {
            let visuallySame = hasContent && contentView.content.visuallyEquals(content)
            contentChanged = !visuallySame
            layout = visuallySame ? contentView.contentLayout : StatusContentView.layout(content)
        } else {
            contentChanged = hasContent
            layout = nil
        }

        let length = explicitLength ?? max(36, ceil(layout?.width ?? 0) + StatusContentView.horizontalPadding)
        if lastAccessibilityLabel != accessibilityLabel {
            lastAccessibilityLabel = accessibilityLabel
            button.setAccessibilityLabel(accessibilityLabel)
        }

        // Defer a setting that would resize the anchor until tracking ends.
        // Same-width metric/style changes and fresh values still redraw now.
        if isMenuTracking && statusItem.length != length { return }

        if let content, let layout {
            hasContent = true
            currentLength = length
            if contentChanged {
                contentView.setContent(content, layout: layout)
            }
            let geometryChanged = statusItem.length != length
                || !button.attributedTitle.isEqual(to: attributedTitle)
                || button.imagePosition != .imageOnly
            if contentChanged || geometryChanged || lastRenderedSignature == nil {
                if geometryChanged {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0
                        context.allowsImplicitAnimation = false
                        button.imagePosition = .imageOnly
                        button.imageScaling = .scaleNone
                        button.alignment = .center
                        if !button.attributedTitle.isEqual(to: attributedTitle) {
                            button.attributedTitle = attributedTitle
                        }
                        if statusItem.length != length { statusItem.length = length }
                    }
                }
                renderImageToButton(force: contentChanged)
            }
            return
        }

        finishTransition()
        hasContent = false
        lastRenderedSignature = nil
        let presentationChanged = button.image !== image
            || !button.attributedTitle.isEqual(to: attributedTitle)
            || statusItem.length != length
        guard presentationChanged else { return }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            if button.image !== image { button.image = image }
            button.imagePosition = image == nil ? .noImage : .imageOnly
            button.imageScaling = .scaleNone
            button.alignment = .center
            if !button.attributedTitle.isEqual(to: attributedTitle) {
                button.attributedTitle = attributedTitle
            }
            if statusItem.length != length { statusItem.length = length }
        }
    }

    private func renderImageToButton(force: Bool) {
        guard hasContent, let button = statusItem.button else { return }
        let width = currentLength > 0 ? currentLength : max(40, button.bounds.width)
        let height = button.bounds.height > 0 ? button.bounds.height : NSStatusBar.system.thickness
        let appearance = button.effectiveAppearance
        let appearanceName = appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .aqua
        let scale = max(1, button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        let signature = RenderSignature(
            appearance: appearanceName, scale: scale, length: width, height: height, highlighted: isMenuTracking
        )
        if !force && lastRenderedSignature == signature { return }
        lastRenderedSignature = signature

        let image = contentView.renderImage(
            size: NSSize(width: width, height: height),
            scale: scale,
            appearance: appearance
        )
        if transitionWindow == nil { button.image = image }
        else { pendingImage = image }
    }
}

/// Everything the full menu bar readout draws, as plain values.
struct StatusContent: Equatable {
    struct Field: Equatable {
        enum Emphasis { case primary, secondary }
        let label: String
        let value: String
        let emphasis: Emphasis
        var warning = false
        var positive = false

        init(_ label: String, _ value: String, _ emphasis: Emphasis, warning: Bool = false, positive: Bool = false) {
            self.label = label
            self.value = value
            self.emphasis = emphasis
            self.warning = warning
            self.positive = positive
        }
    }

    struct Column: Equatable {
        let top: Field
        let bottom: Field?
        /// Values the column keeps room for, so its width does not follow the readings.
        let reserve: [Field]
        var fields: [Field] { [top] + (bottom.map { [$0] } ?? []) }
    }

    struct Graph: Equatable {
        let metric: GraphMetric
        let style: GraphStyle
        /// Bucket averages, oldest first: one per bar, or one per line point.
        let bars: [Double?]
        let scale: Double
        enum Tint { case monochrome, orange, yellow, red }
        let tint: Tint
        var warning: Bool { tint != .monochrome }

        /// Treats sub-pixel float jitter in graph buckets as visually unchanged.
        func visuallyEquals(_ other: Graph) -> Bool {
            guard metric == other.metric, style == other.style, tint == other.tint,
                  bars.count == other.bars.count else { return false }
            let tolerance = max(1e-6, scale / 80.0)
            guard abs(scale - other.scale) <= tolerance else { return false }
            for (lhs, rhs) in zip(bars, other.bars) {
                switch (lhs, rhs) {
                case (nil, nil): continue
                case let (a?, b?):
                    if abs(a - b) > tolerance { return false }
                default: return false
                }
            }
            return true
        }
    }

    struct CompactTile: Equatable {
        enum Flow: Equatable {
            case charging(Int)
            case draining(Int)
            case neutral

            var indicator: BatteryIndicator {
                switch self {
                case .neutral: return .idle
                case .charging: return .up
                case .draining(let watts):
                    return .down(highDrain: StatusWarning.batteryDrainIsHigh(.discharge(Double(watts))))
                }
            }
        }
        enum Alert: Equatable { case none, warning, critical }
        let style: CompactStyle
        let flow: Flow
        let systemWattsInt: Int?
        let cpuTemperatureInt: Int?
        let tempHot: Bool
        let alert: Alert

        var dial: PowerDial { PowerDial(watts: systemWattsInt, temperature: cpuTemperatureInt) }
        var systemWatts: String { dial.formattedPower }

        var cpuTemperature: String {
            cpuTemperatureInt.map { "\($0)°" } ?? "--°"
        }

        func visuallyEquals(_ other: CompactTile) -> Bool {
            guard style == other.style, systemWattsInt == other.systemWattsInt,
                  cpuTemperatureInt == other.cpuTemperatureInt, tempHot == other.tempHot,
                  alert == other.alert else { return false }
            switch style {
            case .flowTile: return flow == other.flow
            case .numbersOnly: return true
            case .dial, .slim: return flow.indicator == other.flow.indicator
            }
        }
    }

    var graph: Graph?
    var columns: [Column]
    var compactTile: CompactTile? = nil

    func visuallyEquals(_ other: StatusContent) -> Bool {
        if let compactTile, let otherTile = other.compactTile {
            return compactTile.visuallyEquals(otherTile)
        }
        guard compactTile == nil, other.compactTile == nil, columns == other.columns else { return false }
        switch (graph, other.graph) {
        case (nil, nil): return true
        case let (a?, b?): return a.visuallyEquals(b)
        default: return false
        }
    }

    var text: String {
        func row(_ fields: [Field?]) -> String {
            fields.compactMap { $0.map { [$0.label, $0.value].filter { !$0.isEmpty }.joined(separator: " ") } }
                .joined(separator: "  ")
        }
        return row(columns.map(\.top)) + "\n" + row(columns.map(\.bottom))
    }

    var hasWarning: Bool { columns.flatMap(\.fields).contains { $0.warning } }
}

/// Draws the graph and the two rows of readings. Semantic colours resolve for
/// the menu bar's current appearance at every render, keeping Retina sharpness
/// and warning tints without a template image flattening colours.
final class StatusContentView: NSView {
    static let horizontalPadding: CGFloat = 6
    static let graphWidth: CGFloat = 26
    static let glyphWidth: CGFloat = 10
    static let glyphGap: CGFloat = 2
    static let graphGap: CGFloat = 5
    static let columnGap: CGFloat = 6
    static let labelGap: CGFloat = 2
    /// Baseline-to-baseline distance of the two rows.
    static let lineSpacing: CGFloat = 10.5

    static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
    static let primaryFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    static let secondaryFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    static let compactWattsFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
    static let compactTempFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
    private static let narrowWattsFont: NSFont = {
        let font = compactWattsFont
        let traits: [NSFontDescriptor.TraitKey: CGFloat] = [
            .width: NSFont.Width.condensed.rawValue, .weight: NSFont.Weight.semibold.rawValue
        ]
        return NSFont(descriptor: font.fontDescriptor.addingAttributes([.traits: traits]), size: font.pointSize)
            ?? NSFont.systemFont(ofSize: font.pointSize, weight: .semibold, width: .condensed)
    }()
    private static let kilowattsFont = NSFont.systemFont(ofSize: 9, weight: .semibold, width: .compressed)
    private static let narrowTempFont = NSFont.systemFont(ofSize: 9.5, weight: .medium, width: .condensed)
    static let compactTileFont7 = NSFont.monospacedDigitSystemFont(ofSize: 6.5, weight: .bold)
    static let compactTileFont8 = NSFont.monospacedDigitSystemFont(ofSize: 7.5, weight: .bold)

    var isHighlighted = false { didSet { needsDisplay = true } }

    private(set) var content = StatusContent(graph: nil, columns: [])
    private(set) var contentLayout = Layout(graphX: nil, columns: [], width: 0)

    func setContent(_ content: StatusContent, layout: Layout? = nil) {
        guard self.content != content else { return }
        self.content = content
        contentLayout = layout ?? Self.layout(content)
        needsDisplay = true
    }

    private struct GlyphAppearance: Hashable {
        let appearance: NSAppearance.Name
        let metric: GraphMetric
        let tint: StatusContent.Graph.Tint
        let highlighted: Bool
    }
    private var tintedGlyphs: [GlyphAppearance: NSImage] = [:]

    private struct WidthKey: Hashable {
        let text: String
        let style: UInt8
    }
    private static var widthCache: [WidthKey: CGFloat] = [:]
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    struct Placement {
        let x: CGFloat
        let valueX: CGFloat
        let width: CGFloat
    }

    struct Layout {
        let graphX: CGFloat?
        let columns: [Placement]
        let width: CGFloat
    }

    // Clicks go to the status button underneath; it also carries the readings
    // for assistive technology.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    private static func font(_ emphasis: StatusContent.Field.Emphasis) -> NSFont {
        emphasis == .primary ? primaryFont : secondaryFont
    }

    private static func width(_ text: String, _ font: NSFont, style: UInt8) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let key = WidthKey(text: text, style: style)
        if let cached = widthCache[key] { return cached }
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        if widthCache.count > 256 { widthCache.removeAll(keepingCapacity: true) }
        widthCache[key] = measured
        return measured
    }

    /// Positions from the left edge of the readout. Widths depend on labels
    /// and reserved values, so ordinary readings never change them.
    static func layout(_ content: StatusContent) -> Layout {
        // Off gives the graph's width back; every other choice takes the same slot.
        let graphX: CGFloat? = content.graph == nil ? nil : 0
        var x: CGFloat = graphX == nil ? 0 : graphWidth + glyphWidth + glyphGap + graphGap
        var placements: [Placement] = []
        placements.reserveCapacity(content.columns.count)
        for (index, column) in content.columns.enumerated() {
            if index > 0 { x += columnGap }
            var labelWidth: CGFloat = 0
            var valueWidth: CGFloat = 0
            func consider(_ field: StatusContent.Field) {
                let lw = width(field.label, labelFont, style: 0)
                if lw > labelWidth { labelWidth = lw }
                let style: UInt8 = field.emphasis == .primary ? 1 : 2
                let vw = width(field.value, font(field.emphasis), style: style)
                if vw > valueWidth { valueWidth = vw }
            }
            consider(column.top)
            if let bottom = column.bottom { consider(bottom) }
            for reserved in column.reserve { consider(reserved) }
            let columnWidth = labelWidth + (valueWidth > 0 && labelWidth > 0 ? labelGap : 0) + valueWidth
            placements.append(Placement(x: x, valueX: x + labelWidth + (labelWidth > 0 ? labelGap : 0), width: columnWidth))
            x += columnWidth
        }
        return Layout(graphX: graphX, columns: placements, width: x)
    }

    /// Renders the current readout once into a Retina CGImage-backed NSImage.
    func renderImage(size: NSSize, scale: CGFloat, appearance: NSAppearance) -> NSImage {
        let pixelWidth = max(1, Int((size.width * scale).rounded()))
        let pixelHeight = max(1, Int((size.height * scale).rounded()))
        let bounds = NSRect(origin: .zero, size: size)
        guard let cgContext = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: Self.colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return NSImage(size: size)
        }

        cgContext.scaleBy(x: scale, y: scale)
        appearance.performAsCurrentDrawingAppearance {
            let nsContext = NSGraphicsContext(cgContext: cgContext, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsContext
            self.drawContent(in: bounds, cgContext: cgContext, appearance: appearance)
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let cgImage = cgContext.makeImage() else { return NSImage(size: size) }
        let image = NSImage(cgImage: cgImage, size: size)
        image.isTemplate = false
        return image
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cgContext = NSGraphicsContext.current?.cgContext else { return }
        drawContent(in: bounds, cgContext: cgContext, appearance: effectiveAppearance)
    }

    private func drawContent(in bounds: NSRect, cgContext: CGContext, appearance: NSAppearance) {
        if let tile = content.compactTile {
            drawCompactTile(tile, in: bounds, cgContext: cgContext)
            return
        }
        let layout = contentLayout
        let origin = ((bounds.width - layout.width) / 2).rounded()
        let topBaseline = bounds.midY + 1.75
        let bottomBaseline = topBaseline - Self.lineSpacing

        if let graph = content.graph, let graphX = layout.graphX {
            let top = topBaseline + Self.primaryFont.capHeight
            if let glyph = tintedGlyph(for: graph, appearance: appearance) {
                let rect = NSRect(x: origin + graphX, y: bounds.midY - 5.5, width: Self.glyphWidth, height: 11)
                glyph.draw(in: rect)
            }
            MenuBarGraphDrawing.draw(graph, in: NSRect(x: origin + graphX + Self.glyphWidth + Self.glyphGap, y: bottomBaseline,
                                                       width: Self.graphWidth, height: top - bottomBaseline), highlighted: isHighlighted)
        }

        let labelColor: NSColor = isHighlighted ? .selectedMenuItemTextColor : .secondaryLabelColor
        for (column, placement) in zip(content.columns, layout.columns) {
            for (field, baseline) in [(column.top, topBaseline), (column.bottom, bottomBaseline)] {
                guard let field else { continue }
                drawText(field.label, font: Self.labelFont, color: labelColor,
                         x: origin + placement.x, baseline: baseline, in: cgContext)
                let color: NSColor
                if field.warning {
                    color = .systemOrange
                } else if field.positive && !isHighlighted {
                    color = .systemGreen
                } else {
                    color = isHighlighted ? .selectedMenuItemTextColor
                        : field.emphasis == .primary ? .labelColor : NSColor.labelColor.withAlphaComponent(0.8)
                }
                drawText(field.value, font: Self.font(field.emphasis), color: color,
                         x: origin + placement.valueX, baseline: baseline, in: cgContext)
            }
        }
    }

    private static var baseGlyphCache: [GraphMetric: NSImage] = [:]

    static func glyph(for metric: GraphMetric) -> NSImage? {
        guard metric != .off else { return nil }
        if let cached = baseGlyphCache[metric] { return cached }
        let image = NSImage(systemSymbolName: metric.symbolName, accessibilityDescription: metric.title)
            ?? NSImage(systemSymbolName: "chart.xyaxis.line", accessibilityDescription: metric.title)
        let configured = image?.withSymbolConfiguration(.init(pointSize: 10, weight: .medium)) ?? image
        if let configured { baseGlyphCache[metric] = configured }
        return configured
    }

    private func tintedGlyph(for graph: StatusContent.Graph, appearance: NSAppearance) -> NSImage? {
        let appearanceName = appearance.bestMatch(from: [.darkAqua, .aqua]) ?? .aqua
        let key = GlyphAppearance(appearance: appearanceName, metric: graph.metric, tint: graph.tint, highlighted: isHighlighted)
        if let cached = tintedGlyphs[key] { return cached }
        guard let glyph = Self.glyph(for: graph.metric) else { return nil }
        let color = MenuBarGraphDrawing.color(for: graph, highlighted: isHighlighted)
        let box = NSSize(width: Self.glyphWidth, height: 11)
        let sourceSize = glyph.size
        let aspectRect: NSRect
        if sourceSize.width > 0 && sourceSize.height > 0 {
            let scale = min(box.width / sourceSize.width, box.height / sourceSize.height)
            let drawW = sourceSize.width * scale
            let drawH = sourceSize.height * scale
            aspectRect = NSRect(x: (box.width - drawW) / 2, y: (box.height - drawH) / 2, width: drawW, height: drawH)
        } else {
            aspectRect = NSRect(origin: .zero, size: box)
        }
        let tinted = NSImage(size: box, flipped: false) { _ in
            glyph.draw(in: aspectRect, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            aspectRect.fill(using: .sourceAtop)
            return true
        }
        if tintedGlyphs.count > 64 { tintedGlyphs.removeAll(keepingCapacity: true) }
        tintedGlyphs[key] = tinted
        return tinted
    }

    private func drawCompactTile(_ tile: StatusContent.CompactTile, in bounds: NSRect, cgContext: CGContext) {
        let foreground: NSColor = isHighlighted ? .selectedMenuItemTextColor : .labelColor
        let temperature: NSColor = tile.tempHot ? .systemOrange
            : (isHighlighted ? foreground : foreground.withAlphaComponent(0.85))
        let textX: CGFloat
        let dot: NSPoint
        switch tile.style {
        case .dial:
            tile.dial.draw(in: bounds, context: cgContext, highlighted: isHighlighted, indicator: tile.flow.indicator)
            if tile.alert != .none {
                drawAlert(tile.alert, center: NSPoint(x: bounds.midX + 8, y: bounds.midY + 6),
                          cutout: true, in: cgContext)
            }
            return
        case .flowTile:
            let rect = NSRect(x: 3, y: (bounds.midY - 8.5).rounded(), width: 17, height: 17)
            drawFlowTile(tile.flow, in: rect, cgContext: cgContext)
            textX = rect.maxX + 3
            dot = NSPoint(x: rect.maxX - 0.75, y: rect.maxY - 0.75)
        case .slim:
            drawFlowIndicator(tile, midY: bounds.midY, foreground: foreground, cgContext: cgContext)
            textX = 12
            dot = NSPoint(x: 6, y: bounds.midY - 6.5)
        case .numbersOnly:
            textX = 2
            dot = NSPoint(x: bounds.maxX - 4, y: bounds.midY - 5)
        }

        let centered = tile.style == .numbersOnly
        let showAlert = tile.alert != .none
        let top = bounds.midY + 1.5
        let bottom = top - 10
        let wattsFont: NSFont
        switch tile.systemWattsInt ?? 0 {
        case 1_000...: wattsFont = Self.kilowattsFont
        case 100...: wattsFont = Self.narrowWattsFont
        default: wattsFont = Self.compactWattsFont
        }
        let narrowTemp = (centered && showAlert) || (tile.cpuTemperatureInt ?? 0) >= 100
        let tempFont = narrowTemp ? Self.narrowTempFont : Self.compactTempFont
        drawText(tile.systemWatts, font: wattsFont, color: foreground, x: textX, baseline: top,
                 centeredAt: centered ? bounds.midX : nil, in: cgContext)
        drawText(tile.cpuTemperature, font: tempFont, color: temperature, x: textX, baseline: bottom,
                 centeredAt: centered ? bounds.midX - (showAlert ? 3 : 0) : nil, in: cgContext)

        if showAlert {
            drawAlert(tile.alert, center: dot, cutout: tile.style == .flowTile, in: cgContext)
        }
    }

    private func drawAlert(_ alert: StatusContent.CompactTile.Alert, center: NSPoint, cutout: Bool, in context: CGContext) {
        let rect = NSRect(x: center.x - 2.25, y: center.y - 2.25, width: 4.5, height: 4.5)
        if cutout {
            context.saveGState()
            context.setBlendMode(.clear)
            context.fillEllipse(in: rect.insetBy(dx: -1, dy: -1))
            context.restoreGState()
        }
        context.setFillColor((alert == .critical ? NSColor.systemRed : .systemOrange).cgColor)
        context.fillEllipse(in: rect)
    }

    /// The arrow is cut out of the battery, so direction survives highlighting
    /// and is readable without distinguishing the charging and drain colours.
    private func drawFlowIndicator(_ tile: StatusContent.CompactTile, midY: CGFloat,
                                   foreground: NSColor, cgContext: CGContext) {
        let hasAlert = tile.alert != .none
        let center = NSPoint(x: 6, y: midY + (hasAlert ? 3 : 0))
        let indicator = tile.flow.indicator
        let color: NSColor
        switch indicator {
        case .idle:
            drawTileBolt(in: NSRect(x: center.x - 4, y: center.y - 5, width: 8, height: 10), color: foreground)
            return
        case .up: color = .systemGreen
        case .down(let highDrain): color = highDrain ? .systemOrange : foreground
        }
        let h: CGFloat = hasAlert ? 10 : 13
        let body = NSRect(x: center.x - 4, y: center.y - (h + 2) / 2, width: 8, height: h)
        (isHighlighted ? foreground : color).setFill()
        NSBezierPath(roundedRect: body, xRadius: 2, yRadius: 2).fill()
        let cap = NSRect(x: body.midX - 2, y: body.maxY + 0.5, width: 4, height: 1.5)
        NSBezierPath(roundedRect: cap, xRadius: 0.75, yRadius: 0.75).fill()

        cgContext.saveGState()
        cgContext.translateBy(x: body.midX, y: body.midY)
        if indicator != .up { cgContext.scaleBy(x: 1, y: -1) }
        cgContext.setBlendMode(.clear)
        cgContext.setLineWidth(1.4)
        cgContext.setLineCap(.round)
        cgContext.setLineJoin(.round)
        cgContext.move(to: CGPoint(x: 0, y: -2.75))
        cgContext.addLine(to: CGPoint(x: 0, y: 2.75))
        cgContext.move(to: CGPoint(x: -2, y: 0.5))
        cgContext.addLine(to: CGPoint(x: 0, y: 2.75))
        cgContext.addLine(to: CGPoint(x: 2, y: 0.5))
        cgContext.strokePath()
        cgContext.restoreGState()
    }

    private func drawFlowTile(_ flow: StatusContent.CompactTile.Flow, in tileRect: NSRect, cgContext: CGContext) {
        let tilePath = NSBezierPath(roundedRect: tileRect, xRadius: 4.5, yRadius: 4.5)
        switch flow {
        case .charging(let watts):
            (isHighlighted ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.25) : NSColor.systemGreen).setFill()
            tilePath.fill()
            drawFlowTileContent(arrowUp: true, value: "\(watts)", in: tileRect, color: .white, cgContext: cgContext)
        case .draining(let watts):
            (isHighlighted ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.25) : NSColor.systemRed).setFill()
            tilePath.fill()
            drawFlowTileContent(arrowUp: false, value: "\(watts)", in: tileRect, color: .white, cgContext: cgContext)
        case .neutral:
            (isHighlighted ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.2)
                           : NSColor.labelColor.withAlphaComponent(0.14)).setFill()
            tilePath.fill()
            drawTileBolt(in: tileRect, color: isHighlighted ? .selectedMenuItemTextColor : .labelColor)
        }
    }

    private func drawFlowTileContent(arrowUp: Bool, value: String, in rect: NSRect, color: NSColor, cgContext: CGContext) {
        // Tiny centered triangle above the wattage integer.
        let triWidth: CGFloat = 5.0
        let triHeight: CGFloat = 3.2
        let triX = rect.midX
        let triBottom = rect.maxY - 5.6
        let triangle = NSBezierPath()
        if arrowUp {
            triangle.move(to: NSPoint(x: triX, y: triBottom + triHeight))
            triangle.line(to: NSPoint(x: triX - triWidth / 2, y: triBottom))
            triangle.line(to: NSPoint(x: triX + triWidth / 2, y: triBottom))
        } else {
            triangle.move(to: NSPoint(x: triX, y: triBottom))
            triangle.line(to: NSPoint(x: triX - triWidth / 2, y: triBottom + triHeight))
            triangle.line(to: NSPoint(x: triX + triWidth / 2, y: triBottom + triHeight))
        }
        triangle.close()
        color.setFill()
        triangle.fill()

        let isThreeDigits = value.count >= 3
        let font = isThreeDigits ? Self.compactTileFont7 : Self.compactTileFont8
        let attrs = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color.cgColor] as CFDictionary
        let attrString = CFAttributedStringCreate(kCFAllocatorDefault, value as CFString, attrs)!
        let line = CTLineCreateWithAttributedString(attrString)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        cgContext.textMatrix = .identity
        cgContext.textPosition = CGPoint(x: (rect.midX - width / 2).rounded(), y: rect.minY + (isThreeDigits ? 3.2 : 2.8))
        CTLineDraw(line, cgContext)
    }

    private func drawTileBolt(in rect: NSRect, color: NSColor) {
        let w: CGFloat = 6.0
        let h: CGFloat = 9.8
        let ox = rect.midX - w / 2
        let oy = rect.midY - h / 2
        let bolt = NSBezierPath()
        bolt.move(to: NSPoint(x: ox + w * 0.60, y: oy + h))
        bolt.line(to: NSPoint(x: ox, y: oy + h * 0.44))
        bolt.line(to: NSPoint(x: ox + w * 0.42, y: oy + h * 0.44))
        bolt.line(to: NSPoint(x: ox + w * 0.30, y: oy))
        bolt.line(to: NSPoint(x: ox + w, y: oy + h * 0.58))
        bolt.line(to: NSPoint(x: ox + w * 0.58, y: oy + h * 0.58))
        bolt.close()
        color.setFill()
        bolt.fill()
    }

    private func drawText(_ text: String, font: NSFont, color: NSColor, x: CGFloat, baseline: CGFloat,
                          centeredAt center: CGFloat? = nil, in cgContext: CGContext) {
        guard !text.isEmpty else { return }
        let attrs = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color.cgColor] as CFDictionary
        let attrString = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs)!
        let line = CTLineCreateWithAttributedString(attrString)
        cgContext.textMatrix = .identity
        let origin = center.map { ($0 - CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / 2).rounded() } ?? x
        cgContext.textPosition = CGPoint(x: origin, y: baseline)
        CTLineDraw(line, cgContext)
    }
}

/// The small history graph. Line style: a line with a faint fill to the
/// baseline. Bars style: bars from zero, bars around a zero line for the
/// battery, or a line for temperature. Empty buckets draw nothing.
enum MenuBarGraphDrawing {
    static let barWidth: CGFloat = 2
    static let lineWidth: CGFloat = 1.2

    static func color(for graph: StatusContent.Graph, highlighted: Bool = false) -> NSColor {
        switch graph.tint {
        case .monochrome: return (highlighted ? NSColor.selectedMenuItemTextColor : .labelColor).withAlphaComponent(0.75)
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .red: return .systemRed
        }
    }

    static func draw(_ graph: StatusContent.Graph, in rect: NSRect, highlighted: Bool = false) {
        let color = color(for: graph, highlighted: highlighted)
        let count = graph.bars.count
        guard count > 1 else { return }
        let step = (rect.width - barWidth) / CGFloat(count - 1)
        func barX(_ index: Int) -> CGFloat { rect.minX + CGFloat(index) * step }

        // A hairline marks the zero (or, for temperature, the bottom) of the graph.
        let baselineY = graph.metric == .batteryFlow ? (rect.midY * 2).rounded() / 2 : rect.minY
        (highlighted ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.3) : .tertiaryLabelColor).setFill()
        NSRect(x: rect.minX, y: baselineY - 0.25, width: rect.width, height: 0.5).fill()

        if graph.style == .line {
            drawLine(graph, in: rect, baselineY: baselineY, color: color)
            return
        }

        switch graph.metric {
        case .cpuTemperature:
            let values = graph.bars.compactMap { $0 }
            guard let low = values.min(), let high = values.max() else { return }
            let scale = TemperatureChartView.scale(minimum: low, maximum: high)
            func point(_ index: Int, _ celsius: Double) -> NSPoint {
                let fraction = (celsius - scale.low) / (scale.high - scale.low)
                return NSPoint(x: barX(index) + barWidth / 2,
                               y: rect.minY + 1 + CGFloat(max(0, min(1, fraction))) * (rect.height - 2))
            }
            color.set()
            var line: NSBezierPath?
            for (index, value) in graph.bars.enumerated() {
                guard let value else {
                    line?.stroke()
                    line = nil
                    continue
                }
                let next = point(index, value)
                if let line {
                    line.line(to: next)
                } else {
                    let path = NSBezierPath()
                    path.lineWidth = 1.25
                    path.lineJoinStyle = .round
                    path.lineCapStyle = .round
                    path.move(to: next)
                    line = path
                    // An isolated reading still shows, as a dot.
                    let isolated = index + 1 >= count || graph.bars[index + 1] == nil
                    if isolated { NSBezierPath(ovalIn: NSRect(x: next.x - 1, y: next.y - 1, width: 2, height: 2)).fill() }
                }
            }
            line?.stroke()
        case .batteryFlow:
            color.setFill()
            let half = rect.height / 2
            for (index, value) in graph.bars.enumerated() {
                guard let value, abs(value) >= 0.05 else { continue }
                let height = max(1, CGFloat(min(1, abs(value) / graph.scale)) * half)
                let y = value > 0 ? baselineY : baselineY - height
                NSRect(x: barX(index), y: y, width: barWidth, height: height).fill()
            }
        case .systemDraw, .gpuDraw, .networkDownload, .cpuUsage, .memoryPressure, .off:
            color.setFill()
            for (index, value) in graph.bars.enumerated() {
                guard let value, value > 0 else { continue }
                let height = max(1, CGFloat(min(1, value / graph.scale)) * rect.height)
                NSRect(x: barX(index), y: rect.minY, width: barWidth, height: height).fill()
            }
        }
    }

    /// Same scaling as the bars: power and network from zero against the
    /// remembered peak, battery around zero, temperature over its recent range.
    private static func drawLine(_ graph: StatusContent.Graph, in rect: NSRect, baselineY: CGFloat, color: NSColor) {
        let inset = lineWidth / 2
        let count = graph.bars.count
        let step = (rect.width - lineWidth) / CGFloat(count - 1)
        let values = graph.bars.compactMap { $0 }
        guard let low = values.min(), let high = values.max() else { return }
        let temperatureScale = TemperatureChartView.scale(minimum: low, maximum: high)

        func point(_ index: Int, _ value: Double) -> NSPoint {
            let x = rect.minX + inset + CGFloat(index) * step
            switch graph.metric {
            case .cpuTemperature:
                let fraction = (value - temperatureScale.low) / (temperatureScale.high - temperatureScale.low)
                return NSPoint(x: x, y: rect.minY + inset + CGFloat(max(0, min(1, fraction))) * (rect.height - lineWidth))
            case .batteryFlow:
                let fraction = CGFloat(max(-1, min(1, value / graph.scale)))
                return NSPoint(x: x, y: baselineY + fraction * (rect.height / 2 - inset))
            case .systemDraw, .gpuDraw, .networkDownload, .cpuUsage, .memoryPressure, .off:
                let fraction = CGFloat(max(0, min(1, value / graph.scale)))
                return NSPoint(x: x, y: rect.minY + inset + fraction * (rect.height - lineWidth))
            }
        }

        // Runs of consecutive buckets; an empty bucket breaks the line.
        var runs: [[NSPoint]] = [[]]
        for (index, value) in graph.bars.enumerated() {
            if let value { runs[runs.count - 1].append(point(index, value)) } else if !runs[runs.count - 1].isEmpty { runs.append([]) }
        }
        for run in runs {
            guard let first = run.first, let last = run.last else { continue }
            if run.count == 1 {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: first.x - 1.2, y: first.y - 1.2, width: 2.4, height: 2.4)).fill()
                continue
            }
            let line = NSBezierPath()
            line.move(to: first)
            run.dropFirst().forEach { line.line(to: $0) }

            let area = line.copy() as! NSBezierPath
            area.line(to: NSPoint(x: last.x, y: baselineY))
            area.line(to: NSPoint(x: first.x, y: baselineY))
            area.close()
            color.withAlphaComponent(graph.warning ? 0.25 : 0.18).setFill()
            area.fill()

            line.lineWidth = lineWidth
            line.lineJoinStyle = .round
            line.lineCapStyle = .round
            color.setStroke()
            line.stroke()
        }
    }
}
