import SwiftUI

/// The glass gradients follow the Android panel, transport, rim and label faces.
struct PlayerGlassSurface: View {
    enum Face: Equatable { case panel, floating, button, coverEdge, capsule }

    let dark: Bool
    var radius: CGFloat = 28
    var face: Face = .panel
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
    private var edge: [UInt32] {
        if face == .button || face == .coverEdge { return [0xe8ffffff, 0x31ffffff, 0xc9ffffff] }
        return dark ? [0x97ffffff, 0x25ffffff, 0x65ffffff] : [0xdbffffff, 0x42ffffff, 0xa0ffffff]
    }
    private var fill: [UInt32] {
        switch face {
        case .panel: return dark ? [0x501e1419, 0x47170c10, 0x56281317] : [0x15ffffff, 0x06ffffff, 0x0affffff]
        case .floating: return dark ? [0x65241a1f, 0x53170c10, 0x64291219] : [0x1cffffff, 0x08ffffff, 0x10ffffff]
        case .button: return dark ? [0xba655459, 0xaf34242b, 0xb5181017, 0xb04f3944] : [0xabaaa09f, 0xab776469, 0xa64b3942, 0x9b8e7d83]
        case .capsule: return dark ? [0x34ffffff, 0x16ffffff] : [0x57ffffff, 0x3affffff]
        case .coverEdge: return [0, 0]
        }
    }
    private var stroke: CGFloat {
        switch face { case .button: return 1.2; case .coverEdge: return 1.5; default: return 0.9 }
    }
    var body: some View {
        let colors = fill
        let locations: [CGFloat] = face == .button ? [0, 0.43, 0.48, 1] : colors.indices.map { CGFloat($0) / CGFloat(colors.count - 1) }
        shape.fill(reduceTransparency && face != .coverEdge ? Color(rgb: face == .button ? 0x58454e : dark ? 0x211719 : 0xf8f5f1) : .clear)
            .overlay {
                shape.fill(LinearGradient(stops: zip(colors, locations).map {
                    .init(color: glassColor($0.0), location: $0.1)
                }, startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: edge.map(glassColor), startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: stroke)
            }
            .overlay {
                if face != .capsule {
                    shape.inset(by: 1.4 + stroke / 2)
                        .strokeBorder(glassColor(face == .button ? 0x480e0709 : dark ? 0x23ffffff : 0x38ffffff), lineWidth: 0.55)
                }
            }
            .shadow(color: .black.opacity(shadowOpacity), radius: face == .button ? 7 : 13, x: 0, y: face == .button ? 4 : 7)
            .allowsHitTesting(false)
    }
    private var shadowOpacity: Double {
        if face == .coverEdge || face == .capsule { return 0 }
        return dark ? 0.27 : 0.14
    }
    private func glassColor(_ argb: UInt32) -> Color {
        Color(rgb: argb & 0x00ffffff).opacity(Double(argb >> 24) / 255)
    }
}

struct PlayerGlassButtonStyle: ButtonStyle {
    let dark: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.88 : 1))
            .background { PlayerGlassSurface(dark: dark, radius: 100, face: .button) }
            .contentShape(.interaction, Circle())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct LensGlassPanel: View {
    let dark: Bool
    let compact: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 21 : 29, style: .continuous)
        let base = Color(rgb: dark ? 0x2b2022 : 0xf8f5f1)
        let tint: [Color] = dark ? [Color(rgb: 0x463a3d).opacity(0.83), base.opacity(0.78), Color(rgb: 0x211719).opacity(0.83)] :
            [.white.opacity(0.16), .white.opacity(0.04), Color(rgb: 0x170e0b).opacity(0.09)]
        shape.fill(reduceTransparency ? base : .clear)
            .overlay {
                shape.fill(LinearGradient(colors: tint, startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0.22), .white.opacity(0.51)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            }
            .shadow(color: .black.opacity(dark ? 0.29 : 0.12), radius: 12, x: 0, y: 7)
            .allowsHitTesting(false)
    }
}

struct LensGlassButtonStyle: ButtonStyle {
    let dark: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let glyph: [Color] = dark ? [.white, Color(rgb: 0xe4c7c2)] : [Color(rgb: 0x605452), Color(rgb: 0x281f20)]
        configuration.label
            .foregroundStyle(LinearGradient(colors: glyph, startPoint: .top, endPoint: .bottom))
            .shadow(color: (dark ? Color.black : .white).opacity(0.60), radius: 0.7, x: 0, y: 1)
            .background { lens }
            .contentShape(.interaction, Circle())
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isPressed)
    }

    private var lens: some View {
        let center = Color(rgb: dark ? 0x49151a : 0xfff7ee)
        let base = Color(rgb: dark ? 0x23080c : 0xc7b2ac)
        return GeometryReader { geometry in
            let edge = min(geometry.size.width, geometry.size.height)
            Circle().fill(reduceTransparency ? base : .clear)
                .overlay {
                    Circle().fill(RadialGradient(colors: [center.opacity(dark ? 0.47 : 0.36), base.opacity(dark ? 0.91 : 0.68)],
                                                 center: UnitPoint(x: 0.62, y: 0.56), startRadius: edge * 0.04, endRadius: edge * 0.59))
                }
                .overlay {
                    Ellipse().fill(LinearGradient(colors: [.white.opacity(dark ? 0.35 : 0.92), .white.opacity(dark ? 0.06 : 0.17)],
                                                  startPoint: .top, endPoint: .bottom))
                        .frame(width: edge * 0.88, height: edge * 0.57)
                        .rotationEffect(.degrees(-25)).position(x: edge * 0.37, y: edge * 0.32)
                }
                .clipShape(Circle())
                .overlay {
                    Circle().strokeBorder(LinearGradient(stops: [
                        .init(color: .white.opacity(0.94), location: 0),
                        .init(color: .white.opacity(dark ? 0.18 : 0.38), location: 0.51),
                        .init(color: .white.opacity(0.83), location: 1)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.4)
                }
                .overlay {
                    Circle().inset(by: 2).strokeBorder((dark ? Color.black : .white).opacity(dark ? 0.32 : 0.41), lineWidth: 0.7)
                }
        }.shadow(color: .black.opacity(dark ? 0.38 : 0.22), radius: 7, x: 0, y: 5)
            .allowsHitTesting(false)
    }
}
