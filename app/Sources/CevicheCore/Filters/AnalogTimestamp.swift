import CoreGraphics
import CoreImage
import CoreText
import Foundation

/// The date a film camera's data back printed into the corner of the frame: segment digits lit by LEDs behind the
/// film, so the light adds to the picture, burns to orange-yellow where the segments are and glows red round them, and
/// hardly shows on a bright sky. Numbers are seven-segment, DSEG7 Classic; month names and AM/PM need the letters of
/// the fourteen-segment DSEG14 Classic, which then draws the whole stamp, as on the cameras that spelled the month.
/// Both are SIL OFL 1.1, bundled unmodified.
///
/// The date is the photo's own, as the camera's clock read it, moved by the filter's "shift" in minutes: a stack set on
/// one photo of a series keeps each photo's own date. Dates are wall-clock times with no time zone, held as GMT.
public enum AnalogTimestamp {
    /// The layouts data backs offered, by sample. In this order for good: a saved recipe holds one by its place.
    public static let formats = ["'98 12 31", "12 31 '98", "31 12 '98", "31 23:59", "11:59 PM", "DEC 31 '98", "31 DEC '98"]
    /// Whether the format shows the time, so the date picker asks for one.
    public static func showsTime(_ filter: CreativeFilter) -> Bool { [3, 4].contains(Int(filter["format"].rounded())) }

    // MARK: Dates

    private static let gmt = TimeZone(identifier: "GMT")!
    private static func formatter(_ zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = zone; formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter
    }
    /// `date` on this Mac's clock, as `ImageInfo.captureTime` holds a time.
    public static func wallClock(_ date: Date) -> String { formatter(.current).string(from: date) }
    /// The photo's time, `YYYY-MM-DDTHH:MM:SS`, as GMT.
    public static func photoDate(_ captureTime: String?) -> Date? { captureTime.flatMap { formatter(gmt).date(from: String($0.prefix(19))) } }
    /// The date the stamp shows on a photo taken at `captureTime`.
    public static func date(_ filter: CreativeFilter, captureTime: String?) -> Date? {
        photoDate(captureTime).map { $0.addingTimeInterval(filter["shift"].rounded() * 60) }
    }
    /// The same wall-clock time in this Mac's time zone, for a date picker, and back.
    public static func local(_ date: Date) -> Date { date.addingTimeInterval(-Double(TimeZone.current.secondsFromGMT(for: date))) }
    public static func fromLocal(_ date: Date) -> Date { date.addingTimeInterval(Double(TimeZone.current.secondsFromGMT(for: date))) }

