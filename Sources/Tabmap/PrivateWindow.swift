import AppKit
import SwiftUI
import WebKit
import TabMapCore

// Private windows (⌘⇧N).
//
// A private window is its own Tabmap process, launched with `--private`, the same way profiles are.
// Every store in the app keeps reading its files from `ProfileContext.current.dataDirectory`, which for
// a private window is a scratch folder in the temporary directory, deleted when the window quits (and
// swept on the next launch if it crashed). Website data is `WKWebsiteDataStore.nonPersistent()`, kept in
// memory only, and Tabmap's own network cache is memory only. So nothing the window saw outlives it:
// no map, history, visits, cookies, cache, downloads list or thumbnails.
//
// Hooks in other files: ProfileContext (scratch folder, title), ProfileSwitcher (data store, Dock badge,
// launchInstance), AppDelegate (prepare, start, discard), TabmapApp File menu, Shortcuts
// (.newPrivateWindow), IslandView fill, ProfileBadge, ContentView frame, PageWebView link menu,
// FaviconStore cookies, AIPanel saved chats.
enum PrivateWindow {
    static var isPrivate: Bool { ProfileContext.current.isPrivate }

    /// Opens a new private window, starting on `url` if given (otherwise on an empty address field).
    @MainActor
    static func open(_ url: URL? = nil) {
        ProfileSwitcher.launchInstance(arguments: ProfileLaunch.privateArguments(opening: url),
                                       name: "a private window")
    }

    // MARK: Scratch folder

    private static let prefix = "Tabmap-Private-"

    private static var scratchRoot: URL { FileManager.default.temporaryDirectory }

    /// A fresh folder for this private window's files.
    static func makeScratchDirectory() -> URL {
        scratchRoot.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    }

    /// Deletes folders of private windows that are no longer running (a crash, or a forced quit).
    /// A running window holds the lock in its folder, so it is left alone.
    static func sweepLeftovers(except current: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: scratchRoot, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix(prefix)
            && entry.standardizedFileURL != current.standardizedFileURL {
            if ProfileFile.runningProcess(for: entry) == nil {
                try? fm.removeItem(at: entry)
            }
        }
    }

    // MARK: Process life

    /// Before anything loads: Tabmap's own requests (site icons) cache in memory only.
    static func prepareProcess() {
        guard isPrivate else { return }
        URLCache.shared = URLCache(memoryCapacity: 16 << 20, diskCapacity: 0, directory: nil)
    }

    /// Once the window is up: open the page it was asked for, or put the cursor in the address field.
    @MainActor
    static func start() {
        guard isPrivate else { return }
        let store = BrowserStore.shared
        if let url = ProfileLaunch.requestedURL(in: CommandLine.arguments) {
            store.open(url, allowDuplicate: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { store.focusAddress() }
        }
    }

    /// On quit: forget everything this window kept.
    @MainActor
    static func discard() {
        guard isPrivate else { return }
        let directory = ProfileContext.current.dataDirectory
        // Only ever a folder this code made, in the temporary directory.
        guard directory.lastPathComponent.hasPrefix(prefix) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Looks

    /// The island's fill: a deep violet instead of black, so a private window is clear at a glance.
    static var islandFill: Color {
        isPrivate ? Color(red: 0.20, green: 0.12, blue: 0.36) : .black
    }

    static let tint = Color(red: 0.52, green: 0.38, blue: 0.95)

    // MARK: Link menu

    /// Adds "Open Link in Private Window" under WebKit's own "Open Link in New Window".
    @MainActor
    static func addLinkItem(to menu: NSMenu, in view: PageWebView) {
        guard let index = menu.items.firstIndex(where: {
            $0.identifier?.rawValue == "WKMenuItemIdentifierOpenLinkInNewWindow" || $0.title.hasPrefix("Open Link in New Window")
        }) else { return }
        let item = NSMenuItem(title: "Open Link in Private Window", action: #selector(LinkTarget.open(_:)), keyEquivalent: "")
        item.target = LinkTarget.shared
        item.representedObject = view
        menu.insertItem(item, at: index + 1)
    }

    @MainActor
    private final class LinkTarget: NSObject {
        static let shared = LinkTarget()

        @objc func open(_ sender: NSMenuItem) {
            guard let view = sender.representedObject as? PageWebView else { return }
            view.evaluateJavaScript("window.__tabmapContext || null", in: nil, in: PageWebView.world) { result in
                let context = (try? result.get()) as? [String: Any]
                guard let address = context?["link"] as? String, let url = URL(string: address) else {
                    NSSound.beep()
                    return
                }
                PrivateWindow.open(url)
            }
        }
    }
}

/// The badge at the right end of a private window's island, in place of the profile dot.
struct PrivateBadge: View {
    var body: some View {
        Menu {
            Button("New Private Window") { PrivateWindow.open() }
                .shortcut(.newPrivateWindow)
            Divider()
            ProfileMenuItems()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "eyeglasses")
                    .font(.system(size: 11, weight: .semibold))
                Text("Private")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(PrivateWindow.tint.opacity(0.45)))
            .foregroundColor(.white)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Private window: nothing you do here is saved. Closing it forgets the pages, history and sign-ins.")
    }
}

/// A thin violet edge around a private window, so it stays recognisable when the island is tucked away
/// and the map is open.
struct PrivateWindowFrame: View {
    var body: some View {
        if PrivateWindow.isPrivate {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(PrivateWindow.tint.opacity(0.85), lineWidth: 2)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}
