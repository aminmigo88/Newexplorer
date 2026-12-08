import SwiftUI
import UIKit

enum Seaglass {
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.90, green: 0.79, blue: 0.60, alpha: 1)
            : UIColor(red: 0.03, green: 0.40, blue: 0.38, alpha: 1)
    })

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
