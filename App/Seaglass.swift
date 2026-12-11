import SwiftUI
import UIKit

enum Seaglass {
    static let uiAccent = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.90, green: 0.79, blue: 0.60, alpha: 1)
            : UIColor(red: 0.03, green: 0.40, blue: 0.38, alpha: 1)
    }
    static let accent = Color(uiColor: uiAccent)

    static let canvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.10, alpha: 1)
            : UIColor(red: 0.90, green: 0.96, blue: 0.95, alpha: 1)
    })

    static let panel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : .white
    })
}

private struct SeaglassSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content
            .background(reduceTransparency ? AnyShapeStyle(Seaglass.panel) : AnyShapeStyle(.regularMaterial), in: shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false) }
    }
}

extension View {
    func seaglassSurface() -> some View { modifier(SeaglassSurface()) }
}

// One motion style for the whole app. With Reduce Motion on, things fade instead of moving or bouncing.
enum Motion {
    static func spring(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.38, dampingFraction: 0.86)
    }
    /// A springy move that overshoots a little and settles, for switching tabs and pane layouts.
    static func bouncy(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.68)
    }
    static func quick(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.25)
    }
    // Bars and rows that come and go: slide in from an edge, or only fade with Reduce Motion.
    static func bar(_ reduceMotion: Bool, edge: Edge = .bottom) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
}
