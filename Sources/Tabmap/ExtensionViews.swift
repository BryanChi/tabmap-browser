import AppKit
import SwiftUI
import TabMapCore

/// Extension buttons in the address island: the pinned ones, then a puzzle piece with the rest.
/// Shows nothing until an extension is turned on (or the page is an extension in a store).
struct ExtensionIslandButtons: View {
    @ObservedObject private var manager = ExtensionManager.shared
    @EnvironmentObject private var store: BrowserStore

    var body: some View {
        let _ = manager.actionsVersion
        let onStorePage = ExtensionManager.isSupported && store.frontURL.flatMap { ExtensionStoreLink.parse($0.absoluteString) } != nil
        if manager.hasEnabledExtensions || onStorePage {
            HStack(spacing: 10) {
                ForEach(manager.pinnedActions) { info in
                    Button { manager.performAction(info.id) } label: {
                        ExtensionActionIcon(info: info)
                    }
                    .disabled(!info.enabled)
                    .background(ExtensionAnchor(key: info.id))
                    .help(info.name)
                }
                Button { manager.showMenu() } label: {
                    Image(systemName: "puzzlepiece.extension")
                        .overlay(alignment: .topTrailing) {
                            if onStorePage {
                                Circle().fill(Color.accentColor).frame(width: 6, height: 6).offset(x: 3, y: -2)
                            }
                        }
                }
                .background(ExtensionAnchor(key: ExtensionManager.menuAnchorKey))
                .help(onStorePage ? "Extensions · add this one to Tabmap" : "Extensions")
            }
        }
    }
}

private struct ExtensionActionIcon: View {
    let info: ExtensionManager.ActionInfo

    var body: some View {
        Group {
            if let icon = info.icon {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 16, height: 16)
            } else {
                Image(systemName: "puzzlepiece.extension.fill")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !info.badge.isEmpty {
                Text(info.badge)
                    .font(.system(size: 8, weight: .bold))
                    .lineLimit(1)
                    .padding(.horizontal, 2.5)
                    .frame(minWidth: 11, minHeight: 11)
                    .background(Capsule().fill(Color.red))
                    .foregroundColor(.white)
                    .fixedSize()
                    .offset(x: 6, y: 5)
            }
        }
    }
}

/// Records the NSView behind a button so an extension's popup can hang from it.
struct ExtensionAnchor: NSViewRepresentable {
    let key: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        ExtensionManager.shared.registerAnchor(view, for: key)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        ExtensionManager.shared.registerAnchor(view, for: key)
    }
}

/// The Extensions part of Settings.
struct ExtensionsSettingsSection: View {
    @ObservedObject private var manager = ExtensionManager.shared

    var body: some View {
        Section("Extensions") {
            if !ExtensionManager.isSupported {
                note("Extensions need macOS 15.4 or later.")
            } else {
                ForEach(manager.installed) { record in
                    ExtensionRow(record: record, problems: manager.problems[record.id] ?? [])
                }
                if manager.installed.isEmpty {
                    note("None yet. Add Chrome, Edge or Firefox extensions from their store pages or files, or the Safari extensions apps on this Mac include.")
                }
                HStack {
                    Menu("Add Extension") {
                        Button("From a Store Link…") { manager.askForStoreLink() }
                        Button("From a .crx, .xpi or .zip File…") { manager.chooseFile() }
                        Button("From an Unpacked Folder…") { manager.chooseFolder() }
                    }
                    .fixedSize()
                    if let status = manager.status {
                        ProgressView().controlSize(.small)
                        Text(status).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
                if !manager.safariCandidates.isEmpty {
                    Text("Safari extensions on this Mac").font(.system(size: 12, weight: .semibold)).padding(.top, 4)
                    ForEach(manager.safariCandidates) { candidate in
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: candidate.path))
                                .resizable().frame(width: 18, height: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(URL(fileURLWithPath: candidate.path).deletingPathExtension().lastPathComponent)
                                Text("from \(candidate.appName)").font(.system(size: 11)).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Add") { manager.addSafari(candidate) }.controlSize(.small)
                        }
                    }
                }
                note("Extensions use WebKit's extension support, the same one Safari uses. Most content, ad blocking (declarativeNetRequest), popup and storage extensions work. What doesn't: blocking webRequest (classic uBlock Origin; use uBlock Origin Lite), side panels, chrome.identity sign-in, offscreen documents, downloads/history/bookmarks APIs, and anything that talks to a companion app (password managers' desktop link, for instance). Extensions see the pages in memory; sleeping tabs show up again when they wake. Buy-and-download Safari extensions from the App Store only appear here once their app is installed.")
            }
        }
        .onAppear { manager.refreshSafariCandidates() }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ExtensionRow: View {
    @ObservedObject private var manager = ExtensionManager.shared
    let record: InstalledExtension
    let problems: [String]

    var body: some View {
        let info = manager.actionInfo(for: record)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Group {
                    if let icon = info.icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: "puzzlepiece.extension")
                    }
                }
                .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name.isEmpty ? "Extension" : record.name)
                    Text(subtitle).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { record.enabled }, set: { manager.setEnabled(record.id, $0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                Menu {
                    Button(record.pinned ? "Hide from Address Bar" : "Show in Address Bar") {
                        manager.setPinned(record.id, !record.pinned)
                    }
                    if manager.hasOptions(record.id) {
                        Button("Options…") { manager.openOptions(record.id) }
                    }
                    if record.kind == .folder || record.kind == .safari {
                        Button("Reload") { manager.reload(record.id) }
                    }
                    if let link = record.storeLink {
                        Button("Check for Update") { Task { await manager.addFromStore(link) } }
                        if let page = link.pageURL {
                            Button("Open Store Page") { BrowserStore.shared.open(page, allowDuplicate: false) }
                        }
                    }
                    if record.kind != .safari {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
                        }
                    }
                    Divider()
                    Button("Remove…") { manager.remove(record.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            ForEach(problems, id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if !record.version.isEmpty { parts.append(record.version) }
        switch record.kind {
        case .safari: parts.append("Safari extension")
        case .folder: parts.append("unpacked folder")
        case .package: parts.append(record.store?.name ?? "from a file")
        }
        return parts.joined(separator: " · ")
    }
}
