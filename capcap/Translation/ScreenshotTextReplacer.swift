import AppKit

/// Text that is translated and redrawn as one unit: a label or a paragraph.
struct ScreenshotTextBlock {
    private(set) var text: String
    /// Vision-normalized line rectangles with a bottom-left origin.
    private(set) var lines: [CGRect]

    /// Rebuilds paragraphs from recognized lines. Wrapped lines are translated
    /// together for context, while separate labels and menu items stay apart.
    static func blocks(from fragments: [RecognizedTextLine], imageSize: CGSize) -> [ScreenshotTextBlock] {
        func pixels(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * imageSize.width, y: rect.minY * imageSize.height,
                   width: rect.width * imageSize.width, height: rect.height * imageSize.height)
        }

        var blocks: [ScreenshotTextBlock] = []
        let sorted = fragments
            .filter { $0.boundingBox.width > 0 && $0.boundingBox.height > 0 }
            .sorted {
                $0.boundingBox.midY != $1.boundingBox.midY
                    ? $0.boundingBox.midY > $1.boundingBox.midY
                    : $0.boundingBox.minX < $1.boundingBox.minX
            }
        for fragment in sorted {
            // Tabs mark column gaps in rows joined by network OCR providers.
            let text = fragment.text.replacingOccurrences(of: "\t", with: " ")
            let rect = pixels(fragment.boundingBox)
            let match = blocks.lastIndex { block in
                continues(block.lines.map(pixels), with: rect, text: text)
            }
            if let match {
                blocks[match].append(text, rect: fragment.boundingBox)
            } else {
                blocks.append(ScreenshotTextBlock(text: text, lines: [fragment.boundingBox]))
            }
        }
        return blocks
    }

    /// True when the block's last line looks wrapped into `next`: similar size,
    /// normal leading, shared left edge, and long enough to reach the margin.
    private static func continues(_ lines: [CGRect], with next: CGRect, text: String) -> Bool {
        guard let last = lines.last, let maxX = lines.map(\.maxX).max() else { return false }
        let height = min(last.height, next.height)
        let gap = last.minY - next.maxY
        let bullets: Set<Character> = ["•", "·", "-", "–", "*", "●", "○", "▪"]
        guard max(last.height, next.height) <= height * 1.35,
              gap > -height * 0.4, gap < height * 0.95,
              abs(next.minX - last.minX) < height * 1.2,
              last.width >= height * 12,
              last.maxX >= max(maxX, next.maxX) - height * 6,
              let first = text.first, !bullets.contains(first) else { return false }
        return true
    }

    private mutating func append(_ next: String, rect: CGRect) {
        let spaceless = text.last?.isSpacelessScript == true && next.first?.isSpacelessScript == true
        text += (spaceless ? "" : " ") + next
        lines.append(rect)
    }
}

/// Paints translations over the source text of a screenshot, matching the
/// surrounding background, text color, and approximate size.
enum ScreenshotTextReplacer {
    struct Replacement {
        let lines: [CGRect]
        let text: String
    }

    private struct Placement {
        let text: String
        let rect: CGRect
        let lineHeight: CGFloat
        let isSingleLine: Bool
        let isCentered: Bool
        let color: Pixel
    }

