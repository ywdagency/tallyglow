import AppKit

enum AgentStatusMark {
    case claude
    case gpt

    static func join(_ images: [NSImage]) -> NSImage? {
        guard images.count > 1 else { return images.first }
        let spacing: CGFloat = 8
        let width = images.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(images.count - 1)
        let height = images.map(\.size.height).max() ?? 18
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for image in images {
                image.draw(at: NSPoint(x: x, y: (height - image.size.height) / 2),
                           from: .zero, operation: .sourceOver, fraction: 1)
                x += image.size.width + spacing
            }
            return true
        }
    }

    func image(beside status: NSImage, appearance: NSAppearance) -> NSImage {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let mark: NSImage?
        switch self {
        case .claude: mark = Self.claudeMark(dark: dark)
        case .gpt: mark = Self.gptMark(dark: dark)
        }
        guard let mark else { return status }

        let offset = ceil(mark.size.width) + 3
        let image = NSImage(size: NSSize(width: status.size.width + offset, height: status.size.height), flipped: false) { _ in
            mark.draw(at: NSPoint(x: 0, y: (status.size.height - mark.size.height) / 2),
                      from: .zero, operation: .sourceOver, fraction: 1)
            status.draw(at: NSPoint(x: offset, y: 0), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.accessibilityDescription = status.accessibilityDescription
        return image
    }

    private static func claudeMark(dark: Bool) -> NSImage? {
        let tint = dark
            ? NSColor(srgbRed: 1, green: 0.64, blue: 0.50, alpha: 1)
            : NSColor(srgbRed: 0.66, green: 0.28, blue: 0.16, alpha: 1)
        let configuration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [tint]))
        return NSImage(systemSymbolName: "asterisk", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }

    private static func gptMark(dark: Bool) -> NSImage {
        let tint = dark ? NSColor(white: 0.94, alpha: 1) : NSColor(white: 0.18, alpha: 1)
        let label = NSAttributedString(string: "GPT", attributes: [
            .font: NSFont.systemFont(ofSize: 8, weight: .bold),
            .foregroundColor: tint
        ])
        let labelSize = label.size()
        let size = NSSize(width: ceil(labelSize.width) + 6, height: 13)
        return NSImage(size: size, flipped: false) { bounds in
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            outline.lineWidth = 1
            tint.withAlphaComponent(0.62).setStroke()
            outline.stroke()
            label.draw(at: NSPoint(x: bounds.midX - labelSize.width / 2, y: bounds.midY - labelSize.height / 2))
            return true
        }
    }
}

enum ReadyBadge {
    static func image(over icon: NSImage, count: Int, appearance: NSAppearance) -> NSImage {
        guard count > 0 else { return icon }

        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let label = NSAttributedString(string: String(count), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: isDark ? NSColor.black : NSColor.white
        ])
        let labelSize = label.size()
        let badgeWidth = max(16, ceil(labelSize.width) + 8)
        let badgeHeight: CGFloat = 14
        let height = max(icon.size.height, badgeHeight)
        let badge = NSRect(x: icon.size.width + 4, y: (height - badgeHeight) / 2, width: badgeWidth, height: badgeHeight)
        let color = Signal.completed.tintColor(for: appearance)
        let image = NSImage(size: NSSize(width: badge.maxX, height: height), flipped: false) { _ in
            icon.draw(in: NSRect(x: 0, y: (height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height))
            color.setFill()
            NSBezierPath(roundedRect: badge, xRadius: badgeHeight / 2, yRadius: badgeHeight / 2).fill()
            label.draw(at: NSPoint(x: badge.midX - labelSize.width / 2, y: badge.midY - labelSize.height / 2))
            return true
        }
        image.accessibilityDescription = icon.accessibilityDescription
        return image
    }
}
