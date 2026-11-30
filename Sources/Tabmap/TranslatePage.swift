import AppKit
import NaturalLanguage
import SwiftUI
import Translation
import WebKit
import TabMapCore

/// Translate page (⇧⌘L by default), on this Mac with Apple's Translation framework.
///
/// When a page finishes loading its language is found (the page's `lang`, checked against the
/// text itself). If it is not the user's first language and the pair can be translated, the
/// island shows a translate button. Translating swaps the page's text in place from a script in
/// Tabmap's own content world, which keeps every original; the same click shows the original again.
/// While a page is translated, text the page adds later is translated as it appears.
/// Never automatic: a page is only translated when asked, and each tab remembers whether it is.
///
/// Hooks elsewhere: `PageTranslateHost()` behind the island (IslandView.swift), the island button,
/// a View menu item (TabmapApp.swift), `.translatePage` in Shortcuts.swift and a key hint.
@available(macOS 15, *)
@MainActor
final class PageTranslator: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = PageTranslator()

    /// Tabs whose page is in a language other than the user's, and that language.
    @Published private(set) var languages: [TabID: Locale.Language] = [:]
    /// Tabs showing their page translated.
    @Published private(set) var translated: Set<TabID> = []
    /// Tabs with text still waiting to be translated.
    @Published private(set) var busy: Set<TabID> = []
    /// The language pair of the session the host view runs. Changing it starts a new session.
    @Published private(set) var configuration: TranslationSession.Configuration?

    private let world = WKContentWorld.world(name: "TabmapTranslate")
    private static let handlerName = "tabmapTranslate"

    private struct Job {
        let tab: TabID
        let source: Locale.Language
        var items: [(id: String, text: String)]
    }
    private var jobs: [Job] = []
    private var wake: CheckedContinuation<Void, Never>?
    private var serving = false
    /// Web views with the message handler, by web view, to find the tab a message comes from.
    private var handlerTabs: [ObjectIdentifier: TabID] = [:]
    /// Pairs already asked about: "fr>en" → can be translated.
    private var pairs: [String: Bool] = [:]

    /// The user's own language: the first one in System Settings → Language & Region.
    var target: Locale.Language {
        Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
    }

    // MARK: State for the current tab

    /// The current tab, or none while a dock app is in front.
    private var activeID: TabID? {
        AppDock.shared.isFront ? nil : BrowserStore.shared.map.activeTabID
    }

    var canTranslate: Bool { activeID.map { languages[$0] != nil || translated.contains($0) } ?? false }
    var isTranslated: Bool { activeID.map { translated.contains($0) } ?? false }
    var isBusy: Bool { activeID.map { busy.contains($0) } ?? false }

    /// The language the current page is in, for the button's help text.
    var activeLanguageName: String? {
        guard let id = activeID, let language = languages[id] else { return nil }
        return Self.name(of: language)
    }

    static func name(of language: Locale.Language) -> String? {
        guard let code = language.languageCode?.identifier else { return nil }
        return Locale.current.localizedString(forLanguageCode: code)
    }

    // MARK: Actions

    func toggle() {
        guard let id = activeID, BrowserStore.shared.page(for: id) != nil, canTranslate else {
            NSSound.beep()
            return
        }
        if translated.contains(id) {
            showOriginal(id)
        } else {
            translate(id)
        }
    }

    func translate(_ id: TabID) {
        guard let page = BrowserStore.shared.page(for: id), let source = languages[id] else {
            NSSound.beep()
            return
        }
        installHandler(in: page.webView, for: id)
        translated.insert(id)
        busy.insert(id)
        run("start", in: page.webView) { [weak self] reply in
            guard let self, self.translated.contains(id) else { return }
            let items = Self.items(from: reply)
            if items.isEmpty {
                self.busy.remove(id)
            } else {
                self.enqueue(Job(tab: id, source: source, items: items))
            }
        }
    }

    func showOriginal(_ id: TabID) {
        translated.remove(id)
        busy.remove(id)
        jobs.removeAll { $0.tab == id }
        guard let page = BrowserStore.shared.page(for: id) else { return }
        run("original", in: page.webView) { [weak self] reply in
            // The page was reloaded behind our back and shows its own text already: the click
            // meant "translate", so do that.
            if (reply?["wasOn"] as? Bool) == false, let self, self.languages[id] != nil {
                self.translate(id)
            }
        }
    }

    // MARK: Page loads

    /// A tab started loading a new page: whatever was translated is gone with the old page.
    func pageStarted(_ id: TabID) {
        translated.remove(id)
        busy.remove(id)
        jobs.removeAll { $0.tab == id }
        languages.removeValue(forKey: id)
    }

    /// A tab's page finished loading: find its language.
    func check(_ id: TabID) {
        guard let page = BrowserStore.shared.page(for: id) else { return }
        let scheme = page.webView.url?.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" || scheme == "file" else {
            languages.removeValue(forKey: id)
            return
        }
        run("detect", in: page.webView) { [weak self] reply in
            guard let self else { return }
            let declared = reply?["lang"] as? String ?? ""
            let text = reply?["text"] as? String ?? ""
            guard let source = Self.language(declared: declared, text: text),
                  source.languageCode != self.target.languageCode else {
                self.languages.removeValue(forKey: id)
                return
            }
            Task { @MainActor in
                if await self.canTranslate(from: source) {
                    self.languages[id] = source
                } else {
                    self.languages.removeValue(forKey: id)
                }
            }
        }
    }

    /// The page's language: its `lang` attribute, unless the text itself is clearly in another
    /// language (sites often leave a template's lang="en" on every page); the text alone when
    /// there is no attribute.
    nonisolated static func language(declared: String, text: String) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let guess = recognizer.languageHypotheses(withMaximum: 1).first
        let spoken = guess.map { Locale.Language(identifier: $0.key.rawValue) }
        let trimmed = declared.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            let attribute = Locale.Language(identifier: trimmed.replacingOccurrences(of: "_", with: "-"))
            if let spoken, let guess, guess.value >= 0.9, text.count >= 400,
               spoken.languageCode != attribute.languageCode {
                return spoken
            }
            return attribute.languageCode == nil ? spoken : attribute
        }
        guard text.count >= 40, let guess, guess.value >= 0.5 else { return nil }
        return spoken
    }

    private func canTranslate(from source: Locale.Language) async -> Bool {
        let key = (source.minimalIdentifier) + ">" + target.minimalIdentifier
        if let known = pairs[key] { return known }
        let status = await LanguageAvailability().status(from: source, to: target)
        let ok = status != .unsupported
        pairs[key] = ok
        return ok
    }

    // MARK: Translating

    private func enqueue(_ job: Job) {
        // The first few lines (what is on screen) go alone, so they come back quickly.
        var rest = job.items
        var first = true
        while !rest.isEmpty {
            let size = first ? 24 : 60
            jobs.append(Job(tab: job.tab, source: job.source, items: Array(rest.prefix(size))))
            rest.removeFirst(min(size, rest.count))
            first = false
        }
        busy.insert(job.tab)
        let wanted = TranslationSession.Configuration(source: job.source, target: target)
        if configuration?.source?.languageCode != job.source.languageCode
            || configuration?.target?.languageCode != wanted.target?.languageCode {
            configuration = wanted // starts a new session for this pair (the old one ends)
        } else if !serving {
            configuration?.invalidate() // runs the session again
        }
        wake?.resume()
        wake = nil
    }

    /// Runs as long as the host view's translation task does: takes jobs for this session's pair.
    func serve(_ session: TranslationSession) async {
        serving = true
        defer { serving = false }
        do {
            // Shows the system's prompt to download the languages when they are not on this Mac yet.
            try await session.prepareTranslation()
        } catch {
            failJobs(for: session.sourceLanguage)
            return
        }
        while !Task.isCancelled {
            guard let index = jobs.firstIndex(where: { $0.source.languageCode == session.sourceLanguage?.languageCode }) else {
                if jobs.isEmpty {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { self.wake = $0 }
                    } onCancel: {
                        Task { @MainActor in
                            self.wake?.resume()
                            self.wake = nil
                        }
                    }
                    continue
                }
                return // only jobs for another pair: a new configuration is on its way
            }
            let job = jobs.remove(at: index)
            let pairs = await translateItems(job.items, with: session)
            if translated.contains(job.tab), !pairs.isEmpty, let page = BrowserStore.shared.page(for: job.tab) {
                run("apply", in: page.webView, arguments: ["items": pairs.map { [$0.0, $0.1] }]) { _ in }
            }
            if !jobs.contains(where: { $0.tab == job.tab }) { busy.remove(job.tab) }
        }
    }

    private func translateItems(_ items: [(id: String, text: String)], with session: TranslationSession) async -> [(String, String)] {
        let requests = items.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id) }
        if let responses = try? await session.translations(from: requests) {
            return responses.compactMap { response in response.clientIdentifier.map { ($0, response.targetText) } }
        }
        // One bad line spoils the batch: go one by one, leaving the ones that fail as they are.
        var result: [(String, String)] = []
        for item in items {
            if Task.isCancelled { break }
            if let response = try? await session.translate(item.text) {
                result.append((item.id, response.targetText))
            }
        }
        return result
    }

    private func failJobs(for source: Locale.Language?) {
        let failed = Set(jobs.filter { $0.source.languageCode == source?.languageCode }.map(\.tab))
        jobs.removeAll { failed.contains($0.tab) }
        for tab in failed {
            busy.remove(tab)
            showOriginal(tab)
        }
        if !failed.isEmpty { NSSound.beep() }
    }

    // MARK: Script

    private func installHandler(in webView: WKWebView, for id: TabID) {
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: world)
        controller.add(WeakTranslateHandler(self), contentWorld: world, name: Self.handlerName)
        handlerTabs[ObjectIdentifier(webView)] = id
    }

    /// Text the page added while translated, sent by the script's observer.
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView, let id = handlerTabs[ObjectIdentifier(webView)],
              translated.contains(id), let source = languages[id],
              let body = message.body as? [String: Any] else { return }
        let items = Self.items(from: body)
        if !items.isEmpty { enqueue(Job(tab: id, source: source, items: items)) }
    }

    private static func items(from reply: [String: Any]?) -> [(id: String, text: String)] {
        guard let list = reply?["items"] as? [[Any]] else { return [] }
        return list.compactMap { pair in
            guard pair.count == 2, let text = pair[1] as? String else { return nil }
            let id = (pair[0] as? NSNumber)?.stringValue ?? (pair[0] as? String)
            return id.map { ($0, text) }
        }
    }

    private func run(_ mode: String, in webView: WKWebView, arguments: [String: Any] = [:],
                     done: @escaping ([String: Any]?) -> Void) {
        var args = arguments
        args["mode"] = mode
        if args["items"] == nil { args["items"] = [] }
        webView.callAsyncJavaScript(Self.script, arguments: args, in: nil, in: world) { result in
            let reply: [String: Any]?
            if case .success(let value) = result { reply = value as? [String: Any] } else { reply = nil }
            Task { @MainActor in done(reply) }
        }
    }

    // Body of an async function. Arguments: mode ("detect" | "start" | "apply" | "original"), items.
    // Runs in Tabmap's own content world, so its state and the page's scripts never meet.
    static let script = #"""
    const S = window.__tabmapTranslate || (window.__tabmapTranslate = {
      on: false, records: new Map(), byNode: new WeakMap(), next: 1,
      observer: null, timer: 0, pendingRoots: new Set(), pendingChanged: new Set()
    });
    const SKIP = new Set(["SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "CODE", "PRE", "TEXTAREA", "INPUT",
      "SELECT", "OPTION", "KBD", "SAMP", "VAR", "SVG", "MATH", "CANVAS", "IFRAME", "OBJECT"]);
    const LETTER = /\p{L}/u;

    if (mode === "detect") {
      const body = document.body;
      return { lang: document.documentElement.lang || "", text: body ? (body.innerText || "").slice(0, 2000) : "" };
    }

    const skipCache = new Map();
    const skipped = (el) => {
      if (!el) return true;
      if (skipCache.has(el)) return skipCache.get(el);
      let result;
      const tag = (el.tagName || "").toUpperCase();
      if (SKIP.has(tag) || el.isContentEditable) result = true;
      else if (el.getAttribute && (el.getAttribute("translate") === "no" ||
               (el.classList && el.classList.contains("notranslate")))) result = true;
      else result = el.parentElement ? skipped(el.parentElement) : false;
      skipCache.set(el, result);
      return result;
    };
    const split = (text) => {
      const m = text.match(/^(\s*)([\s\S]*?)(\s*)$/);
      return { lead: m[1], core: m[2], trail: m[3] };
    };
    const priority = (el) => {
      if (el.checkVisibility && !el.checkVisibility({ visibilityProperty: true })) return 2;
      const r = el.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) return 2;
      return (r.bottom >= 0 && r.top <= innerHeight) ? 0 : 1;
    };
    const register = (node, out) => {
      if (S.byNode.has(node)) return;
      const text = node.data;
      if (!LETTER.test(text) || skipped(node.parentElement)) return;
      const parts = split(text);
      const id = S.next++;
      S.records.set(id, { node, orig: text, lead: parts.lead, core: parts.core, trail: parts.trail, tr: null, shown: null });
      S.byNode.set(node, id);
      out.push({ id, text: parts.core, p: priority(node.parentElement) });
    };
    const collect = (root, out) => {
      if (!root) return;
      if (root.nodeType === Node.TEXT_NODE) { register(root, out); return; }
      if (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.DOCUMENT_FRAGMENT_NODE) return;
      if (root.nodeType === Node.ELEMENT_NODE && skipped(root)) return;
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      for (let n = walker.nextNode(); n; n = walker.nextNode()) register(n, out);
    };
    const show = (rec) => {
      if (rec.tr == null) return;
      const value = rec.lead + rec.tr + rec.trail;
      rec.shown = value;
      if (rec.node.data !== value) rec.node.data = value;
    };
    const ordered = (out) => {
      out.sort((a, b) => a.p - b.p);
      return out.map((item) => [item.id, item.text]);
    };
    const flush = () => {
      S.timer = 0;
      if (!S.on) { S.pendingRoots.clear(); S.pendingChanged.clear(); return; }
      const out = [];
      for (const root of S.pendingRoots) if (root.isConnected) collect(root, out);
      for (const id of S.pendingChanged) {
        const rec = S.records.get(id);
        if (rec && rec.node.isConnected) out.push({ id, text: rec.core, p: priority(rec.node.parentElement) });
      }
      S.pendingRoots.clear();
      S.pendingChanged.clear();
      if (out.length) {
        try { window.webkit.messageHandlers.tabmapTranslate.postMessage({ items: ordered(out) }); } catch (e) {}
      }
    };
    const observe = () => {
      if (S.observer || !document.body) return;
      S.observer = new MutationObserver((mutations) => {
        if (!S.on) return;
        for (const m of mutations) {
          if (m.type === "characterData") {
            const id = S.byNode.get(m.target);
            if (id == null) { S.pendingRoots.add(m.target); continue; }
            const rec = S.records.get(id);
            // Our own change, or the page changing its text: that becomes the new original.
            if (!rec || m.target.data === rec.shown || m.target.data === rec.orig) continue;
            const parts = split(m.target.data);
            Object.assign(rec, { orig: m.target.data, lead: parts.lead, core: parts.core, trail: parts.trail, tr: null, shown: null });
            if (LETTER.test(rec.core)) S.pendingChanged.add(id);
          } else {
            for (const node of m.addedNodes) S.pendingRoots.add(node);
          }
        }
        if (S.pendingRoots.size || S.pendingChanged.size) {
          clearTimeout(S.timer);
          S.timer = setTimeout(flush, 400);
        }
      });
      S.observer.observe(document.body, { childList: true, subtree: true, characterData: true });
    };

    if (mode === "start") {
      S.on = true;
      for (const [id, rec] of S.records) {
        if (!rec.node.isConnected) { S.records.delete(id); continue; }
        show(rec);
      }
      const out = [];
      collect(document.body, out);
      // Lines translated before but changed since go again.
      const fresh = new Set(out.map((o) => o.id));
      for (const [id, rec] of S.records) if (rec.tr == null && !fresh.has(id) && LETTER.test(rec.core)) {
        out.push({ id, text: rec.core, p: priority(rec.node.parentElement) });
      }
      observe();
      return { items: ordered(out) };
    }

    if (mode === "apply") {
      for (const [id, tr] of items) {
        const rec = S.records.get(Number(id));
        if (!rec) continue;
        rec.tr = tr;
        if (S.on && rec.node.isConnected) show(rec);
      }
      return { ok: true };
    }

    if (mode === "original") {
      const wasOn = S.on;
      S.on = false;
      clearTimeout(S.timer);
      S.timer = 0;
      if (S.observer) { S.observer.disconnect(); S.observer = null; }
      for (const rec of S.records.values()) {
        if (rec.shown != null && rec.node.data === rec.shown) rec.node.data = rec.orig;
        rec.shown = null;
      }
      return { wasOn };
    }
    return null;
    """#
}

/// The user content controller holds its handlers strongly; this keeps it from holding the translator.
@available(macOS 15, *)
private final class WeakTranslateHandler: NSObject, WKScriptMessageHandler {
    weak var target: PageTranslator?
    init(_ target: PageTranslator) { self.target = target }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: Views

/// Lives behind the island: runs the translation session, and watches the current page load.
struct PageTranslateHost: View {
    var body: some View {
        if #available(macOS 15, *) {
            TranslateSessionHost()
        }
    }
}

@available(macOS 15, *)
private struct TranslateSessionHost: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var translator = PageTranslator.shared

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .translationTask(translator.configuration) { session in
                await PageTranslator.shared.serve(session)
            }
            .background {
                if let page = store.activeWebTab {
                    TranslatePageWatcher(page: page).id(page.id)
                }
            }
    }
}

@available(macOS 15, *)
private struct TranslatePageWatcher: View {
    @ObservedObject var page: WebTab

    var body: some View {
        Color.clear
            .onChange(of: page.isLoading) { loading in
                let translator = PageTranslator.shared
                if loading {
                    translator.pageStarted(page.id)
                } else {
                    translator.check(page.id)
                }
            }
            .onAppear {
                let translator = PageTranslator.shared
                if !page.isLoading, translator.languages[page.id] == nil { translator.check(page.id) }
            }
    }
}

/// The island's translate button: only on pages in another language.
struct TranslateIslandButton: View {
    var body: some View {
        if #available(macOS 15, *) {
            TranslateIslandButtonBody()
        }
    }
}

@available(macOS 15, *)
private struct TranslateIslandButtonBody: View {
    @EnvironmentObject private var store: BrowserStore
    @ObservedObject private var translator = PageTranslator.shared
    @ObservedObject private var shortcuts = Shortcuts.shared

    var body: some View {
        if translator.canTranslate {
            Button { translator.toggle() } label: {
                Image(systemName: "translate")
                    .foregroundColor(translator.isTranslated ? .accentColor : nil)
                    .opacity(translator.isBusy ? 0.55 : 1)
                    .animation(translator.isBusy ? .easeInOut(duration: 0.6).repeatForever() : .default,
                               value: translator.isBusy)
            }
            .help(helpText)
            .keyHintSpot("translate")
        }
    }

    private var helpText: String {
        let keys = shortcuts.combo(.translatePage).map { " (\($0.display))" } ?? ""
        if translator.isTranslated { return "Show Original" + keys }
        if let name = translator.activeLanguageName { return "Translate from \(name)" + keys }
        return "Translate Page" + keys
    }
}

/// View → Translate Page / Show Original.
struct TranslateMenuItem: View {
    var body: some View {
        if #available(macOS 15, *) {
            TranslateMenuItemBody()
        }
    }
}

@available(macOS 15, *)
private struct TranslateMenuItemBody: View {
    @ObservedObject private var translator = PageTranslator.shared
    @ObservedObject private var store = BrowserStore.shared
    @ObservedObject private var dock = AppDock.shared

    var body: some View {
        Button(translator.isTranslated ? "Show Original" : "Translate Page") { translator.toggle() }
            .disabled(!translator.canTranslate)
            .shortcut(.translatePage)
    }
}

extension ShortcutAction {
    /// Actions the system this runs on can do; the others are left out of Settings.
    var isAvailable: Bool {
        if self == .translatePage, #unavailable(macOS 15) { return false }
        return true
    }
}

/// For key hints and menus, without an availability check at every call.
@MainActor
enum TranslateFeature {
    static var canTranslate: Bool {
        if #available(macOS 15, *) { return PageTranslator.shared.canTranslate }
        return false
    }

    static func toggle() {
        if #available(macOS 15, *) { PageTranslator.shared.toggle() }
    }
}