    private static let months = ["JAN", "FEB", "MAR", "APR", "MAY", "JUN", "JUL", "AUG", "SEP", "OCT", "NOV", "DEC"]
    /// What the stamp reads, in its format: the year's last two digits after an apostrophe, months in English capitals
    /// as the cameras had them. A 12-hour time leaves the tens of the hour dark rather than lighting a zero; "!" is
    /// that dark cell.
    public static func text(_ date: Date, format: Int) -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let two: (Int?) -> String = { String(format: "%02d", ($0 ?? 0) % 100) }
        let year = "'" + two(c.year), month = two(c.month), day = two(c.day), minute = two(c.minute)
        let name = months[max(0, min(11, (c.month ?? 1) - 1))]
        switch format {
        case 1: return "\(month) \(day) \(year)"
        case 2: return "\(day) \(month) \(year)"
        case 3: return "\(day) \(two(c.hour)):\(minute)"
        case 4:
            let hour = c.hour ?? 0, twelve = hour % 12 == 0 ? 12 : hour % 12
            return (twelve < 10 ? "!\(twelve)" : "\(twelve)") + ":\(minute) " + (hour < 12 ? "AM" : "PM")
        case 5: return "\(name) \(day) \(year)"
        case 6: return "\(day) \(name) \(year)"
        default: return "\(year) \(month) \(day)"
        }
    }

    /// The stamp's text as a person reads it, with dark cells as spaces: for the format menu, on the photo's own date.
    public static func label(_ date: Date, format: Int) -> String { text(date, format: format).replacingOccurrences(of: "!", with: " ") }

    // MARK: Layout

    private struct Font: @unchecked Sendable {
        let font: CTFont
        /// Per point of font size: the height of a digit's segments, where they start above the baseline, a digit's
        /// cell.
        let ink: CGFloat, base: CGFloat, cell: CGFloat
        /// True for the fourteen-segment face, which has letters and an apostrophe of its own.
        let letters: Bool
    }
    private static func load(_ name: String, letters: Bool) -> Font? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "ttf"),
              let provider = CGDataProvider(url: url as CFURL), let cg = CGFont(provider) else { return nil }
        let font = CTFontCreateWithGraphicsFont(cg, 1, nil, nil)
        var eight = glyph("8", in: font), advance = CGSize.zero
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &eight, nil, 1)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &eight, &advance, 1)
        return Font(font: font, ink: bounds.height, base: bounds.minY, cell: advance.width, letters: letters)
    }
    private static let sevenSegment = load("DSEG7Classic-BoldItalic", letters: false)
    private static let fourteenSegment = load("DSEG14Classic-BoldItalic", letters: true)
    private static func font(for text: String) -> Font? { text.contains(where: \.isLetter) ? fourteenSegment : sevenSegment }
    private static func glyph(_ character: Character, in font: CTFont) -> CGGlyph {
        var units = Array(String(character).utf16), glyphs = [CGGlyph](repeating: 0, count: units.count)
        _ = CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
        return glyphs[0]
    }
    /// A character's width: a digit's cell, also a letter's and a dark digit's; a space, the apostrophe and the colon
    /// narrower, as on a data back's display.
    private static func advance(_ character: Character, cell: CGFloat) -> CGFloat {
        switch character {
        case " ": cell * 0.5
        case "'": cell * 0.45
        case ":": cell * 0.4
        default: cell
        }
    }
    /// The digits' height in pixels on a picture of `size`: 2–7 % of the short side by Size, about what a data back
    /// printed on a 35 mm frame at 40.
    static func height(_ filter: CreativeFilter, size: CGSize) -> CGFloat { min(size.width, size.height) * (0.02 + 0.05 * filter["size"] / 100) }

    /// Where the stamp's digits are on a picture of `size`, from its top left; nil without a date to show. A data
    /// back printed along the film, so on a portrait picture the stamp is in the landscape frame the camera saw,
    /// turned with it: held grip up, its bottom right corner is the picture's bottom left and the date reads downwards.
    public static func frame(_ filter: CreativeFilter, captureTime: String?, in size: CGSize) -> CGRect? {
        guard size.height > size.width else { return filmFrame(filter, captureTime: captureTime, in: size) }
        return filmFrame(filter, captureTime: captureTime, in: CGSize(width: size.height, height: size.width))
            .map { CGRect(x: size.width - $0.maxY, y: $0.minX, width: $0.height, height: $0.width) }
    }
    /// Where the stamp is in a landscape frame of `size`, upright.
    private static func filmFrame(_ filter: CreativeFilter, captureTime: String?, in size: CGSize) -> CGRect? {
        guard let date = date(filter, captureTime: captureTime), size.width > 0, size.height > 0 else { return nil }
        let text = text(date, format: Int(filter["format"].rounded()))
        guard let font = font(for: text) else { return nil }
        let h = height(filter, size: size), cell = font.cell / font.ink
        let w = text.reduce(0) { $0 + advance($1, cell: cell) } * h
        let margin = min(size.width, size.height) * 0.055
        let corner = Int(filter["corner"].rounded())
        let right = corner == 0 || corner == 2, bottom = corner < 2
        return CGRect(x: right ? size.width - margin - w : margin, y: bottom ? size.height - margin - h : margin, width: w, height: h)
    }

    /// The digits, white on black, `h` pixels tall with room round them; and where the digits start inside it.
    private static func mask(_ text: String, height h: CGFloat) -> (CGImage, CGPoint)? {
        guard let font = font(for: text), h >= 2 else { return nil }
        let size = h / font.ink, cell = font.cell * size
        let ctFont = CTFontCreateCopyWithAttributes(font.font, size, nil, nil)
        let pad = (h * 0.3).rounded(.up)
        let width = Int((text.reduce(0) { $0 + advance($1, cell: cell) } + 2 * pad).rounded(.up)), height = Int((h + 2 * pad).rounded(.up))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        let baseline = pad - font.base * size
        var x = pad
        for character in text {
            let w = advance(character, cell: cell)
            switch character {
            case " ", "!": break
            case "'" where !font.letters:
                // DSEG7 has no apostrophe: a data back lights one upper segment, which is the top of DSEG's "1"
                // moved into the narrow cell.
                var one = glyph("1", in: ctFont)
                let ink = CTFontGetBoundingRectsForGlyphs(ctFont, .horizontal, &one, nil, 1)
                context.saveGState()
                context.clip(to: CGRect(x: x, y: pad + h * 0.52, width: w, height: h))
                var at = CGPoint(x: x + (w - ink.width) / 2 - ink.minX, y: baseline)
                CTFontDrawGlyphs(ctFont, &one, &at, 1, context)
                context.restoreGState()
            default:
                var g = glyph(character, in: ctFont)
                // The colon has no advance and DSEG14's apostrophe a whole cell: each is centred in its own.
                let ink = CTFontGetBoundingRectsForGlyphs(ctFont, .horizontal, &g, nil, 1)
                var at = CGPoint(x: character == ":" || character == "'" ? x + (w - ink.width) / 2 - ink.minX : x, y: baseline)
                CTFontDrawGlyphs(ctFont, &g, &at, 1, context)
            }
            x += w
        }
        return context.makeImage().map { ($0, CGPoint(x: pad, y: pad)) }
    }

    /// The light of the stamp, linear, and the glow round it redder: the usual orange-red LED, a deep red, the yellow
    /// some backs had, and white for black-and-white film, which takes the LED's light as grey.
    public static let colors = [L10n.tr("Orange"), L10n.tr("Red"), L10n.tr("Yellow"), L10n.tr("White")]
    static let tints: [CIVector] = [CIVector(x: 1, y: 0.25, z: 0.03), CIVector(x: 1, y: 0.07, z: 0.02), CIVector(x: 1, y: 0.6, z: 0.06), CIVector(x: 0.8, y: 0.8, z: 0.8)]

    /// The stamp printed into `image`, a picture without its border. A portrait picture is turned back to the
    /// landscape frame the camera saw, stamped there and turned up again, as `frame` places it.
    static func apply(_ image: CIImage, filter: CreativeFilter, captureTime: String?) -> CIImage {
        let extent = image.extent
        guard extent.height > extent.width else { return stamp(image, filter: filter, captureTime: captureTime) }
        let turn = FilterRenderer.filmTurn(extent)
        return stamp(image.transformed(by: turn), filter: filter, captureTime: captureTime).transformed(by: turn.inverted()).cropped(to: extent)
    }
    private static func stamp(_ image: CIImage, filter: CreativeFilter, captureTime: String?) -> CIImage {
        let extent = image.extent
        guard filter.amount > 0, let frame = filmFrame(filter, captureTime: captureTime, in: extent.size),
              let date = date(filter, captureTime: captureTime),
              let (cg, origin) = mask(text(date, format: Int(filter["format"].rounded())), height: frame.height) else { return image }
        // Rows count from the top in the frame and from the bottom here.
        let x = extent.minX + frame.minX - origin.x, y = extent.maxY - frame.maxY - origin.y
        let digits = CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: x, y: y))
        let h = frame.height
        // Dark round the mask, not its edge pixels repeated.
        let dark = digits.composited(over: CIImage(color: .black))
        let core = dark.applyingGaussianBlur(sigma: max(0.5, h * 0.025))
        let halo = dark.applyingGaussianBlur(sigma: max(1, h * 0.3))
        let region = frame.insetBy(dx: -h * 1.2, dy: -h * 1.2)
        let area = CGRect(x: extent.minX + region.minX, y: extent.maxY - region.maxY, width: region.width, height: region.height).intersection(extent)
        let tint = tints[min(tints.count - 1, max(0, Int(filter["color"].rounded())))]
        guard !area.isEmpty, let lit = glow.apply(extent: area, arguments: [image, core, halo, tint, filter.amount / 100]) else { return image }
        return lit.composited(over: image).cropped(to: extent)
    }
    /// Exposure added to the film, which saturates: `1 − (1 − x)·e^(−light)` over what was already there.
    private static let glow = FilterRenderer.kernel("filterTimestamp", "coreimage::sample_t s, coreimage::sample_t core, coreimage::sample_t halo, float3 tint, float amount", """
        float3 warm = tint.r == tint.b ? float3(1.0) : float3(1.0, 0.5, 0.4);
        float3 light = amount * (2.5 * core.r * tint + 0.6 * halo.r * tint * warm);
        float3 x = clamp(s.rgb, 0.0, 1.0);
        return float4(s.rgb + (1.0 - x) * (1.0 - exp(-light)), s.a);
        """)
}
