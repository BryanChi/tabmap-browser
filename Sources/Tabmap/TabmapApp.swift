import AppKit
import SwiftUI
import TabMapCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Links from other apps. Installed this early so a link that launches Tabmap is not lost.
        ExternalLinks.shared.install()
        PrivateWindow.prepareProcess()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched with `swift run`, where there is no app bundle to say this is a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        ProfileSwitcher.shared.didLaunch()
        PrivateWindow.start()
        Handoff.shared.start()
        CloudSync.shared.start()
        // The local server Claude connects to, when "Let Claude control Tabmap" is on.
        AgentControl.shared.startIfEnabled()
    }

    /// Handoff from another device: a page from Safari on your iPhone or another Mac.
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        userActivityType == NSUserActivityTypeBrowsingWeb
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        Handoff.shared.receive(userActivity)
    }

    /// Right-click on the Dock icon: jump to any profile.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        ProfileSwitcher.shared.dockMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        BrowserStore.shared.persistEverything()
        DownloadStore.shared.saveNow()
        BookmarkStore.shared.saveNow()
        SessionKeeper.shared.cleanExit()
        PrivateWindow.discard()  // last: a private window forgets everything it just saved
    }

    /// Web pages (.html files opened with Tabmap, or links) open as pages, remembering the app that sent them.
    /// Any other file dropped on the Dock icon: go to the page it was downloaded from.
    func application(_ application: NSApplication, open urls: [URL]) {
        let pageExtensions: Set<String> = ["html", "htm", "xhtml", "shtml"]
        let pages = urls.filter { !$0.isFileURL || pageExtensions.contains($0.pathExtension.lowercased()) }
        if !pages.isEmpty { ExternalLinks.shared.openFiles(pages) }
        for url in urls where url.isFileURL && !pageExtensions.contains(url.pathExtension.lowercased()) {
            DownloadStore.shared.goToSource(ofFile: url)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
@MainActor
struct TabmapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var store = BrowserStore.shared
    @ObservedObject private var dock = AppDock.shared
    @ObservedObject private var blocker = ContentBlocker.shared
    @ObservedObject private var reader = ReaderController.shared
    @ObservedObject private var darkPages = DarkPages.shared
    @ObservedObject private var blueLight = BlueLightFilter.shared

    var body: some Scene {
        Window("Tabmap", id: "main") {
            ContentView()
                .environmentObject(store)
                .environmentObject(store.favicons)
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Trail") { store.newTrail() }
                    .shortcut(.newTrail)
                Button("New Tab in This Trail") { store.newTabInTrail() }
                    .shortcut(.newTabInTrail)
                Button("New Private Window") { PrivateWindow.open() }
                    .shortcut(.newPrivateWindow)
                Button("Duplicate Tab") { store.duplicateActiveTab() }
                    .shortcut(.duplicateTab)
                Button("Open Location") { store.focusAddress() }
                    .shortcut(.openLocation)
                Divider()
                Button("Close Tab") { store.closeActiveTab() }
                    .shortcut(.closeTab)
                Button("Reopen Closed Tab") { store.reopenLastClosed() }
                    .shortcut(.reopenClosed)
            }
            CommandGroup(replacing: .printItem) {
                PrintMenuItems()
            }
            CommandGroup(after: .importExport) {
                Button("Import from Another Browser…") { BrowserImporter.shared.show() }
                    .shortcut(.importBrowser)
                Button("Import Exported Files…") { BrowserImporter.shared.chooseFiles() }
                    .shortcut(.importFiles)
            }
            CommandGroup(after: .appInfo) {
                MakeDefaultBrowserMenuItem()
                    .shortcut(.makeDefaultBrowser)
            }
            CommandGroup(after: .sidebar) {
                Button("Show Tab Map") { store.toggleOverview() }
                    .shortcut(.showMap)
                Button("Rows on Your Other Macs") { CloudSync.shared.togglePanel() }
                    .shortcut(.otherMacs)
                Button("Downloads") { DownloadStore.shared.togglePanel() }
                    .shortcut(.downloads)
                Button(store.sidebarShown ? "Unpin Map Sidebar" : "Pin Map Sidebar Open") {
                    store.sidebarShown.toggle()
                }
                .shortcut(.pinSidebar)
                Button(store.tabBarShown ? "Hide Tab Bar" : "Show Tab Bar") { store.tabBarShown.toggle() }
                    .shortcut(.toggleTabBar)
                Button("Closed Rows") { ClosedRowsWindow.shared.toggle() }
                    .shortcut(.closedRows)
                Menu("Sort Rows By") {
                    ForEach(ShortcutAction.sortOrders, id: \.0) { action, order in
                        Button((store.map.settings.rowOrder == order ? "✓ " : "") + order.label) { store.sortRows(order) }
                            .shortcut(action)
                    }
                }
                Divider()
                Button("Reload Page") { store.reload() }
                    .shortcut(.reload)
                Button("Sleep Background Tabs") { store.sleepBackgroundTabs() }
                    .shortcut(.sleepBackgroundTabs)
                Button(blocker.isBlocking(on: store.frontURL) || !blocker.enabled
                       ? "Allow Ads and Trackers on This Site" : "Block Ads and Trackers on This Site") {
                    blocker.toggleSite(of: store.frontURL)
                }
                .disabled(!blocker.enabled || store.frontURL?.host == nil)
                .shortcut(.adBlockSite)
                Divider()
                Button(reader.isShown ? "Hide Reader" : "Show Reader") { reader.toggle() }
                    .shortcut(.reader)
                Button("Picture in Picture") { PictureInPicture.shared.toggleFront() }
                    .shortcut(.pictureInPicture)
                TranslateMenuItem()
                Divider()
                Button("Zoom In") { SiteZoom.zoomIn(store.frontWebView) }
                    .disabled(store.frontWebView == nil)
                    .shortcut(.zoomIn)
                Button("Zoom Out") { SiteZoom.zoomOut(store.frontWebView) }
                    .disabled(store.frontWebView == nil)
                    .shortcut(.zoomOut)
                Button("Actual Size") { SiteZoom.reset(store.frontWebView) }
                    .disabled(store.frontWebView == nil)
                    .shortcut(.actualSize)
                Button("Site Settings…") { SiteSettingsButton.openPanel() }
                    .disabled(SiteRules.siteKey(for: store.frontURL) == nil)
                    .shortcut(.siteSettings)
                Divider()
                Button(darkPages.isOn(for: store.frontURL) ? "Show This Site's Own Colors" : "Dark Pages on This Site") {
                    darkPages.toggleSite(of: store.frontURL)
                }
                .shortcut(.darkPagesSite)
                Button(darkPages.enabled ? "Turn Off Dark Pages Everywhere" : "Dark Pages Everywhere") {
                    darkPages.enabled.toggle()
                }
                .shortcut(.darkPagesEverywhere)
                Button(blueLight.isActive ? "Turn Off Blue Light Filter" : "Blue Light Filter") {
                    blueLight.toggle()
                }
                .shortcut(.blueLightFilter)
                Divider()
                Button("AI Panel") { AIPanel.shared.toggle() }
                    .shortcut(.aiPanel)
                Button("Add This Page to AI Panel") { AIPanel.shared.addFromShortcut(.page) }
                    .shortcut(.aiAddPage)
                Button("Add This Row to AI Panel") { AIPanel.shared.addFromShortcut(.lane) }
                    .shortcut(.aiAddLane)
                Divider()
            }
            CommandMenu("Go") {
                Button("Back") { store.goBack() }
                    .shortcut(.back)
                Button("Forward") { store.goForward() }
                    .shortcut(.forward)
                Button("History of This Tab") { store.toggleHistoryMenu() }
                    .shortcut(.historyMenu)
                Divider()
                Button("Tab to the Left") { store.move(.left) }
                    .shortcut(.tabLeft)
                Button("Tab to the Right") { store.move(.right) }
                    .shortcut(.tabRight)
                Button("Trail Above") { store.move(.up) }
                    .shortcut(.trailAbove)
                Button("Trail Below") { store.move(.down) }
                    .shortcut(.trailBelow)
                Divider()
                ForEach(1..<10) { number in
                    Button(number == 9 ? "Last Tab in Row" : "Tab \(number) in Row") { store.selectTabInRow(number) }
                        .shortcut(ShortcutAction.tabs[number - 1])
                }
                Divider()
                Button(dock.isFront ? "Move App Back to the Map" : "Keep Tab in Dock") {
                    dock.toggleDockForFront()
                }
                .shortcut(.keepInDock)
                Button(store.activeSplit != nil ? "Separate Side-by-Side Tabs" : "View Side by Side with Next Tab") {
                    store.toggleSplit()
                }
                .shortcut(.sideBySide)
                Divider()
                Button(store.map.activeTab?.pinned == true ? "Unpin Tab" : "Pin Tab (Never Auto-Close)") {
                    if let id = store.map.activeTabID { store.togglePin(id) }
                }
                .shortcut(.pinTab)
                Button(store.currentTabMuted ? "Unmute Tab" : "Mute Tab") { store.toggleMuteCurrentTab() }
                    .shortcut(.muteTab)
            }
            CommandMenu("Row") {
                Button("Rename Row…") { store.renameFrontRow() }
                    .shortcut(.renameRow)
                Button("Star Row") { store.withFrontRow { RowControls.shared.toggleStar($0) } }
                    .shortcut(.starRow)
                Button("Keep Row Open") { store.withFrontRow { RowControls.shared.toggleKeep($0) } }
                    .shortcut(.keepRow)
                Button("Sleep Row") { store.withFrontRow { RowControls.shared.sleepRow($0) } }
                    .shortcut(.sleepRow)
                Divider()
                Button("Close Row") { store.withFrontRow { RowControls.shared.closeRow($0) } }
                    .shortcut(.closeRow)
            }
            CommandMenu("Bookmarks") {
                Button("Bookmark This Page") { BookmarkStore.shared.bookmarkFrontPage() }
                    .shortcut(.bookmarkPage)
                Button("Bookmark This Row") { BookmarkStore.shared.bookmarkCurrentRow() }
                    .shortcut(.bookmarkRow)
                Divider()
                Button("Show Bookmarks") { BookmarkStore.shared.toggleBoard() }
                    .shortcut(.showBookmarks)
            }
            CommandMenu("Profiles") {
                ProfileMenuItems(withShortcuts: true)
            }
            CommandMenu("Develop") {
                DevelopMenuItems()
            }
        }

        Settings {
            TabView {
                SettingsView()
                    .environmentObject(store)
                    .tabItem { Label("General", systemImage: "gearshape") }
                ShortcutsSettingsView()
                    .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            }
        }
    }
}
