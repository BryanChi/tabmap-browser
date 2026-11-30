import WebKit
import TabMapCore

/// Makes the install buttons on extension store pages install into Tabmap.
///
/// Seen as Safari, the stores won't install: the Chrome Web Store greys out "Add to Chrome" under a
/// "Switch to Chrome" banner, Edge Add-ons greys out "Get", and Firefox Add-ons offers "Download Firefox"
/// instead of "Add to Firefox". A script in its own content world (pages can't see or call it) turns
/// those buttons into "Add to Tabmap", and adds a floating one when it can't find them.
@MainActor
final class ExtensionStorePages: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = ExtensionStorePages()

    private static let world = WKContentWorld.world(name: "tabmap-extension-store")
    private static let handlerName = "tabmapExtensionStore"
    private static let marker = "/*tabmap-extension-store*/"

    func install(in configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        // Pages opened by a page share its controller; add the script and handler only once.
        guard !controller.userScripts.contains(where: { $0.source.hasPrefix(Self.marker) }) else { return }
        controller.addUserScript(WKUserScript(source: Self.marker + Self.script, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
        controller.addScriptMessageHandler(self, contentWorld: Self.world, name: Self.handlerName)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        // Only the stores themselves, and only for the page they are showing.
        guard message.frameInfo.isMainFrame,
              let page = message.frameInfo.request.url ?? message.webView?.url,
              let link = ExtensionStoreLink.parse(page.absoluteString),
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else {
            replyHandler(nil, "not a store page")
            return
        }
        let manager = ExtensionManager.shared
        switch kind {
        case "status":
            replyHandler(["installed": manager.isInstalled(link), "supported": ExtensionManager.isSupported], nil)
        case "install":
            Task { @MainActor in
                let added = await manager.addFromStore(link)
                replyHandler(["installed": added || manager.isInstalled(link)], nil)
            }
        default:
            replyHandler(nil, "unknown request")
        }
    }

    private static let script = #"""
    (function () {
      var host = location.hostname;
      var stores = ['chromewebstore.google.com', 'chrome.google.com', 'microsoftedge.microsoft.com', 'addons.mozilla.org'];
      if (stores.indexOf(host) < 0) return;
      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tabmapExtensionStore;
      if (!handler) return;

      function isDetailPage() {
        var p = location.pathname;
        if (host === 'addons.mozilla.org') return /\/addon\/[^\/]+/.test(p);
        return /\/detail\//.test(p) && /[a-p]{32}/.test(p);
      }

      var state = { url: null, installed: false, busy: false, supported: true };

      function label() {
        if (!state.supported) return 'Extensions need macOS 15.4';
        if (state.busy) return 'Adding to Tabmap…';
        return state.installed ? 'Update in Tabmap' : 'Add to Tabmap';
      }

      function install(event) {
        if (event) { event.preventDefault(); event.stopPropagation(); event.stopImmediatePropagation(); }
        if (state.busy || !state.supported) return;
        state.busy = true; render();
        handler.postMessage({ kind: 'install' }).then(function (r) {
          state.busy = false; state.installed = !!(r && r.installed); render();
        }, function () { state.busy = false; render(); });
      }

      // The store's own button, found by what it says.
      function storeButtons() {
        var found = [];
        var nodes = document.querySelectorAll('button, a');
        for (var i = 0; i < nodes.length; i++) {
          var n = nodes[i];
          if (n.closest('#tabmap-store-add')) continue;
          var t = (n.getAttribute('data-tabmap-store') ? n.getAttribute('data-tabmap-original') : (n.innerText || '')).trim();
          if (host === 'microsoftedge.microsoft.com' && /^(Get|Remove)$/i.test(t)) found.push(n);
          else if (/^(Add to Chrome|Remove from Chrome)$/i.test(t)) found.push(n);
          else if (host === 'addons.mozilla.org' && /Download Firefox and get the extension|Add to Firefox/i.test(t)) found.push(n);
        }
        return found;
      }

      function hookButton(b) {
        if (!b.getAttribute('data-tabmap-store')) {
          b.setAttribute('data-tabmap-store', '1');
          b.setAttribute('data-tabmap-original', (b.innerText || '').trim());
          b.addEventListener('click', install, true);
          // The store's own code may grey it out again on its next render; undo that each time.
          new MutationObserver(function () {
            if (b.disabled) b.disabled = false;
            if (b.hasAttribute('disabled')) b.removeAttribute('disabled');
            if (b.getAttribute('aria-disabled') === 'true') b.removeAttribute('aria-disabled');
            paint(b);
          }).observe(b, { attributes: true, attributeFilter: ['disabled', 'aria-disabled', 'style', 'class'] });
        }
        b.disabled = false;
        b.removeAttribute('disabled');
        b.removeAttribute('aria-disabled');
        b.style.pointerEvents = 'auto';
        b.style.opacity = '1';
        b.style.cursor = 'pointer';
        // Replace the deepest text so the store's styling stays.
        var target = b;
        while (target.children.length === 1 && target.children[0].innerText && target.children[0].innerText.trim() === (target.innerText || '').trim()) target = target.children[0];
        if (target.children.length === 0) { if (target.textContent !== label()) target.textContent = label(); }
        else if (b.innerText.trim() !== label()) b.textContent = label();
        if (b.tagName === 'A') b.removeAttribute('href');
        installStyle();
        paint(b);
      }

      // Edge greys its button with class rules (and its pages may block our stylesheet), so the colours
      // also go on the button itself, and back on whenever the store re-renders it.
      function paint(b) {
        if (host !== 'microsoftedge.microsoft.com') return;
        var want = [['transition', 'none'], ['background-color', '#0f6cbd'], ['border-color', '#0f6cbd'], ['color', '#fff'], ['opacity', '1']];
        for (var i = 0; i < want.length; i++) {
          if (b.style.getPropertyValue(want[i][0]) !== want[i][1] || b.style.getPropertyPriority(want[i][0]) !== 'important') {
            b.style.setProperty(want[i][0], want[i][1], 'important');
          }
        }
        var inner = b.querySelectorAll('*');
        for (var j = 0; j < inner.length; j++) {
          if (inner[j].style.getPropertyValue('color') !== '#fff') inner[j].style.setProperty('color', '#fff', 'important');
        }
      }

      // A stylesheet rather than inline styles, so the store's re-renders can't undo it.
      function installStyle() {
        if (document.getElementById('tabmap-store-style')) return;
        var css = '[data-tabmap-store]{opacity:1!important;pointer-events:auto!important;cursor:pointer!important;filter:none!important}';
        if (host === 'microsoftedge.microsoft.com') {
          // Edge's own button rules are specific; out-weigh them.
          var sel = 'button[data-tabmap-store][data-tabmap-store][data-tabmap-store]';
          css += sel + ',' + sel + ':disabled,' + sel + ':hover{background:#0f6cbd!important;background-color:#0f6cbd!important;border-color:#0f6cbd!important;color:#fff!important}'
               + sel + ' *{color:#fff!important}';
        }
        var style = document.createElement('style');
        style.id = 'tabmap-store-style';
        style.textContent = css;
        (document.head || document.documentElement).appendChild(style);
      }

      // "Switch to Chrome", "Incompatible with your browser" and the like no longer apply.
      var nags = /^(Switch to Chrome to install extensions and themes|Incompatible with your browser)$/i;
      function hideNags() {
        var nodes = document.querySelectorAll('div, span, p, section, aside');
        for (var i = 0; i < nodes.length; i++) {
          var n = nodes[i];
          if (n.getAttribute('data-tabmap-hidden') || n.querySelector('[data-tabmap-store]')) continue;
          var text = (n.innerText || '').replace(/\s+/g, ' ').trim();
          if (!text || text.length > 160 || !nags.test(text)) continue;
          // Widen only to small boxes that hold nothing but this message and the store's download
          // button (never to a page container whose other content just hasn't rendered yet).
          var box = n;
          for (var up = 0; up < 4; up++) {
            var parent = box.parentElement;
            if (!parent || parent === document.body || parent.childElementCount > 4) break;
            if (parent.getBoundingClientRect().height > 120) break;
            var rest = (parent.innerText || '').replace(/\s+/g, ' ').trim().replace(text, '')
              .replace(/Install Chrome|Download the new Microsoft Edge/gi, '').trim();
            if (rest.length > 0) break;
            box = parent;
          }
          box.setAttribute('data-tabmap-hidden', '1');
          box.style.setProperty('display', 'none', 'important');
        }
        // Edge's "you'll need the new Microsoft Edge" bar: close it with its own button (hiding it
        // ourselves upsets the page's layout).
        if (!state.edgeBarClosed && host === 'microsoftedge.microsoft.com') {
          var closers = document.querySelectorAll('button[aria-label]');
          for (var c = 0; c < closers.length; c++) {
            var label = closers[c].getAttribute('aria-label') || '';
            var bar = closers[c].parentElement;
            for (var u = 0; u < 4 && bar && !/new Microsoft Edge/.test(bar.innerText || ''); u++) bar = bar.parentElement;
            if (/close|dismiss/i.test(label) && bar && /new Microsoft Edge/.test(bar.innerText || '')
                && (bar.innerText || '').length < 200) {
              state.edgeBarClosed = true;
              closers[c].click();
              break;
            }
          }
        }
        // The Chrome Web Store's "Switch to Chrome?" card lives in a blank frame over the page.
        var frames = document.querySelectorAll('iframe');
        for (var f = 0; f < frames.length; f++) {
          var doc = null;
          try { doc = frames[f].contentDocument; } catch (e) {}
          var r = frames[f].getBoundingClientRect();
          var src = frames[f].getAttribute('src') || '';
          var promo = (doc && doc.body && /Switch to Chrome/.test(doc.body.innerText || ''))
            || (host === 'chromewebstore.google.com' && (src === '' || src === 'about:blank')
                && r.top < 160 && r.width > 0 && r.width <= 480 && r.height > 0 && r.height <= 320);
          if (promo && !frames[f].getAttribute('data-tabmap-hidden')) {
            frames[f].setAttribute('data-tabmap-hidden', '1');
            frames[f].style.setProperty('display', 'none', 'important');
          }
        }
        // The Chrome Web Store's "Switch to Chrome?" card: answer "No thanks" once.
        if (!state.declined) {
          var buttons = document.querySelectorAll('button');
          for (var j = 0; j < buttons.length; j++) {
            var b = buttons[j];
            if ((b.innerText || '').trim() !== 'No thanks') continue;
            var card = b.parentElement;
            for (var k = 0; k < 6 && card && !/Switch to Chrome\?/.test(card.innerText || ''); k++) card = card.parentElement;
            if (card && /Switch to Chrome\?/.test(card.innerText || '')) {
              state.declined = true;
              b.click();
              card.setAttribute('data-tabmap-hidden', '1');
              card.style.setProperty('display', 'none', 'important');
              break;
            }
          }
        }
      }

      function floating(show) {
        var el = document.getElementById('tabmap-store-add');
        if (!show) { if (el) el.remove(); return; }
        if (!el) {
          el = document.createElement('div');
          el.id = 'tabmap-store-add';
          el.innerHTML = '<button type="button"></button>';
          el.style.cssText = 'position:fixed;right:24px;bottom:24px;z-index:2147483647;';
          var btn = el.firstChild;
          btn.style.cssText = 'font:600 14px -apple-system,system-ui,sans-serif;color:#fff;background:#0a84ff;border:0;border-radius:20px;padding:10px 18px;box-shadow:0 6px 20px rgba(0,0,0,.25);cursor:pointer;';
          btn.addEventListener('click', install, true);
          document.documentElement.appendChild(el);
        }
        if (el.firstChild.textContent !== label()) el.firstChild.textContent = label();
      }

      function render() {
        if (!isDetailPage()) { floating(false); return; }
        var buttons = storeButtons();
        buttons.forEach(hookButton);
        hideNags();
        // The store's own button becomes ours; the floating one is only for when it can't be found.
        floating(buttons.length === 0);
      }

      function check() {
        if (location.href === state.url) { render(); return; }
        state.url = location.href;
        state.installed = false; state.busy = false;
        if (!isDetailPage()) { render(); return; }
        handler.postMessage({ kind: 'status' }).then(function (r) {
          state.installed = !!(r && r.installed);
          state.supported = !(r && r.supported === false);
          render();
        }, function () { render(); });
        render();
      }

      check();
      // The stores are single-page apps: follow page changes and re-rendered buttons.
      var pending = false;
      new MutationObserver(function () {
        if (pending) return;
        pending = true;
        setTimeout(function () { pending = false; check(); }, 250);
      }).observe(document.documentElement, { childList: true, subtree: true });
    })();
    """#
}
