import SwiftUI

// The Fuente look: Inter type and the fountain palette. Colors live in the
// asset catalog so each one can carry a dark-mode variant.
enum Brand {
    static let cyan = Color("BrandCyan")
    static let cobalt = Color("BrandCobalt")
    static let coral = Color("BrandCoral")
    static let navy = Color("BrandNavy")
    static let text = Color("BrandText")
    static let canvas = Color("BrandCanvas")

    // Inter scales with Dynamic Type by following the matching text style.
    static func bold(_ size: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        .custom("Inter-Bold", size: size, relativeTo: style)
    }

    static func medium(_ size: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        .custom("Inter-Medium", size: size, relativeTo: style)
    }
}

// A full-width rounded button in one of the brand colors.
struct BrandButtonStyle: ButtonStyle {
    var fill: Color = Brand.cobalt
    var foreground: Color = .white

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Brand.bold(17, relativeTo: .body))
            .frame(maxWidth: .infinity)
            .padding()
            .background(fill.opacity(configuration.isPressed ? 0.8 : 1))
            .foregroundStyle(foreground)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}
