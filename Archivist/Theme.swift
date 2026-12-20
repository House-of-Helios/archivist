import AppKit
import SwiftUI

enum Palette {
    private static func pair(_ dark: UInt32, _ light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                           blue: CGFloat(v & 0xff) / 255, alpha: 1)
        })
    }

    static let ground = pair(0x1f1b15, 0xf2ebdd)
    static let raised = pair(0x2a251d, 0xe9e0cf)
    static let ink = pair(0xece3d1, 0x221d16)
    static let soft = pair(0x9d9484, 0x6b6253)
    static let rule = pair(0x3a3328, 0xd8ccb6)
    static let accent = pair(0x9b90c2, 0x9b90c2)
    static let onAccent = pair(0x1f1b2e, 0x1f1b2e)
    static let good = pair(0x8cc084, 0x3f7f3a)
    static let due = pair(0xe06a6c, 0xb8393c)
    static let warn = pair(0xd6a467, 0x93601d)
}

enum Typeface {
    static func title(_ size: CGFloat) -> Font { .custom("TeXGyreBonum-Bold", size: size) }
    static func number(_ size: CGFloat) -> Font { .custom("RobotoMono-Regular", size: size).monospacedDigit() }
    static func text(_ size: CGFloat = 14, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
}

struct Emoji: View {
    let name: String
    var size: CGFloat = 20
    var body: some View {
        Image(name).resizable().interpolation(.high).scaledToFit().frame(width: size, height: size)
    }
}

enum Nippon {
    static let colors: [(hex: String, name: String)] = [
        ("#90B44B", "Hiwamoegi"), ("#CB4042", "Akabeni"), ("#2EA9DF", "Tsuyukusa"), ("#FFB11B", "Yamabuki"),
        ("#77428D", "Edomurasaki"), ("#00896C", "Aotake"), ("#F05E1C", "Ohni"), ("#DB4D6D", "Nakabeni"),
        ("#005CAF", "Ruri"), ("#D19826", "Yamabukicha"), ("#268785", "Seiheki"), ("#9F353A", "Enji"),
        ("#1B813E", "Tokiwa"), ("#C1328E", "Botan"), ("#E98B2A", "Beniukon"), ("#33A6B8", "Asagi"),
        ("#947A6D", "Kurumi"), ("#006284", "Hanada"), ("#F6C555", "Kuchinashi"), ("#6A4C9C", "Kikyo"),
        ("#5DAC81", "Wakatake"), ("#C1693C", "Kaba"), ("#E83015", "Syojyohi"), ("#E16B8C", "Kohbai"),
    ]
    static let retiredA = ["#90B44B", "#E83015", "#D19826", "#7B90D2", "#5DAC81", "#986DB2", "#2EA9DF", "#C1693C",
                         "#E03C8A", "#3A8FB7", "#E98B2A", "#D0104C", "#DC9FB4", "#F596AA", "#B481BB", "#A5DEE4",
                         "#81C7D4", "#7DB9DE", "#A8D8B9", "#86C166", "#F7D94C", "#FFB11B", "#FB966E", "#E87A90"]
    static let retiredB = ["#90B44B", "#CB4042", "#2EA9DF", "#FFB11B", "#77428D", "#00896C", "#F05E1C", "#005CAF",
                      "#D19826", "#C1328E", "#1B813E", "#C1693C", "#6A4C9C", "#33A6B8", "#9F353A", "#5DAC81",
                      "#DB4D6D", "#006284", "#F6C555", "#947A6D", "#8B81C3", "#E83015", "#51A8DD", "#D05A6E"]
    static func current(_ hex: String) -> String {
        if colors.contains(where: { $0.hex == hex }) { return hex }
        if let i = retiredA.firstIndex(of: hex) ?? retiredB.firstIndex(of: hex) { return colors[i].hex }
        return hex
    }

    static func soft(_ hex: String, white: Double = 0.3) -> Color {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0x5DAC81
        func mix(_ c: UInt32) -> Double { Double(c & 0xff) / 255 * (1 - white) + white }
        return Color(red: mix(v >> 16), green: mix(v >> 8), blue: mix(v))
    }

    static func color(_ hex: String) -> Color {
        let v = UInt32(hex.dropFirst(), radix: 16) ?? 0x5DAC81
        return Color(red: Double((v >> 16) & 0xff) / 255, green: Double((v >> 8) & 0xff) / 255, blue: Double(v & 0xff) / 255)
    }
}

struct Badge: View {
    let icon: String
    let hex: String
    var size: CGFloat = 28
    var body: some View {
        Emoji(name: icon, size: size * 0.62)
            .frame(width: size, height: size)
            .background(Circle().fill(Nippon.soft(hex)))
    }
}
