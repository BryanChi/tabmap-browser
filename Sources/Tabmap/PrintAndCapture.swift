import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import TabMapCore

/// Print (⌘P), Export as PDF (⌥⌘S) and screenshots of the current page (⇧⌘2 the visible area,
/// ⌥⇧⌘2 the whole page). All act on the current tab (the focused half of a split); not on dock apps.
///
/// Hooks elsewhere: `PrintMenuItems()` replacing File → Print (TabmapApp.swift), `CaptureToastView()`
/// over the island (IslandView.swift), the actions in Shortcuts.swift and a key hint.
@MainActor
enum PageCapture {
    /// The current tab's page, or none while a dock app is in front.
    static var frontPage: WebTab? {
        AppDock.shared.isFront ? nil : BrowserStore.shared.activeWebTab
    }

    static var canCapture: Bool { frontPage?.webView.window != nil && frontPage?.webView.url != nil }

    // MARK: Print and PDF

    static func printPage() {
        guard let webView = frontPage?.webView, let window = webView.window else { NSSound.beep(); return }
        let operation = webView.printOperation(with: printInfo())
        operation.jobTitle = title(of: webView)
        operation.showsPrintPanel = true
        operation.showsProgressPanel = true
        // WebKit hands back a view with no size; printing it as is gives blank pages.
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    static func exportPDF() {
        guard let webView = frontPage?.webView, let window = webView.window else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = fileName(for: webView) + ".pdf"
        panel.directoryURL = downloads
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            // The save sheet has to be gone before the print operation can take the window.
            DispatchQueue.main.async { writePDF(of: webView, to: url) }
        }
    }

    static func writePDF(of webView: WKWebView, to url: URL) {
        guard let window = webView.window else { NSSound.beep(); return }
        let info = printInfo()
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let operation = webView.printOperation(with: info)
        operation.jobTitle = title(of: webView)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.view?.frame = webView.bounds
        let done = PrintDone { success in
            if success {
                CaptureToast.shared.show("PDF saved", file: url)
            } else {
                NSSound.beep()
            }
        }
        operation.runModal(for: window, delegate: done,
                           didRun: #selector(PrintDone.printOperationDidRun(_:success:contextInfo:)),
                           contextInfo: nil)
    }

    private static func printInfo() -> NSPrintInfo {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.topMargin = 36
        info.bottomMargin = 36
        info.leftMargin = 36
        info.rightMargin = 36
        return info
    }

    // MARK: Screenshots

    static func screenshotVisible() {
        guard let webView = frontPage?.webView else { NSSound.beep(); return }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        webView.takeSnapshot(with: config) { image, _ in
            guard let image else { NSSound.beep(); return }
            Task { @MainActor in
                save(image: image, size: webView.bounds.size, of: webView)
            }
        }
    }

    /// The whole page in one picture. WebKit's snapshot of a rect taller than the window only draws
    /// the part near the screen (the rest comes back blank), so the page is rendered as one long PDF
    /// page instead, which WebKit draws in full, and that is drawn into the picture. If that fails,
    /// a snapshot of the whole page is the fallback.
    static func screenshotFullPage() {
        guard let webView = frontPage?.webView else { NSSound.beep(); return }
        webView.createPDF(configuration: WKPDFConfiguration()) { result in
            Task { @MainActor in
                guard case .success(let data) = result, let pdf = NSPDFImageRep(data: data),
                      pdf.bounds.width >= 1, pdf.bounds.height >= 1 else {
                    fullPageSnapshot(of: webView)
                    return
                }
                var size = pdf.bounds.size
                size.height = min(size.height, maxHeight)
                let image = NSImage(size: pdf.bounds.size)
                image.addRepresentation(pdf)
                // Cut at maxHeight from the top: draw the picture shifted up by what is left out.
                let cropped = NSImage(size: size, flipped: false) { rect in
                    image.draw(in: CGRect(x: 0, y: rect.height - pdf.bounds.height,
                                          width: pdf.bounds.width, height: pdf.bounds.height))
                    return true
                }
                save(image: cropped, size: size, of: webView)
            }
        }
    }

    /// Pages taller than this are cut off: a picture any taller is too big to be of use.
    private static let maxHeight: CGFloat = 60_000

    private static func fullPageSnapshot(of webView: WKWebView) {
        let measure = """
        const d = document.documentElement, b = document.body;
        return [Math.max(d.scrollWidth, b ? b.scrollWidth : 0, innerWidth),
                Math.max(d.scrollHeight, b ? b.scrollHeight : 0, innerHeight)];
        """
        webView.callAsyncJavaScript(measure, arguments: [:], in: nil, in: .defaultClient) { result in
            Task { @MainActor in
                guard case .success(let value) = result, let numbers = value as? [NSNumber], numbers.count == 2 else {
                    NSSound.beep()
                    return
                }
                let width = max(webView.bounds.width, CGFloat(numbers[0].doubleValue))
                let height = max(min(CGFloat(numbers[1].doubleValue), maxHeight), webView.bounds.height)
                let size = CGSize(width: width, height: height)
                let config = WKSnapshotConfiguration()
                config.rect = CGRect(origin: .zero, size: size)
                config.afterScreenUpdates = true
                webView.takeSnapshot(with: config) { image, _ in
                    Task { @MainActor in
                        guard let image else { NSSound.beep(); return }
                        save(image: image, size: size, of: webView)
                    }
                }
            }
        }
    }

    private static func save(image: NSImage, size: CGSize, of webView: WKWebView) {
        guard let rep = bitmap(of: image, size: size) else { NSSound.beep(); return }
        write(rep, size: size, of: webView)
    }

