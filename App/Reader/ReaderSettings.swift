import SwiftUI
import UIKit

struct ReaderTheme: Identifiable, Equatable {
    let id: String
    let name: String
    let background: UIColor
    let text: UIColor
    let link: UIColor
    let secondary: UIColor
    let isDark: Bool

    var bg: Color { Color(background) }
    var fg: Color { Color(text) }

    static func hex(_ v: UInt32) -> UIColor {
        UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    // Gentle, low-contrast pairs: never pure black on pure white.
    static let paper = ReaderTheme(id: "paper", name: "Paper", background: hex(0xFBF8F2), text: hex(0x24211D),
                                   link: hex(0x8A4B2A), secondary: hex(0x8C857A), isDark: false)
    static let sepia = ReaderTheme(id: "sepia", name: "Sepia", background: hex(0xF4E9D4), text: hex(0x3F3324),
                                   link: hex(0x8A4B2A), secondary: hex(0x9A8B74), isDark: false)
    static let stone = ReaderTheme(id: "stone", name: "Stone", background: hex(0xE6E3DD), text: hex(0x2C2B29),
                                   link: hex(0x5A4E8A), secondary: hex(0x85817A), isDark: false)
    static let dusk = ReaderTheme(id: "dusk", name: "Dusk", background: hex(0x2E2B28), text: hex(0xD6CFC3),
                                  link: hex(0xE0A877), secondary: hex(0x8D867B), isDark: true)
    static let night = ReaderTheme(id: "night", name: "Night", background: hex(0x141312), text: hex(0xB9B1A4),
                                   link: hex(0xD49A68), secondary: hex(0x6E685F), isDark: true)
    static let black = ReaderTheme(id: "black", name: "Black", background: hex(0x000000), text: hex(0x9A938A),
                                   link: hex(0xC08C5E), secondary: hex(0x55504A), isDark: true)
    static let red = ReaderTheme(id: "red", name: "Red light", background: hex(0x000000), text: hex(0xB4473A),
                                 link: hex(0xD0614F), secondary: hex(0x6A2A22), isDark: true)

    static let all: [ReaderTheme] = [paper, sepia, stone, dusk, night, black, red]
    static func named(_ id: String) -> ReaderTheme { all.first { $0.id == id } ?? paper }

    var hexBackground: String { background.hexString }
    var hexText: String { text.hexString }
    var hexLink: String { link.hexString }
}

extension UIColor {
    var hexString: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }
}

struct ReaderFont: Identifiable, Equatable {
    let id: String
    let name: String
    let css: String           // CSS font-family
    let previewName: String?  // for native previews; nil = system serif/sans

    static let all: [ReaderFont] = [
        ReaderFont(id: "literata", name: "Literata", css: "'Literata', Georgia, serif", previewName: "Literata-Regular"),
        ReaderFont(id: "newyork", name: "New York", css: "ui-serif, 'New York', Georgia, serif", previewName: nil),
        ReaderFont(id: "garamond", name: "Garamond", css: "'EB Garamond', Garamond, serif", previewName: "EBGaramond-Regular"),
        ReaderFont(id: "sourceserif", name: "Source Serif", css: "'Source Serif 4', Georgia, serif", previewName: "SourceSerif4Roman-Regular"),
        ReaderFont(id: "newsreader", name: "Newsreader", css: "'Newsreader', Georgia, serif", previewName: "Newsreader16pt-Regular"),
        ReaderFont(id: "iowan", name: "Iowan", css: "'Iowan Old Style', 'Palatino', serif", previewName: "IowanOldStyle-Roman"),
        ReaderFont(id: "charter", name: "Charter", css: "'Charter', Georgia, serif", previewName: "Charter-Roman"),
        ReaderFont(id: "palatino", name: "Palatino", css: "'Palatino', 'Book Antiqua', serif", previewName: "Palatino-Roman"),
        ReaderFont(id: "sf", name: "San Francisco", css: "system-ui, -apple-system, sans-serif", previewName: "sans"),
        ReaderFont(id: "atkinson", name: "Atkinson", css: "'Atkinson Hyperlegible Next', system-ui, sans-serif", previewName: "AtkinsonHyperlegibleNext-Regular"),
        ReaderFont(id: "publisher", name: "Original", css: "", previewName: nil)
    ]

    static func named(_ id: String) -> ReaderFont { all.first { $0.id == id } ?? all[0] }

