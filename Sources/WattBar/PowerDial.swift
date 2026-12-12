import Cocoa
import CoreText

enum BatteryIndicator: Equatable {
    case up, down(highDrain: Bool), idle
}

/// Both sizes use the same scale. The number is system power and the arc
/// advances clockwise from 0 to 100 °C, independent of recent readings.
struct PowerDial: Equatable {
    let watts: Int?
    let temperature: Int?

    static let cool = NSColor(name: "WattBarCool") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.29, green: 0.90, blue: 0.79, alpha: 1)
            : NSColor(srgbRed: 0, green: 0.45, blue: 0.41, alpha: 1)
    }
    static let hot = NSColor(name: "WattBarHot") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.systemOrange
            : NSColor(srgbRed: 0.79, green: 0.30, blue: 0.04, alpha: 1)
    }
    var tint: NSColor {
        guard let temperature else { return .secondaryLabelColor }
        return StatusWarning.cpuIsHot(Double(temperature)) ? Self.hot : Self.cool
    }
    var fraction: CGFloat? {
        temperature.map { min(1, max(0, CGFloat($0) / 100)) }
    }

    private var kilowatts: Bool { (watts ?? 0) >= 1_000 }
    private var value: String {
        guard let watts else { return "–" }
        guard kilowatts else { return String(watts) }
        return watts < 9_950 ? String(format: "%.1f", Double(watts) / 1_000)
                             : String(Int((Double(watts) / 1_000).rounded()))
    }
    private var unit: String { kilowatts ? "kW" : "W" }
    var formattedPower: String { watts == nil ? "--W" : value + unit }

    private static let digits = NSFont.systemFont(ofSize: 12, weight: .bold, width: .condensed)
    private static let wideDigits = NSFont.systemFont(ofSize: 10, weight: .bold, width: .compressed)
    private static let panelDigits = NSFont.monospacedDigitSystemFont(ofSize: 25, weight: .semibold)
    private static let widePanelDigits = NSFont.systemFont(ofSize: 22, weight: .semibold, width: .condensed)
    private static let panelUnit = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let smallUnit = NSFont.systemFont(ofSize: 6.5, weight: .bold, width: .condensed)

    func draw(in bounds: NSRect, context: CGContext, highlighted: Bool = false,
              indicator: BatteryIndicator? = nil) {
        let small = indicator != nil
        let center = CGPoint(x: bounds.midX, y: bounds.midY - (small ? 0.5 : 1))
        let radius: CGFloat = small ? 9.5 : 27
        let ink: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        context.saveGState()
        defer { context.restoreGState() }
        context.setLineWidth(small ? 2 : 4)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        func arc(_ portion: CGFloat, color: NSColor) {
            let start: CGFloat = 230
            context.setStrokeColor(color.cgColor)
            context.addArc(center: center, radius: radius, startAngle: start * .pi / 180,
                           endAngle: (start - 280 * portion) * .pi / 180, clockwise: true)
            context.strokePath()
        }
        arc(1, color: ink.withAlphaComponent(small ? 0.24 : 0.12))
        if let fraction, fraction > 0 { arc(fraction, color: highlighted ? ink : tint) }

        func label(_ string: String, font: NSFont, y: CGFloat) {
            let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: ink.cgColor] as CFDictionary
            let text = CFAttributedStringCreate(nil, string as CFString, attributes)!
            let line = CTLineCreateWithAttributedString(text)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: center.x - width / 2, y: y - font.capHeight / 2)
            CTLineDraw(line, context)
        }
        let number = value
        let wide = number.count > 2
        let font = small ? (wide ? Self.wideDigits : Self.digits) : (wide ? Self.widePanelDigits : Self.panelDigits)
        label(number, font: font, y: center.y + (small ? 0.65 : 1))
        guard let indicator else {
            label(unit, font: Self.panelUnit, y: center.y - 20)
            return
        }
        // Keep the unit for an external meter. A chevron takes its place
        // during active battery flow, including on a monochrome highlight.
        if indicator == .idle || kilowatts {
            label(unit, font: Self.smallUnit, y: center.y - 7.25)
        } else {
            let up = indicator == .up
            let mark: NSColor = indicator == .down(highDrain: true) && !highlighted ? Self.hot : ink
            let y = center.y - 7.5
            let offset: CGFloat = up ? 1.1 : -1.1
            context.setStrokeColor(mark.cgColor)
            context.setLineWidth(1.6)
            context.move(to: CGPoint(x: center.x - 2.75, y: y - offset))
            context.addLine(to: CGPoint(x: center.x, y: y + offset))
            context.addLine(to: CGPoint(x: center.x + 2.75, y: y - offset))
            context.strokePath()
        }
    }
}

final class PowerDialView: NSView {
    var dial = PowerDial(watts: nil, temperature: nil) {
        didSet { if dial != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        dial.draw(in: bounds, context: context)
    }
}
