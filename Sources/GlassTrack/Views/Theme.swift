import SwiftUI

enum Theme {
    static let accent = Color(red: 1, green: 0.62, blue: 0.24)
    static let good = Color(red: 0.55, green: 0.95, blue: 0.5)

    /// Colour of a reprojection error in pixels.
    static func error(_ px: Double) -> Color { px < 0.6 ? good : px < 1.1 ? .yellow : .orange }

    static let backdrop = RadialGradient(colors: [Color(red: 0.17, green: 0.19, blue: 0.23), Color(red: 0.055, green: 0.06, blue: 0.075)],
                                         center: .init(x: 0.5, y: 0.35), startRadius: 40, endRadius: 900)
}

extension View {
    /// The floating glass panels at the sides of the window.
    func glassPanel(width: CGFloat) -> some View {
        frame(width: width).frame(maxHeight: .infinity, alignment: .top)
            .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
    }

    func glassCard(_ radius: CGFloat = 22) -> some View { glassEffect(.regular, in: .rect(cornerRadius: radius, style: .continuous)) }

    /// Fill for the selected row in a list on glass.
    func rowHighlight(_ on: Bool) -> some View {
        background(on ? .white.opacity(0.14) : .clear, in: .rect(cornerRadius: 12, style: .continuous)).contentShape(.rect)
    }
}

/// The one main action. Filled rather than tinted glass, so it stays readable when the window is inactive.
struct PrimaryButtonStyle: ButtonStyle {
    var fill = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).foregroundStyle(.black).lineLimit(1)
            .padding(.horizontal, 22).frame(height: 38).frame(maxWidth: fill ? .infinity : nil)
            .background(Theme.accent.opacity(configuration.isPressed ? 0.75 : 1), in: .capsule)
            .contentShape(.capsule).opacity(enabled ? 1 : 0.4)
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
    static var primaryCompact: PrimaryButtonStyle { PrimaryButtonStyle(fill: false) }
}

struct PrimaryButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View { Button(title, action: action).buttonStyle(.primary) }
}

/// A quiet full-width button for use on glass, where a second glass layer would look muddy.
struct QuietButtonStyle: ButtonStyle {
    var fill = true
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.medium).lineLimit(1)
            .padding(.horizontal, 14).frame(height: 30).frame(maxWidth: fill ? .infinity : nil)
            .background(.white.opacity(configuration.isPressed ? 0.22 : 0.11), in: .capsule)
            .contentShape(.capsule).opacity(enabled ? 1 : 0.4)
    }
}

extension ButtonStyle where Self == QuietButtonStyle {
    static var quiet: QuietButtonStyle { QuietButtonStyle() }
    static var quietCompact: QuietButtonStyle { QuietButtonStyle(fill: false) }
}

/// Round progress indicator; pass a negative `progress` for an indeterminate spinning arc.
struct ProgressRing: View {
    var progress: Double
    var lineWidth: CGFloat = 3
    var tint: Color = Theme.accent

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.14), lineWidth: lineWidth)
            if progress < 0 {
                TimelineView(.animation) { ctx in
                    let angle = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.1) / 1.1 * 360
                    arc(0.28).rotationEffect(.degrees(angle - 90))
                }
            } else {
                arc(max(0.001, min(progress, 1))).rotationEffect(.degrees(-90)).animation(.smooth, value: progress)
            }
        }
    }

    private func arc(_ to: Double) -> some View {
        Circle().trim(from: 0, to: to).stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
    }
}

struct Thumb: View {
    var image: NSImage?
    var symbol = "film"
    var body: some View {
        Color.white.opacity(0.08)
            .overlay {
                if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                else { Image(systemName: symbol).foregroundStyle(.secondary) }
            }
            .frame(width: 52, height: 32).clipShape(.rect(cornerRadius: 7, style: .continuous))
    }
}

/// An empty toolbar gives the window a tall title bar, so the window buttons sit inside the glass.
struct TallTitlebar: ViewModifier {
    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .navigation) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
                    .sharedBackgroundVisibility(.hidden)
            }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}
