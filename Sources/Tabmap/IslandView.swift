import Combine
import SwiftUI
import TabMapCore

/// The only browser chrome: a black capsule floating at the top centre of the page.
///   hidden   nothing to show; invisible and lets clicks through
///   loading  a small pill with the site and a progress ring while the page loads
///   full     back, forward, reload, the address field and the map buttons
struct Island: View {
    @EnvironmentObject private var store: BrowserStore
    /// Re-renders the island when the current page's loading state changes. A relay rather than
    /// switching between an observing and a non-observing view, so the address field keeps its
    /// identity (and its focus) when a blank tab turns into a page.
    @StateObject private var relay = PageRelay()
    /// A dock app in front takes over the island from the map's tab.
    @ObservedObject private var dock = AppDock.shared
    /// Key hints open the island to show the address bar's letter (KeyHints.swift).
    @ObservedObject private var hints = KeyHints.shared

    enum Mode { case hidden, loading, full }

    var body: some View {
        let page: IslandPage?
        if let front = dock.frontPage { page = front } else { page = store.activeWebTab }
        relay.follow(page)
        return ZStack(alignment: .top) {
            // While the history menu is open, a click anywhere else closes it, like a menu.
            if store.historyMenuShown {
                Color.clear
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onTapGesture { store.closeHistoryMenu() }
            }
            let current = mode(page)
            // Tucked away, a sliver stays at the top edge to show where the island is, except
            // under the search switch bar, whose chips it would sit on (the bar marks the top there).
            let tucked = current == .hidden && !store.overviewShown && !store.tabBarShown
                && SearchSwitchBar.match(store) == nil
            IslandBody(mode: current, page: page,
                       peek: tucked ? store.chromeApproach : 0,
                       sliver: tucked,
                       faded: current == .loading && store.pointerUnderIsland)
            CaptureToastView()
            RestoreNoticeView()
        }
        .background { PageTranslateHost() }
    }

    private func mode(_ page: IslandPage?) -> Mode {
        if store.overviewShown { return .hidden }
        if store.chromeExpanded { return .full }
        // With the tab bar on, loading shows in the tab instead (unless a dock app is in front).
        let loadingShowsInBar = store.tabBarShown && AppDock.shared.frontPage == nil
        return page?.isLoading == true && !loadingShowsInBar ? .loading : .hidden
    }
}

/// Forwards the current page's changes, so the island redraws when it loads.
@MainActor
final class PageRelay: ObservableObject {
    private weak var page: IslandPage?
    private var subscription: AnyCancellable?

