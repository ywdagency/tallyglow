import AppKit

enum MixedProgressStyle: String, CaseIterable, Codable, Identifiable {
    case orbit, pulse, sweep, still, off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .orbit: "Orbit"
        case .pulse: "Pulse"
        case .sweep: "Sweep"
        case .still: "Static"
        case .off: "Off"
        }
    }

    var hint: String {
        switch self {
        case .orbit: "An amber arc orbits a green check."
        case .pulse: "A green check pulses over an amber terminal."
        case .sweep: "An amber cursor moves beside a green check."
        case .still: "A green check and a stationary amber arc."
        case .off: "Keep the standard Working icon."
        }
    }

    var isAnimated: Bool {
        switch self {
        case .orbit, .pulse, .sweep: true
        case .still, .off: false
        }
    }

    func image(appearance: NSAppearance, time: TimeInterval, animated: Bool, hasReadyResults: Bool = true) -> NSImage {
        if self == .off, let image = Signal.working.icon(for: appearance, accessibilityDescription: hint) {
            return image
        }
        let amber = Signal.working.tintColor(for: appearance)
        let green = Signal.completed.tintColor(for: appearance)
        let contrast: NSColor = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .black : .white
        let phase = animated && isAnimated
            ? time.truncatingRemainder(dividingBy: 1.4) / 1.4
            : 0.0
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            defer { context.restoreGState() }
            context.translateBy(x: bounds.minX, y: bounds.minY)
            context.scaleBy(x: bounds.width / 24, y: bounds.height / 24)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            switch self {
            case .orbit, .still, .off:
                context.setLineWidth(2.2)
                context.setStrokeColor(amber.withAlphaComponent(0.27).cgColor)
                context.strokeEllipse(in: CGRect(x: 3, y: 3, width: 18, height: 18))
                let start = CGFloat(phase * 2 * .pi + .pi / 2)
                context.setStrokeColor(amber.cgColor)
                context.addArc(center: CGPoint(x: 12, y: 12), radius: 9, startAngle: start,
                               endAngle: start + .pi * 1.08, clockwise: false)
                context.strokePath()
                if hasReadyResults {
                    Self.stroke([CGPoint(x: 8, y: 12), CGPoint(x: 11, y: 9), CGPoint(x: 16, y: 15)],
                                in: context, color: green, width: 2.4)
                }
            case .pulse:
                let growth = (1 - cos(phase * 2 * .pi)) / 2
                if !hasReadyResults { context.translateBy(x: 1.3, y: -0.5) }
                let terminalColor = hasReadyResults ? amber : amber.withAlphaComponent(0.52 + growth * 0.48)
                context.setLineWidth(2.1)
                context.setStrokeColor(terminalColor.cgColor)
                context.addPath(CGPath(roundedRect: CGRect(x: 3, y: 6, width: 15.4, height: 13),
                                       cornerWidth: 2, cornerHeight: 2, transform: nil))
                context.strokePath()
                Self.stroke([CGPoint(x: 6.7, y: 15.2), CGPoint(x: 9.3, y: 12.5), CGPoint(x: 6.7, y: 9.8)],
                            in: context, color: terminalColor, width: 1.9)
                guard hasReadyResults else { return true }
                let radius = 4.8 + growth * 1.4
                context.setFillColor(green.withAlphaComponent(0.24 * (1 - growth)).cgColor)
                context.fillEllipse(in: CGRect(x: 17.5 - radius, y: 7 - radius, width: radius * 2, height: radius * 2))
                context.setFillColor(green.cgColor)
                context.fillEllipse(in: CGRect(x: 13, y: 2.5, width: 9, height: 9))
                Self.stroke([CGPoint(x: 15.4, y: 7.1), CGPoint(x: 17, y: 5.6), CGPoint(x: 19.6, y: 8.4)],
                            in: context, color: contrast, width: 1.4)
            case .sweep:
                if !hasReadyResults { context.translateBy(x: 3.2, y: 0) }
                Self.stroke([CGPoint(x: 3.4, y: 16.2), CGPoint(x: 7.9, y: 12), CGPoint(x: 3.4, y: 7.8)],
                            in: context, color: amber, width: 2.2)
                Self.stroke([CGPoint(x: 8.7, y: 7.8), CGPoint(x: 12.5, y: 7.8)],
                            in: context, color: amber.withAlphaComponent(0.36), width: 2.1)
                let cursor = 8.7 + (1 - cos(phase * 2 * .pi)) * 1.9
                context.setFillColor(amber.cgColor)
                context.fillEllipse(in: CGRect(x: cursor - 1.05, y: 6.75, width: 2.1, height: 2.1))
                if hasReadyResults {
                    Self.stroke([CGPoint(x: 12, y: 12.2), CGPoint(x: 15.5, y: 8.8), CGPoint(x: 21, y: 16.2)],
                                in: context, color: green, width: 2.3)
                }
            }
            return true
        }
        image.accessibilityDescription = hasReadyResults ? "Working with results to review" : "Working"
        return image
    }

    private static func stroke(_ points: [CGPoint], in context: CGContext, color: NSColor, width: CGFloat) {
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.addLines(between: points)
        context.strokePath()
    }
}

extension Signal {
    func tint(for appearance: NSAppearance) -> UInt32 {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch self {
        case .questions: return dark ? 0xFF6C71 : 0xBB3035
        case .working: return dark ? 0xFFC566 : 0x9B5A00
        case .completed: return dark ? 0x68DA98 : 0x197646
        case .idle: return dark ? 0xAAB3BF : 0x616A77
        }
    }

    func tintColor(for appearance: NSAppearance) -> NSColor {
        let color = tint(for: appearance)
        return NSColor(srgbRed: Double(color >> 16) / 255,
                       green: Double((color >> 8) & 255) / 255,
                       blue: Double(color & 255) / 255, alpha: 1)
    }
}