    func preview(size: CGFloat) -> Font {
        switch previewName {
        case nil where id == "newyork": return .system(size: size, design: .serif)
        case "sans": return .system(size: size)
        case let name?: return .custom(name, size: size)
        default: return .system(size: size, design: .serif)
        }
    }
}

enum PageTurn: String, Codable, CaseIterable, Identifiable {
    case slide, curl, fade, instant
    var id: String { rawValue }
    var label: String {
        switch self { case .slide: "Slide"; case .curl: "Page turn"; case .fade: "Fade"; case .instant: "None" }
    }
}

struct ReaderSettings: Codable, Equatable {
    var fontID = "literata"
    var fontSize: Double = 18
    var lineSpacing: Double = 1.5
    var margin: Double = 1.0          // 0.6 narrow ... 1.6 wide
    var justify = true              // straight edges both sides, like Apple Books (hyphenation keeps word gaps even)
    var hyphenate = true
    var boldText = false
    var publisherStyles = false
    var themeID = "paper"
    var autoNight = true              // follow the phone's dark mode
    var nightThemeID = "night"
    var warmth: Double = 0            // 0...1
    var dim: Double = 0               // extra dimming below the lowest brightness, 0...1
    var pageTurn: PageTurn = .slide
    var twoPagesOnWideScreens = true
    var version = 3

    static let sizes: [Double] = [13, 14, 15, 16, 17, 18, 19, 20, 22, 24, 26, 28, 31, 34, 38]

    func theme(dark: Bool) -> ReaderTheme {
        ReaderTheme.named(autoNight && dark ? nightThemeID : themeID)
    }

    /// Anything that changes how many pages there are.
    func layoutKey(width: CGFloat, height: CGFloat) -> String {
        "\(fontID)|\(fontSize)|\(lineSpacing)|\(margin)|\(justify)|\(hyphenate)|\(boldText)|\(publisherStyles)|\(Int(width))x\(Int(height))|\(twoPagesOnWideScreens)"
    }

    static var saved: ReaderSettings {
        get {
            guard let d = UserDefaults.standard.data(forKey: "readerSettings"), let s = try? JSONDecoder().decode(ReaderSettings.self, from: d) else { return ReaderSettings() }
            return s
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "readerSettings") }
    }
}

extension ReaderSettings {
    init(from decoder: Decoder) throws {
        // Forgiving decoding, so adding settings later never resets everything.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ReaderSettings()
        fontID = (try? c.decode(String.self, forKey: .fontID)) ?? d.fontID
        fontSize = (try? c.decode(Double.self, forKey: .fontSize)) ?? d.fontSize
        lineSpacing = (try? c.decode(Double.self, forKey: .lineSpacing)) ?? d.lineSpacing
        margin = (try? c.decode(Double.self, forKey: .margin)) ?? d.margin
        justify = (try? c.decode(Bool.self, forKey: .justify)) ?? d.justify
        hyphenate = (try? c.decode(Bool.self, forKey: .hyphenate)) ?? d.hyphenate
        boldText = (try? c.decode(Bool.self, forKey: .boldText)) ?? d.boldText
        publisherStyles = (try? c.decode(Bool.self, forKey: .publisherStyles)) ?? d.publisherStyles
        themeID = (try? c.decode(String.self, forKey: .themeID)) ?? d.themeID
        autoNight = (try? c.decode(Bool.self, forKey: .autoNight)) ?? d.autoNight
        nightThemeID = (try? c.decode(String.self, forKey: .nightThemeID)) ?? d.nightThemeID
        warmth = (try? c.decode(Double.self, forKey: .warmth)) ?? d.warmth
        dim = (try? c.decode(Double.self, forKey: .dim)) ?? d.dim
        pageTurn = (try? c.decode(PageTurn.self, forKey: .pageTurn)) ?? d.pageTurn
        twoPagesOnWideScreens = (try? c.decode(Bool.self, forKey: .twoPagesOnWideScreens)) ?? d.twoPagesOnWideScreens
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        if version < 2 {
            // Build 1 justified text and used 19 pt by default; move untouched settings to the new defaults.
            if justify { justify = d.justify }
            if fontSize == 19 { fontSize = d.fontSize }
        }
        if version < 3 {
            // Ragged-right text looked off-centre on a phone; justified with hyphenation is the new default.
            justify = true
            hyphenate = true
        }
        version = d.version
    }
}