    func follow(_ page: IslandPage?) {
        guard page !== self.page else { return }
        self.page = page
        subscription = page?.islandChanges.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

private struct IslandBody: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var reader = ReaderController.shared
    @ObservedObject private var pip = PictureInPicture.shared
    let mode: Island.Mode
    let page: IslandPage?
    /// 0 to 1: how far the hidden island peeks out as the pointer comes near (see `chromeApproach`).
    let peek: CGFloat
    /// Hidden, show the bottom edge of the pill at the top of the page instead of nothing.
    let sliver: Bool
    /// The pointer is over the loading pill: fade it and let clicks through to the page.
    let faded: Bool

    /// How much of the hidden pill shows below the top edge, from the idle sliver to a full peek.
    private var tuckedOffset: CGFloat {
        let scale: CGFloat = 0.8
        let visible: CGFloat = 3 + 11 * peek
        return visible - 7 - 28 * scale
    }

    private let fullWidth: CGFloat = 640
    private let fullHeight: CGFloat = 40

    var body: some View {
        let isFull = mode == .full
        ZStack {
            loadingContent
                .opacity(mode == .loading || mode == .hidden ? 1 : 0)
                .allowsHitTesting(false)
            fullContent
                .frame(width: fullWidth, height: fullHeight)
                .opacity(isFull ? 1 : 0)
                .allowsHitTesting(isFull)
        }
        .frame(width: isFull ? fullWidth : 210, height: isFull ? fullHeight : 28)
        .background(PrivateWindow.islandFill)
        .overlay(alignment: .bottomLeading) {
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: fullWidth * CGFloat(page?.progress ?? 0), height: 2)
                .opacity(isFull && page?.isLoading == true ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: page?.progress)
        }
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture {
            if mode == .loading { store.focusAddress() }
        }
        .shadow(color: .black.opacity(mode == .hidden ? 0.15 : 0.3), radius: mode == .hidden ? 3 : 12, y: mode == .hidden ? 1 : 4)
        .foregroundColor(.white)
        // Hidden, it waits tucked up under the top edge, and slides partway out as the pointer nears.
        // It never comes further than 14 points down, so it does not cover the page while peeking.
        .scaleEffect(mode == .hidden ? (sliver ? 0.8 : 0.5) : 1, anchor: .top)
        .offset(y: mode == .hidden ? (sliver ? tuckedOffset : -18) : 0)
        .opacity(mode == .hidden ? (sliver ? 0.55 + 0.45 * peek : 0) : faded ? 0.15 : 1)
        .allowsHitTesting(mode != .hidden && !faded)
        .animation(.easeOut(duration: 0.15), value: faded)
        .animation(.spring(response: 0.36, dampingFraction: 0.76), value: mode)
        .animation(.spring(response: 0.22, dampingFraction: 0.9), value: peek)
        .onChange(of: mode) { newMode in
            if newMode == .full { pip.refreshFront() }
        }
        .environment(\.colorScheme, .dark)
        .padding(.top, 7)
        // Matches for what is being typed drop down under the address field.
        .overlay(alignment: .top) {
            if isFull && store.addressEditing && !store.historyMenuShown {
                AddressSuggestionList(width: fullWidth)
                    .offset(y: 7 + fullHeight + 5)
            }
        }
        // The branching history drops down from the back button, its caret under the arrow.
        .overlay(alignment: .topLeading) {
            // With the tab bar on, it drops from the bar's back button instead (see TabBarHistoryDrop).
            if store.historyMenuShown && isFull && !store.tabBarShown {
                HistoryMenu(caretX: backButtonCenter)
                    .offset(y: 7 + fullHeight + 3)
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.5, anchor: UnitPoint(x: backButtonCenter / HistoryMenu.panelWidth, y: 0))
                            .combined(with: .opacity),
                        removal: .scale(scale: 0.85, anchor: UnitPoint(x: backButtonCenter / HistoryMenu.panelWidth, y: 0))
                            .combined(with: .opacity)))
            }
        }
    }

    /// Distance from the island's leading edge to the middle of the back arrow.
    private let backButtonCenter: CGFloat = 21

    private var loadingContent: some View {
        HStack(spacing: 7) {
            FaviconView(url: store.frontURL, size: 14)
            Text(host)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            ProgressRing(progress: page?.progress ?? 0)
                .frame(width: 12, height: 12)
                .opacity(page?.isLoading == true ? 1 : 0)
        }
        .padding(.horizontal, 10)
        .frame(width: 210, height: 28)
    }

    private var fullContent: some View {
        HStack(spacing: 12) {
            Button {
                store.closeHistoryMenu()
                store.goBack()
            } label: {
                // Turns to point down at the history while it is open.
                Image(systemName: "chevron.left")
                    .rotationEffect(.degrees(store.historyMenuShown && !store.tabBarShown ? -90 : 0))
                    .animation(.spring(response: 0.34, dampingFraction: 0.62), value: store.historyMenuShown)
            }
            .disabled(page?.canGoBack != true && !store.historyMenuShown)
            .overlay(SecondaryClickCatcher { store.toggleHistoryMenu() })
            .help("Back · right-click for history")
            .keyHintSpot("back")
            Button { store.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(page?.canGoForward != true)
                .help("Forward")
                .keyHintSpot("forward")
            if page?.isLoading == true {
                Button { store.stopLoading() } label: { Image(systemName: "xmark") }
                    .help("Stop")
                    .keyHintSpot("reload")
            } else {
                Button { store.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(page == nil)
                    .help("Reload")
                    .keyHintSpot("reload")
            }

            BlockingShield(url: store.frontURL)
            SiteSettingsButton(webView: store.frontWebView, url: store.frontURL)
                .keyHintSpot("site")

            NativeTextField(
                text: $store.addressText,
                placeholder: "Search or enter address",
                fontSize: 13,
                textColor: .white,
                placeholderColor: NSColor.white.withAlphaComponent(0.45),
                focusToken: store.addressFocusRequest,
                onSubmit: { if !AddressSuggestions.shared.submitSelected() { store.submitAddress() } },
                onCancel: { store.cancelAddress() },
                onFocusChange: { focused in
                    // Not during the view update that may have caused it.
                    Task { @MainActor in store.addressEditing = focused }
                },
                complete: { VisitStore.shared.completion(for: $0) },
                onTyped: { AddressSuggestions.shared.typed($0) },
                onMove: { AddressSuggestions.shared.move($0) })
                .frame(height: 26)
                .padding(.horizontal, 10)
                .background(Capsule().fill(Color.white.opacity(0.1)))
                .keyHintSpot("address")

            if reader.canShow {
                Button { reader.toggle() } label: {
                    Image(systemName: reader.isShown ? "doc.plaintext.fill" : "doc.plaintext")
                }
                .help(reader.isShown ? "Hide Reader (⇧⌘R)" : "Show Reader (⇧⌘R)")
                .keyHintSpot("reader")
            }
            TranslateIslandButton()
            if pip.frontHasVideo {
                Button { pip.toggleFront() } label: { Image(systemName: "pip.enter") }
                    .help("Picture in Picture (⌥⌘P)")
                    .keyHintSpot("pip")
            }
            NightIslandButton(url: store.frontURL)
            ExtensionIslandButtons()
            ProfileBadge()
            Button { store.sidebarShown.toggle() } label: {
                Image(systemName: store.sidebarShown ? "sidebar.left" : "sidebar.leading")
            }
            .help(store.sidebarShown ? "Unpin the map sidebar (⇧⌘S)" : "Pin the map sidebar open (⇧⌘S)")
            .keyHintSpot("sidebar")
            Button { store.toggleOverview() } label: { Image(systemName: "square.grid.3x2") }
                .help("Show the tab map (⌘E)")
                .keyHintSpot("map")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 13, weight: .medium))
        .padding(.horizontal, 14)
    }

    private var host: String {
        guard var host = store.frontURL?.host else { return "Loading" }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

private struct ProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0.05, progress))
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.2), value: progress)
        }
    }
}