    static func render(_ replacements: [Replacement], on source: CGImage) -> CGImage? {
        guard let canvas = PixelCanvas(source) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let lineRects = replacements.map { item in
            item.lines.map {
                CGRect(x: $0.minX * bounds.width, y: $0.minY * bounds.height,
                       width: $0.width * bounds.width, height: $0.height * bounds.height)
            }
        }

        // Sample everything before painting, so one block's cover cannot change
        // the colors measured for its neighbour.
        var covers: [(rect: CGRect, color: Pixel)] = []
        var placements: [Placement] = []
        var occupied = lineRects.map { $0.reduce(CGRect.null) { $0.union($1) } }
        for (index, item) in replacements.enumerated() {
            let rects = lineRects[index]
            guard let first = rects.first else { continue }
            var foreground: Pixel?
            for rect in rects {
                let background = canvas.background(around: rect)
                if foreground == nil { foreground = canvas.foreground(in: rect, background: background) }
                let bleed = max(2, rect.height * 0.08)
                covers.append((rect.insetBy(dx: -bleed, dy: -bleed).intersection(bounds), background))
            }

            let heights = rects.map(\.height).sorted()
            let lineHeight = heights[heights.count / 2]
            var area = occupied[index]
            var isCentered = false
            if rects.count == 1 {
                let others = occupied.enumerated().filter { $0.offset != index }.map(\.element)
                (area, isCentered) = freeArea(
                    around: first, canvas: canvas, others: others, bounds: bounds
                )
                occupied[index] = area
            }
            placements.append(Placement(
                text: item.text, rect: area, lineHeight: lineHeight,
                isSingleLine: rects.count == 1, isCentered: isCentered,
                color: foreground ?? Pixel(r: 0, g: 0, b: 0)
            ))
        }

        let context = canvas.context
        for cover in covers {
            context.setFillColor(cover.color.cgColor(in: canvas.colorSpace))
            context.fill(cover.rect)
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for placement in placements { draw(placement, colorSpace: canvas.colorSpace) }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// Translations are often longer than their source. A single-line label may
    /// grow into the plain background beside it, but never across other text or
    /// a visible edge. Labels centered between two edges stay centered.
    private static func freeArea(
        around rect: CGRect, canvas: PixelCanvas, others: [CGRect], bounds: CGRect
    ) -> (CGRect, Bool) {
        let background = canvas.background(around: rect)
        let start = max(2, rect.height * 0.12)
        let margin = rect.height * 0.4
        var left = canvas.plainEdge(from: rect.minX - start, step: -1, beside: rect, matching: background)
        var right = canvas.plainEdge(from: rect.maxX + start, step: 1, beside: rect, matching: background)
        for other in others where other.minY < rect.maxY && other.maxY > rect.minY {
            if other.midX > rect.midX { right = min(right, other.minX) }
            else { left = max(left, other.maxX) }
        }
        let spaceLeft = max(0, rect.minX - left - margin)
        let spaceRight = max(0, right - rect.maxX - margin)

        let hasEdges = left > bounds.minX + 1 && right < bounds.maxX - 1
        if hasEdges, abs(spaceLeft - spaceRight) <= rect.height * 0.6 {
            let space = min(spaceLeft, spaceRight)
            return (rect.insetBy(dx: -space, dy: 0), true)
        }
        return (CGRect(x: rect.minX, y: rect.minY, width: rect.width + spaceRight, height: rect.height), false)
    }

    private static func draw(_ placement: Placement, colorSpace: CGColorSpace) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = placement.isCentered ? .center : .natural
        paragraph.lineBreakMode = .byWordWrapping
        let color = NSColor(cgColor: placement.color.cgColor(in: colorSpace)) ?? .black
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let rect = placement.rect
        // Recognized boxes hug the glyphs, while font line heights add leading.
        let maxHeight = rect.height * (placement.isSingleLine ? 1.35 : 1.1)
        let minimumSize = max(6, placement.lineHeight * 0.4)

        var size = max(minimumSize, placement.lineHeight * 0.8)
        while true {
            let string = NSAttributedString(string: placement.text, attributes: [
                .font: NSFont.systemFont(ofSize: size),
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ])
            let measured = string.boundingRect(
                with: CGSize(width: rect.width, height: .greatestFiniteMagnitude), options: options
            )
            let fits = measured.height <= maxHeight && measured.width <= rect.width + 1
            if fits || size <= minimumSize {
                let height = ceil(measured.height)
                // Paragraphs keep their first line in place; labels stay centered.
                let y = placement.isSingleLine ? rect.midY - height / 2 : rect.maxY - height
                string.draw(
                    with: CGRect(x: rect.minX, y: y, width: rect.width, height: height),
                    options: options
                )
                return
            }
            size = max(minimumSize, size * 0.94)
        }
    }
}

private struct Pixel {
    var r: Int
    var g: Int
    var b: Int

    var luminance: Int { (r * 299 + g * 587 + b * 114) / 1000 }

    func distance(to other: Pixel) -> Int {
        max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
    }

    func cgColor(in space: CGColorSpace) -> CGColor {
        let components = [CGFloat(r) / 255, CGFloat(g) / 255, CGFloat(b) / 255, 1]
        return CGColor(colorSpace: space, components: components)
            ?? CGColor(srgbRed: components[0], green: components[1], blue: components[2], alpha: 1)
    }
}

/// An editable copy of the screenshot with readable pixels. Coordinates use a
/// bottom-left origin, like Core Graphics and Vision.
private struct PixelCanvas {
    let context: CGContext
    let colorSpace: CGColorSpace
    private let data: UnsafeMutablePointer<UInt8>
    private let bytesPerRow: Int
    private let width: Int
    private let height: Int

