import UIKit

/// The demo library's cover art, drawn when a cover is first asked for
/// and kept for the life of the app. Forty JPEG files in the bundle were
/// a megabyte and a half for a library most people never open; drawn,
/// they are a few milliseconds each and nothing to download.
///
/// A cover is a colour field whose hue comes from a hash of the title,
/// so it is the same every time, with the title and author set in the
/// system serif. It is square, as every screen shows covers.
enum DemoCovers {
    static let side = 600

    private static let lock = NSLock()
    nonisolated(unsafe) private static var drawn: [String: Data] = [:]

    static func jpeg(for book: DemoCatalog.Book) -> Data {
        if let data = lock.withLock({ drawn[book.id] }) { return data }
        let data = draw(title: book.title, subtitle: book.subtitle, author: book.authors.joined(separator: ", "))
        lock.withLock { drawn[book.id] = data }
        return data
    }

    static func clearCache() {
        lock.withLock { drawn.removeAll() }
    }

    /// FNV-1a: the colour of a title does not change between launches.
    private static func hash(_ text: String) -> UInt64 {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        return value
    }

    private static func serif(_ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: size) } ?? base
    }

    private static func draw(title: String, subtitle: String?, author: String) -> Data {
        let h = hash(title)
        let hue = CGFloat(h % 360) / 360
        let saturation = 0.35 + CGFloat((h >> 12) % 30) / 100
        let brightness = 0.42 + CGFloat((h >> 24) % 22) / 100
        let top = UIColor(hue: hue, saturation: saturation, brightness: brightness + 0.12, alpha: 1)
        let bottom = UIColor(hue: (hue + 0.06).truncatingRemainder(dividingBy: 1), saturation: saturation + 0.1, brightness: brightness - 0.12, alpha: 1)
        let ink = UIColor(hue: hue, saturation: 0.08, brightness: 0.98, alpha: 1)

        let side = CGFloat(Self.side)
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { context in
            let colors = [top.cgColor, bottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
            }

            // A soft circle and an inset frame, placed by the hash, for variety.
            let radius = CGFloat(200 + (h >> 32) % 160)
            let centre = CGPoint(x: CGFloat(80 + (h >> 40) % 440), y: CGFloat(260 + (h >> 48) % 260))
            ink.withAlphaComponent(0.08).setFill()
            UIBezierPath(ovalIn: CGRect(x: centre.x - radius / 2, y: centre.y - radius / 2, width: radius, height: radius)).fill()
            ink.withAlphaComponent(0.55).setStroke()
            let frame = UIBezierPath(rect: bounds.insetBy(dx: 26, dy: 26))
            frame.lineWidth = 2
            frame.stroke()

            let centred = NSMutableParagraphStyle()
            centred.alignment = .center
            centred.lineBreakMode = .byWordWrapping
            let width = side - 116
            func height(of text: NSAttributedString, limit: CGFloat) -> CGFloat {
                ceil(text.boundingRect(with: CGSize(width: width, height: limit), options: [.usesLineFragmentOrigin], context: nil).height)
            }

            let titleSize: CGFloat = title.count > 30 ? 46 : (title.count > 16 ? 56 : 66)
            let titleText = NSAttributedString(string: title, attributes: [
                .font: serif(titleSize, .semibold), .foregroundColor: ink, .paragraphStyle: centred,
            ])
            var y: CGFloat = 92
            let titleHeight = height(of: titleText, limit: 300)
            titleText.draw(with: CGRect(x: 58, y: y, width: width, height: titleHeight), options: [.usesLineFragmentOrigin], context: nil)
            y += titleHeight + 20

            if let subtitle {
                let subtitleText = NSAttributedString(string: subtitle, attributes: [
                    .font: serif(26, .regular), .foregroundColor: ink.withAlphaComponent(0.85), .paragraphStyle: centred,
                ])
                let subtitleHeight = height(of: subtitleText, limit: 90)
                subtitleText.draw(with: CGRect(x: 58, y: y, width: width, height: subtitleHeight), options: [.usesLineFragmentOrigin], context: nil)
                y += subtitleHeight + 20
            }
            ink.withAlphaComponent(0.7).setFill()
            UIRectFill(CGRect(x: side / 2 - 40, y: y, width: 80, height: 2))

            let authorText = NSAttributedString(string: author.uppercased(), attributes: [
                .font: serif(24, .medium), .foregroundColor: ink, .paragraphStyle: centred, .kern: 3,
            ])
            let authorHeight = height(of: authorText, limit: 70)
            authorText.draw(with: CGRect(x: 58, y: side - 64 - authorHeight, width: width, height: authorHeight), options: [.usesLineFragmentOrigin], context: nil)
        }
        return image.jpegData(compressionQuality: 0.72) ?? Data()
    }
}