    private static func write(_ rep: NSBitmapImageRep, size: CGSize, of webView: WKWebView) {
        guard let png = rep.representation(using: .png, properties: [:]) else { NSSound.beep(); return }
        let url = uniqueURL(in: downloads, name: fileName(for: webView) + " " + stamp(), ext: "png")
        do {
            try png.write(to: url, options: .atomic)
        } catch {
            NSSound.beep()
            return
        }
        let board = NSPasteboard.general
        board.declareTypes([.png, .tiff], owner: nil)
        board.setData(png, forType: .png)
        if let tiff = rep.tiffRepresentation { board.setData(tiff, forType: .tiff) }
        CaptureToast.shared.show("Screenshot saved", file: url)
    }

    /// The image drawn into a bitmap at twice its size in points (less for very large pages).
    private static func bitmap(of image: NSImage, size: CGSize) -> NSBitmapImageRep? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let maxPixels: CGFloat = 150_000_000
        let maxSide: CGFloat = 32_000
        var scale: CGFloat = 2
        scale = min(scale, (maxPixels / (size.width * size.height)).squareRoot())
        scale = min(scale, maxSide / max(size.width, size.height))
        let wide = Int((size.width * scale).rounded()), high = Int((size.height * scale).rounded())
        guard wide > 0, high > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        image.draw(in: CGRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
        context.flushGraphics()
        return rep
    }

    // MARK: Names

    static var downloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }

    private static func title(of webView: WKWebView) -> String {
        let title = (webView.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        return webView.url?.host ?? "Page"
    }

    /// The page title made safe for a file name.
    static func fileName(for webView: WKWebView) -> String {
        var name = title(of: webView)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
        if name.count > 120 { name = String(name.prefix(120)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? "Page" : name
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter.string(from: Date())
    }

    private static func uniqueURL(in folder: URL, name: String, ext: String) -> URL {
        var url = folder.appendingPathComponent(name).appendingPathExtension(ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return url
    }
}

/// Target for the print operation's end; keeps itself alive until then.
private final class PrintDone: NSObject {
    private let done: (Bool) -> Void
    private var keepAlive: PrintDone?

    init(_ done: @escaping (Bool) -> Void) {
        self.done = done
        super.init()
        keepAlive = self
    }

    @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let done = self.done
        keepAlive = nil
        DispatchQueue.main.async { done(success) }
    }
}

// MARK: Keys

/// Catches the five page actions' keys before the menus do. Menus miss some keys: ⇧⌘2 arrives
/// as "@" on most layouts, which a menu item set to ⇧⌘2 never matches.
@MainActor
final class PageActionKeys {
    static let shared = PageActionKeys()
    private var monitor: Any?

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            PageActionKeys.handle(event) ? nil : event
        }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        let store = BrowserStore.shared
        guard let window = event.window, window === store.activeWebTab?.webView.window,
              window.attachedSheet == nil, !store.overviewShown else { return false }
        let shortcuts = Shortcuts.shared
        if shortcuts.matches(.translatePage, event) {
            guard TranslateFeature.canTranslate else { return false }
            TranslateFeature.toggle()
            return true
        }
        let actions: [(ShortcutAction, () -> Void)] = [
            (.printPage, PageCapture.printPage), (.exportPDF, PageCapture.exportPDF),
            (.screenshotVisible, PageCapture.screenshotVisible), (.screenshotFullPage, PageCapture.screenshotFullPage),
        ]
        for (action, run) in actions where shortcuts.matches(action, event) {
            guard PageCapture.canCapture else { return false }
            run()
            return true
        }
        return false
    }
}

// MARK: Toast

/// A short note under the island after a capture; clicking it shows the file in Finder.
@MainActor
final class CaptureToast: ObservableObject {
    static let shared = CaptureToast()

    struct Note: Equatable {
        let id = UUID()
        let text: String
        let file: URL
    }

    @Published private(set) var note: Note?
    private var hide: DispatchWorkItem?

    func show(_ text: String, file: URL) {
        hide?.cancel()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { note = Note(text: text, file: file) }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) { self?.note = nil }
        }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    func reveal() {
        guard let file = note?.file else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
        hide?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { note = nil }
    }
}

struct CaptureToastView: View {
    @ObservedObject private var toast = CaptureToast.shared

    var body: some View {
        ZStack(alignment: .top) {
            if let note = toast.note {
                Button { toast.reveal() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: note.file.pathExtension == "pdf" ? "doc.richtext" : "camera.viewfinder")
                        Text(note.text)
                            .font(.system(size: 12, weight: .medium))
                        Text("Show in Finder")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(Capsule().fill(Color.black))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                    .foregroundColor(.white)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
                .help(note.file.path)
                .padding(.top, 54)
                .transition(.move(edge: .top).combined(with: .opacity))
                .id(note.id)
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear { PageActionKeys.shared.install() }
    }
}

// MARK: Menu

/// File → Print…, Export as PDF… and Take Screenshot, in place of SwiftUI's own Print item.
struct PrintMenuItems: View {
    @ObservedObject private var store = BrowserStore.shared
    @ObservedObject private var dock = AppDock.shared

    var body: some View {
        let disabled = !PageCapture.canCapture
        Button("Print…") { PageCapture.printPage() }
            .shortcut(.printPage)
            .disabled(disabled)
        Button("Export as PDF…") { PageCapture.exportPDF() }
            .shortcut(.exportPDF)
            .disabled(disabled)
        Menu("Take Screenshot") {
            Button("Visible Area") { PageCapture.screenshotVisible() }
                .shortcut(.screenshotVisible)
            Button("Full Page") { PageCapture.screenshotFullPage() }
                .shortcut(.screenshotFullPage)
        }
        .disabled(disabled)
    }
}