    init?(_ image: CGImage) {
        func makeContext(_ space: CGColorSpace) -> CGContext? {
            CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
        // Keep the display's own profile where possible to avoid a color shift.
        let native = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = native.flatMap(makeContext) ?? makeContext(sRGB),
              let raw = context.data,
              let space = context.colorSpace else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        self.context = context
        colorSpace = space
        data = raw.assumingMemoryBound(to: UInt8.self)
        bytesPerRow = context.bytesPerRow
        width = image.width
        height = image.height
    }

    private func pixel(_ x: Int, _ y: Int) -> Pixel {
        let column = min(max(x, 0), width - 1)
        let row = height - 1 - min(max(y, 0), height - 1)
        let base = data + row * bytesPerRow + column * 4
        return Pixel(r: Int(base[0]), g: Int(base[1]), b: Int(base[2]))
    }

    /// The most common color just outside the text, so a nearby icon or border
    /// does not tint the result as an average would.
    func background(around rect: CGRect) -> Pixel {
        let box = rect.insetBy(dx: -2, dy: -2)
        let (minX, maxX) = (Int(box.minX), Int(box.maxX))
        let (minY, maxY) = (Int(box.minY), Int(box.maxY))
        var samples: [Pixel] = []
        for x in stride(from: minX, through: maxX, by: max(1, (maxX - minX) / 120)) {
            samples.append(pixel(x, minY))
            samples.append(pixel(x, maxY))
        }
        for y in stride(from: minY, through: maxY, by: max(1, (maxY - minY) / 40)) {
            samples.append(pixel(minX, y))
            samples.append(pixel(maxX, y))
        }
        let groups = Dictionary(grouping: samples) { ($0.r >> 4) << 8 | ($0.g >> 4) << 4 | ($0.b >> 4) }
        return average(groups.values.max { $0.count < $1.count } ?? samples)
    }

    /// The color that stands out most from the background. Antialiased edges
    /// are blends of both and are left out.
    func foreground(in rect: CGRect, background: Pixel) -> Pixel {
        let step = max(1, Int((rect.width * rect.height / 20_000).squareRoot()))
        var samples: [(pixel: Pixel, distance: Int)] = []
        for y in stride(from: Int(rect.minY), through: Int(rect.maxY), by: step) {
            for x in stride(from: Int(rect.minX), through: Int(rect.maxX), by: step) {
                let value = pixel(x, y)
                samples.append((value, value.distance(to: background)))
            }
        }
        let strongest = samples.map(\.distance).max() ?? 0
        guard strongest >= 40 else {
            return background.luminance > 127 ? Pixel(r: 0, g: 0, b: 0) : Pixel(r: 255, g: 255, b: 255)
        }
        return average(samples.filter { $0.distance * 5 >= strongest * 4 }.map(\.pixel))
    }

    /// Walks away from the text until a column stops matching the background.
    func plainEdge(from start: CGFloat, step: Int, beside rect: CGRect, matching background: Pixel) -> CGFloat {
        var x = Int(start)
        let rows = stride(from: Int(rect.minY), through: Int(rect.maxY), by: max(1, Int(rect.height / 10)))
        while x >= 0, x < width {
            for y in rows where pixel(x, y).distance(to: background) > 20 { return CGFloat(x) }
            x += step
        }
        return CGFloat(min(max(x, 0), width))
    }

    private func average(_ pixels: [Pixel]) -> Pixel {
        guard !pixels.isEmpty else { return Pixel(r: 255, g: 255, b: 255) }
        return Pixel(
            r: pixels.reduce(0) { $0 + $1.r } / pixels.count,
            g: pixels.reduce(0) { $0 + $1.g } / pixels.count,
            b: pixels.reduce(0) { $0 + $1.b } / pixels.count
        )
    }
}

private extension Character {
    /// Chinese and Japanese wrap without a space. Korean does not.
    var isSpacelessScript: Bool {
        unicodeScalars.contains {
            switch $0.value {
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF:
                return true
            default:
                return false
            }
        }
    }
}
