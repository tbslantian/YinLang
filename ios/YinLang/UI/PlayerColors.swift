import SwiftUI
import UIKit

enum PlayerColors {
    static func ink(_ name: String, dark: Bool) -> Color {
        switch name {
        case "blue": return Color(rgb: dark ? 0xe8f1ff : 0x1c2b40)
        case "green": return Color(rgb: dark ? 0xedf8ef : 0x1d3024)
        case "transparent", "white": return Color(rgb: dark ? 0xf8fafc : 0x30343a)
        default: return Color(rgb: dark ? 0xfffbff : 0x291e24)
        }
    }
    static func muted(_ name: String, dark: Bool, glow: Bool) -> Color {
        switch name {
        case "blue": return Color(rgb: dark ? 0xc3d5ed : 0x40556e)
        case "green": return Color(rgb: dark ? 0xc4decb : 0x405c49)
        case "transparent", "white": return Color(rgb: dark ? 0xcbd3dc : 0x52606a)
        default: return Color(rgb: glow ? 0x42313d : dark ? 0xece4ef : 0x624f55)
        }
    }
    static func accent(_ name: String, dark: Bool) -> Color {
        switch name {
        case "blue": return Color(rgb: dark ? 0xaac7ec : 0x405f85)
        case "green": return Color(rgb: dark ? 0x9bd5b4 : 0x35694b)
        // Neutral accents keep light-background transport glyphs readable.
        case "transparent": return Color(rgb: dark ? 0xe7edf3 : 0x46505b).opacity(0.86)
        case "white": return Color(rgb: dark ? 0xffffff : 0x53565d)
        default: return Color(rgb: dark ? 0xffcedd : 0x9a3e54)
        }
    }
    static func background(_ name: String, dark: Bool) -> Color {
        switch name {
        case "blue": return Color(rgb: dark ? 0x152232 : 0xe6edf4)
        case "green": return Color(rgb: dark ? 0x17281e : 0xe7f0e8)
        case "transparent": return Color(rgb: dark ? 0x1b2129 : 0xe7ecf1)
        case "white": return Color(rgb: dark ? 0x1c1e22 : 0xf7f8fa)
        default: return Color(rgb: dark ? 0x211820 : 0xf0e6e1)
        }
    }
    static func waveColors(_ name: String, night: Bool, lightInk: Bool) -> [UIColor] {
        let bright = night || lightInk
        let colors: [UInt32]
        switch name {
        case "blue": colors = bright ? [0x426688,0x88c5ec,0xd8f1ff,0x91bfea,0x426688] : [0x4c6b95,0x5b81ae,0x719fc4,0x6c97bd,0x6c97bd]
        case "green": colors = bright ? [0x3d765c,0x86d7b5,0xe1ffed,0x9cddbb,0x3d765c] : [0x456f59,0x56836a,0x74a383,0x85ae8c,0x85ae8c]
        case "transparent": colors = bright ? [0x7b8997,0xb9c5d1,0xe9f0f7,0xbdcbd7,0x7b8997] : [0x6a7682,0x73818e,0x7f8d9a,0x7d8b97,0x7d8b97]
        case "white": colors = bright ? [0x87919b,0xd6dce1,0xffffff,0xdce2e8,0x87919b] : [0x66717b,0x7b858e,0xa2aab2,0x8f99a2,0x8f99a2]
        default: colors = bright ? [0x6678c9,0xa6aaff,0xeee7ff,0xaabaff,0x6678c9] : [0x944874,0x944874,0x995473,0xb87764,0xb87764]
        }
        let alpha: [CGFloat] = night ? [71, 148, 184, 148, 71] : [112, 208, 245, 220, 118]
        let translucency: CGFloat = name == "transparent" ? (night ? 0.72 : 0.88) : 1
        return zip(colors, alpha).map { rgb, opacity in
            if bright { return UIColor(rgb: rgb).withAlphaComponent(opacity / 255 * translucency) }
            let red = (rgb >> 16) * 82 / 100
            let green = ((rgb >> 8) & 0xff) * 72 / 100
            let blue = (rgb & 0xff) * 80 / 100
            return UIColor(rgb: (red << 16) | (green << 8) | blue).withAlphaComponent(opacity / 255 * translucency)
        }
    }
}
