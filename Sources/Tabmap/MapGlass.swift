import SwiftUI
import TabMapCore

// Liquid Glass for the tab map's floating controls: the overview's search bar, the sticky
// time-group pill, the sidebar panel and the row buttons. On macOS 26, built with the macOS 26
// SDK (Swift 6.2 or later), these use the system glass. Otherwise they fall back to a blurred
// material with a thin light edge, which looks close enough and keeps older builds working.

extension View {
    /// Draws this view on glass in `shape`. `interactive` glass reacts to the pointer.
    @ViewBuilder
    /// `lifted` adds a soft drop shadow in the fallback look (the system glass draws its own).
    /// `clear` uses the more transparent glass variant, which lets more of what's behind show.
    func mapGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, lifted: Bool = true,
                                      clear: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let glass: Glass = clear ? .clear : .regular
            self.glassEffect(interactive ? glass.interactive() : glass, in: shape)
        } else {
            materialGlass(shape, lifted: lifted)
        }
        #else
        materialGlass(shape, lifted: lifted)
        #endif
    }

    private func materialGlass<S: InsettableShape>(_ shape: S, lifted: Bool) -> some View {
        background(shape.fill(.thinMaterial))
            .overlay(shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 1))
            .shadow(color: .black.opacity(lifted ? 0.3 : 0), radius: 8, y: 2)
    }
}

// MARK: Sticky time-group pill

/// Where each time group's label sits in the map's scroll view.
struct BandLabelTop: Equatable {
    let label: String
    let minY: CGFloat
}

struct BandLabelTops: PreferenceKey {
    static var defaultValue: [BandLabelTop] = []
    static func reduce(value: inout [BandLabelTop], nextValue: () -> [BandLabelTop]) {
        value.append(contentsOf: nextValue())
    }
}

enum MapGlass {
    /// The coordinate space of the scroll view a map of this style lives in.
    static func space(_ style: MapStyle) -> String { style == .cards ? "map-scroll-cards" : "map-scroll-chips" }
}

extension View {
    /// Reports this time-group label's position, so the sticky pill knows which group is on top.
    func reportsBandLabel(_ label: String, style: MapStyle) -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: BandLabelTops.self,
                                   value: [BandLabelTop(label: label, minY: g.frame(in: .named(MapGlass.space(style))).minY)])
        })
    }

    /// Put on the map's vertical scroll view. Once a time group's own label has scrolled up under
    /// `topInset`, a small glass pill with that group's name stays pinned there until the next
    /// group's label takes its place.
    func stickyBandPill(style: MapStyle, topInset: CGFloat) -> some View {
        modifier(StickyBandPill(style: style, topInset: topInset))
    }
}

private struct StickyBandPill: ViewModifier {
    let style: MapStyle
    let topInset: CGFloat
    @State private var current: String?

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: MapGlass.space(style))
            .onPreferenceChange(BandLabelTops.self) { tops in
                // The last group whose label has gone above the line is the one being read.
                let gone = tops.filter { $0.minY < topInset }.max { $0.minY < $1.minY }
                if gone?.label != current {
                    withAnimation(.easeOut(duration: 0.15)) { current = gone?.label }
                }
            }
            .overlay(alignment: .top) {
                if let current {
                    Text(current.uppercased())
                        .font(.system(size: style == .cards ? 10 : 9, weight: .semibold))
                        .tracking(0.9)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, style == .cards ? 12 : 9)
                        .padding(.vertical, style == .cards ? 5 : 4)
                        .mapGlass(in: Capsule())
                        .padding(.top, topInset + (style == .cards ? 8 : 6))
                        .allowsHitTesting(false)
                        .transition(.opacity)
                        .id(current)
                }
            }
    }
}

// MARK: See-through backdrop

/// The map's background: whatever is behind the window (desktop, other apps) shows through,
/// heavily blurred and darkened, so the map no longer sits on a flat sheet of colour.
struct MapBackdrop: View {
    /// How dark the wash over the blur is; higher keeps more of the black look.
    var darkness: Double = 0.14

    var body: some View {
        ZStack {
            BehindWindowBlur()
            Color.black.opacity(darkness)
            // Fine grain, so the blur reads as frosted glass and soft gradients don't band.
            TextureFill(texture: .grain, opacity: 0.09)
        }
        .allowsHitTesting(false)
    }
}

private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .active // keep the blur when the window isn't key
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// MARK: Merging glass

/// Glass shapes inside this melt together when they are close, and pull apart or merge
/// as they move (macOS 26). Elsewhere it simply lays its content out.
struct MapGlassGroup<Content: View>: View {
    var spacing: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// A round glass button face, for buttons inside a `MapGlassGroup`. It pops under the pointer.
    func mapGlassBubble(_ size: CGFloat) -> some View {
        modifier(GlassBubble(size: size))
    }
}

private struct GlassBubble: ViewModifier {
    let size: CGFloat
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .foregroundColor(hovered ? .primary : nil)
            .frame(width: size, height: size)
            .contentShape(Circle())
            .mapGlass(in: Circle(), interactive: true, lifted: false)
            .scaleEffect(hovered ? 1.18 : 1)
            .shadow(color: .black.opacity(hovered ? 0.35 : 0), radius: 5, y: 2)
            .onHover { hovered = $0 }
            .animation(.spring(response: 0.25, dampingFraction: 0.55), value: hovered)
    }
}

/// The row whose buttons stay out because one of their popovers is open.
@MainActor
final class RowHoverHold: ObservableObject {
    static let shared = RowHoverHold()
    @Published var trail: TrailID?
}
