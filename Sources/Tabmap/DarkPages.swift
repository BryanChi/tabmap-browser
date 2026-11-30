import AppKit
import SwiftUI
import TabMapCore
import WebKit

// Dark pages: a page that has a dark theme of its own is asked for it (the web view reports a dark
// appearance), and a page that is still light after that is inverted, with pictures, video, canvases
// and frames turned back so they keep their real colors. Per-site choices override the default.
//
// The page script runs in its own content world in every frame. Its settings are written into the
// script's source, so a page is dark from its first paint; a change is pushed to open pages too.

@MainActor
final class DarkPages: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = DarkPages()

    private static let world = WKContentWorld.world(name: "TabmapDarkPages")
    private static let handlerName = "tabmapDarkPages"
    private enum Key {
        static let enabled = "darkPagesEnabled"
        static let sites = "darkPagesSites"
        static let strength = "darkPagesStrength"
        static let nativeDark = "darkPagesNativelyDarkHosts"
    }

    /// Dark pages everywhere, apart from sites switched off.
    @Published var enabled: Bool { didSet { defaults.set(enabled, forKey: Key.enabled); changed() } }
    /// Per-site choices: host → on or off, against the default above.
    @Published private(set) var sites: [String: Bool]
    /// How dark an inverted page gets: 0.8 (soft grey) to 1 (black).
    @Published var strength: Double { didSet { defaults.set(strength, forKey: Key.strength); changed() } }

    /// Hosts a page reported as dark on its own, so they are not inverted before their style loads.
    private var nativelyDark: Set<String>
    private let defaults = UserDefaults.standard
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private let webViews = NSHashTable<WKWebView>.weakObjects()
    private var scriptsStale = false

    private override init() {
        enabled = defaults.object(forKey: Key.enabled) as? Bool ?? false
        sites = defaults.dictionary(forKey: Key.sites) as? [String: Bool] ?? [:]
        strength = defaults.object(forKey: Key.strength) as? Double ?? 0.9
        nativelyDark = Set(defaults.stringArray(forKey: Key.nativeDark) ?? [])
        super.init()
    }

    // MARK: Hooks

    /// Called for every new page configuration.
    func install(in config: WKWebViewConfiguration) {
        let controller = config.userContentController
        controllers.add(controller)
        controller.addUserScript(currentScript())
        controller.add(self, contentWorld: Self.world, name: Self.handlerName)
    }

    // MARK: State

    func isOn(for url: URL?) -> Bool {
        guard let url, ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return false }
        return SiteChoice.value(for: url.host, in: sites, default: enabled)
    }

    /// The island button and its shortcut: flips dark pages for the site in front.
    func toggleSite(of url: URL?) {
        guard let host = url?.host else { enabled.toggle(); return }
        let key = SiteChoice.key(for: host)
        let want = !isOn(for: url)
        // A choice that matches the default is no choice at all.
        sites[key] = want == enabled ? nil : want
        if SiteChoice.value(for: host, in: sites, default: enabled) != want { sites[key] = want }
        defaults.set(sites, forKey: Key.sites)
        changed()
    }

    func forget(site: String) {
        sites[site] = nil
        defaults.set(sites, forKey: Key.sites)
        changed()
    }

    private func changed() {
        objectWillChange.send()
        scriptsStale = true
        // Pages already open follow at once; pages loaded later get the new settings in their script.
        for webView in webViews.allObjects { push(to: webView) }
        DispatchQueue.main.async { [weak self] in self?.refreshScripts() }
    }

    private func refreshScripts() {
        guard scriptsStale else { return }
        scriptsStale = false
        let script = currentScript()
        for controller in controllers.allObjects {
            // WebKit can only drop every script at once, so put the others back as they were.
            let others = controller.userScripts.filter { !$0.source.hasPrefix(Self.marker) }
            controller.removeAllUserScripts()
            others.forEach(controller.addUserScript)
            controller.addUserScript(script)
        }
    }

    private func push(to webView: WKWebView) {
        let on = isOn(for: webView.url)
        applyAppearance(on, to: webView)
        let js = "window.__tabmapDark && window.__tabmapDark.set(\(on), \(strength))"
        webView.evaluateJavaScript(js, in: nil, in: Self.world, completionHandler: nil)
    }

    /// Asks sites for their own dark theme while dark pages are on there.
    private func applyAppearance(_ on: Bool, to webView: WKWebView) {
        let wanted = on ? NSAppearance(named: .darkAqua) : nil
        if webView.appearance?.name != wanted?.name { webView.appearance = wanted }
        if on { webView.underPageBackgroundColor = NSColor(white: 0.1, alpha: 1) }
        else if webView.underPageBackgroundColor == NSColor(white: 0.1, alpha: 1) {
            webView.underPageBackgroundColor = nil
        }
    }

    // MARK: Messages from pages

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        let webView = message.webView
        switch kind {
        case "hello":
            // A main frame started: keep it to push changes to, and match its appearance.
            if let webView, message.frameInfo.isMainFrame {
                webViews.add(webView)
                applyAppearance(isOn(for: message.frameInfo.request.url ?? webView.url), to: webView)
            }
        case "native":
            // The page turned out dark by itself: remember it so it is not inverted next time.
            guard message.frameInfo.isMainFrame, let host = (body["host"] as? String).map(SiteChoice.key(for:)),
                  !host.isEmpty else { return }
            let dark = body["dark"] as? Bool ?? false
            if dark != nativelyDark.contains(host) {
                if dark { nativelyDark.insert(host) } else { nativelyDark.remove(host) }
                if nativelyDark.count > 600 { nativelyDark = Set(nativelyDark.shuffled().prefix(500)) }
                defaults.set(Array(nativelyDark), forKey: Key.nativeDark)
                scriptsStale = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refreshScripts() }
            }
        default:
            break
        }
    }

    // MARK: The page script

    private func currentScript() -> WKUserScript {
        let settings: [String: Any] = [
            "enabled": enabled,
            "sites": sites,
            "strength": strength,
            "nativelyDark": Array(nativelyDark),
        ]
        let json = (try? JSONSerialization.data(withJSONObject: settings)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return WKUserScript(source: Self.marker + "(function(SETTINGS){\(Self.script)})(\(json));",
                            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world)
    }

    private static let marker = "/* tabmap dark pages */"

    static let script = #"""
    if (window.__tabmapDark) return;
    var doc = document, root = doc.documentElement;
    if (!root || (doc.contentType && !/html|xml/.test(doc.contentType))) return;
    var top = window === window.top;

    function siteChoice(host) {
      host = (host || '').toLowerCase().replace(/^www\./, '');
      while (host) {
        if (Object.prototype.hasOwnProperty.call(SETTINGS.sites, host)) return SETTINGS.sites[host];
        var dot = host.indexOf('.');
        if (dot < 0) break;
        host = host.slice(dot + 1);
        if (host.indexOf('.') < 0) break;
      }
      return SETTINGS.enabled;
    }
    // Frames follow the page they sit in, not their own host.
    var topHost = location.hostname;
    try { if (!top) topHost = window.top.location.hostname; } catch (e) {
      try { topHost = new URL(doc.referrer).hostname; } catch (e2) {}
    }
    var on = siteChoice(topHost);
    var strength = SETTINGS.strength || 0.9;
    var knownDark = SETTINGS.nativelyDark.indexOf(location.hostname.toLowerCase().replace(/^www\./, '')) >= 0;
    // null until the page's own colors are known.
    var nativeDark = knownDark ? true : null;

    var style = doc.createElement('style');
    style.id = '__tabmap-dark';
    function css() {
      var s = strength.toFixed(3);
      // Undoes the page's filter for media: exact for all but the brightest and darkest tones.
      var flip = 'invert(1) contrast(' + (1 / Math.max(2 * strength - 1, 0.2)).toFixed(3) + ') hue-rotate(180deg)';
      return [
        'html.__tm-dark { filter: invert(' + s + ') hue-rotate(180deg) !important; min-height: 100% !important; }',
        'html.__tm-dark.__tm-clear { background-color: #fff !important; }',
        // Media keeps its real colors. Icons drawn as SVG files flip with the text around them.
        'html.__tm-dark :is(img:not([src*=".svg"]):not([src^="data:image/svg"]), video, canvas, embed, object, iframe, frame, [data-tm-bg]) { filter: ' + flip + ' !important; }',
        'html.__tm-dark [data-tm-bg] :is(img, video, canvas, embed, object, iframe, frame, [data-tm-bg]) { filter: none !important; }',
        // Full screen media is shown outside the page's filter.
        'html.__tm-dark:has(:fullscreen) { filter: none !important; }',
        'html.__tm-dark:has(:fullscreen) :is(img, video, canvas, iframe, [data-tm-bg]) { filter: none !important; }',
      ].join('\n');
    }

    function attachStyle() {
      if (style.parentNode) return;
      (doc.head || doc.documentElement).appendChild(style);
    }

    function apply() {
      var invert = on && nativeDark !== true;
      root.classList.toggle('__tm-dark', invert);
      if (invert) {
        style.textContent = css();
        attachStyle();
        var bg = getComputedStyle(root).backgroundColor;
        root.classList.toggle('__tm-clear', alpha(bg) < 0.05);
        if (doc.body) scanBackgrounds(doc.body);
      } else if (style.parentNode) {
        style.remove();
        root.classList.remove('__tm-clear');
      }
    }

    // MARK: Is the page dark by itself?

    function parse(color) {
      var m = /rgba?\(([^)]+)\)/.exec(color || '');
      if (!m) return null;
      var p = m[1].split(/[ ,\/]+/).filter(Boolean).map(parseFloat);
      return { r: p[0], g: p[1], b: p[2], a: p.length > 3 ? p[3] : 1 };
    }
    function alpha(color) { var c = parse(color); return c ? c.a : 0; }
    function luminance(c) {
      function ch(v) { v /= 255; return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4); }
      return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
    }
    // The first opaque background behind an element, or the canvas color.
    function backgroundBehind(el) {
      for (; el && el.nodeType === 1; el = el.parentElement) {
        var c = parse(getComputedStyle(el).backgroundColor);
        if (c && c.a > 0.6) return c;
      }
      var scheme = getComputedStyle(root).colorScheme || '';
      return /dark/.test(scheme) && !/light/.test(scheme) ? { r: 18, g: 18, b: 18, a: 1 } : { r: 255, g: 255, b: 255, a: 1 };
    }
    function measure() {
      if (!doc.body) return null;
      var w = innerWidth, h = innerHeight;
      if (w < 10 || h < 10) return null;
      var points = [[0.5, 0.5], [0.25, 0.3], [0.75, 0.3], [0.25, 0.75], [0.75, 0.75], [0.5, 0.12]];
      var total = 0, n = 0;
      points.forEach(function (p) {
        var el = doc.elementFromPoint(w * p[0], h * p[1]);
        if (!el) return;
        var tag = el.tagName;
        if (/^(IMG|VIDEO|CANVAS|PICTURE|IFRAME|SVG)$/i.test(tag)) el = el.parentElement;
        total += luminance(backgroundBehind(el)); n++;
      });
      var bodyBg = luminance(backgroundBehind(doc.body));
      var text = parse(getComputedStyle(doc.body).color);
      var textLight = text ? luminance(text) > 0.45 : false;
      var avg = n ? total / n : bodyBg;
      // Dark when most of what shows is dark, or the body is dark with light text.
      return avg < 0.2 || (bodyBg < 0.2 && textLight);
    }
    var reported = null;
    function check() {
      var dark = measure();
      if (dark === null) return;
      if (dark !== nativeDark) { nativeDark = dark; apply(); }
      if (top && reported !== dark) {
        reported = dark;
        post({ kind: 'native', host: location.hostname, dark: dark });
      }
    }

    // Elements whose picture is a CSS background keep its colors.
    function scanBackgrounds(scope) {
      if (!root.classList.contains('__tm-dark')) return;
      var list = scope.querySelectorAll ? scope.querySelectorAll('*') : [];
      var limit = Math.min(list.length, 4000);
      for (var i = -1; i < limit; i++) {
        var el = i < 0 ? scope : list[i];
        if (el.nodeType !== 1 || el.hasAttribute('data-tm-bg')) continue;
        var image = getComputedStyle(el).backgroundImage;
        // Small ones are icons and sprites, which read better flipped with the text.
        if (image && image !== 'none' && /url\(/.test(image) && !/svg/i.test(image) && el.clientWidth >= 64 && el.clientHeight >= 64) {
          el.setAttribute('data-tm-bg', '');
        }
      }
    }

    function post(message) {
      try { window.webkit.messageHandlers.tabmapDarkPages.postMessage(message); } catch (e) {}
    }

    var pending = null;
    function schedule(delay) {
      if (pending) return;
      pending = setTimeout(function () { pending = null; check(); }, delay);
    }

    if (top) post({ kind: 'hello' });
    apply();

    // Watch for the body and for new content with background pictures.
    var queued = [];
    var scanTimer = null;
    var themeWatch = new MutationObserver(function () { schedule(120); });
    function watchTheme(el) {
      themeWatch.observe(el, { attributes: true, attributeFilter: ['class', 'data-theme', 'data-color-mode', 'data-bs-theme', 'style'] });
    }
    watchTheme(root);
    new MutationObserver(function (records) {
      for (var i = 0; i < records.length; i++) {
        var added = records[i].addedNodes;
        for (var j = 0; j < added.length; j++) {
          var node = added[j];
          if (node === doc.body) { attachStyle(); watchTheme(node); schedule(0); }
          if (node.nodeType === 1 && queued.length < 200) queued.push(node);
        }
      }
      if (queued.length && !scanTimer) {
        scanTimer = setTimeout(function () {
          scanTimer = null;
          var nodes = queued; queued = [];
          nodes.forEach(function (n) { if (n.isConnected) scanBackgrounds(n); });
        }, 250);
      }
    }).observe(root, { childList: true, subtree: true });
    if (doc.body) watchTheme(doc.body);

    doc.addEventListener('DOMContentLoaded', function () { attachStyle(); check(); if (doc.body) scanBackgrounds(doc.body); });
    window.addEventListener('load', function () { check(); setTimeout(check, 600); setTimeout(check, 2000); });
    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', function () { schedule(100); });

    window.__tabmapDark = {
      set: function (value, s) { on = value; if (s) strength = s; apply(); relay(); },
      state: function () { return { on: on, strength: strength }; },
    };
    function relay() {
      try { for (var i = 0; i < window.frames.length; i++) window.frames[i].postMessage({ __tabmapDark: { on: on, strength: strength } }, '*'); } catch (e) {}
    }
    window.addEventListener('message', function (e) {
      var d = e.data && e.data.__tabmapDark;
      if (!d || e.source !== window.parent || top) return;
      on = d.on; strength = d.strength || strength; apply(); relay();
    });
    """#
}

// MARK: Island button

/// The moon in the address island: click flips dark pages for this site; right-click (or the arrow
/// in its menu) shows dark pages and the blue light filter together.
struct NightIslandButton: View {
    @ObservedObject private var dark = DarkPages.shared
    @ObservedObject private var blueLight = BlueLightFilter.shared
    let url: URL?
    @State private var menuShown = false

    var body: some View {
        let on = dark.isOn(for: url)
        Button { dark.toggleSite(of: url) } label: {
            Image(systemName: on ? "moon.fill" : "moon")
                .opacity(on ? 1 : 0.6)
                .overlay(alignment: .topTrailing) {
                    if blueLight.isActive {
                        Circle().fill(Color.orange).frame(width: 4, height: 4).offset(x: 3, y: -1)
                    }
                }
        }
        .overlay(SecondaryClickCatcher { menuShown.toggle() })
        .help(help(on))
        .popover(isPresented: $menuShown, arrowEdge: .bottom) {
            NightPopover(url: url)
        }
    }

    private func help(_ on: Bool) -> String {
        let site = url?.host ?? "this site"
        let action = on ? "Dark pages are on for \(site). Click to show it as the site made it."
                        : "Click to darken \(site)."
        return action + " Right-click for the blue light filter."
    }
}

private struct NightPopover: View {
    @ObservedObject private var dark = DarkPages.shared
    @ObservedObject private var blueLight = BlueLightFilter.shared
    let url: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let host = url?.host {
                Toggle("Dark pages on \(host.replacingOccurrences(of: "www.", with: ""))", isOn: Binding(
                    get: { dark.isOn(for: url) }, set: { _ in dark.toggleSite(of: url) }))
            }
            Toggle("Dark pages everywhere", isOn: $dark.enabled)
            Divider()
            Toggle("Blue light filter", isOn: Binding(get: { blueLight.isActive }, set: { blueLight.setActive($0) }))
            HStack(spacing: 8) {
                Image(systemName: "sun.max").foregroundColor(.secondary)
                Slider(value: $blueLight.strength, in: 0.1...1)
                Image(systemName: "flame").foregroundColor(.orange)
            }
            Text(blueLight.scheduleSummary)
                .font(.system(size: 11)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .padding(14)
        .frame(width: 270)
    }
}

// MARK: Settings

struct NightSettingsSection: View {
    @ObservedObject private var dark = DarkPages.shared
    @ObservedObject private var blueLight = BlueLightFilter.shared

    var body: some View {
        Section {
            Toggle("Dark pages everywhere", isOn: $dark.enabled)
            Text("Sites with a dark theme of their own use it; other pages are darkened, with pictures and video kept as they are. Click the moon in the address bar to switch a single site.")
                .font(.system(size: 11)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Darkness")
                Slider(value: $dark.strength, in: 0.8...1)
            }
            let choices = dark.sites.sorted { $0.key < $1.key }
            if !choices.isEmpty {
                ForEach(choices, id: \.key) { site, on in
                    HStack {
                        Text(site)
                        Spacer()
                        Text(on ? "Always dark" : "Never dark").foregroundColor(.secondary)
                        Button { dark.forget(site: site) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Follow the default on \(site) again")
                    }
                }
            }
        } header: {
            Text("Dark Pages")
        }
        Section {
            Toggle("Blue light filter", isOn: Binding(get: { blueLight.isActive }, set: { blueLight.setActive($0) }))
            HStack {
                Text("Warmth")
                Slider(value: $blueLight.strength, in: 0.1...1)
            }
            Picker("Turn on automatically", selection: $blueLight.scheduleKind) {
                Text("Never").tag(BlueLightFilter.ScheduleKind.off)
                Text("Sunset to sunrise").tag(BlueLightFilter.ScheduleKind.sun)
                Text("Custom hours").tag(BlueLightFilter.ScheduleKind.hours)
            }
            if blueLight.scheduleKind == .hours {
                HStack {
                    DatePicker("From", selection: blueLight.timeBinding(\.fromMinutes), displayedComponents: .hourAndMinute)
                    DatePicker("to", selection: blueLight.timeBinding(\.toMinutes), displayedComponents: .hourAndMinute)
                }
            }
            Text(blueLight.scheduleSummary)
                .font(.system(size: 11)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Blue Light Filter")
        }
    }
}
