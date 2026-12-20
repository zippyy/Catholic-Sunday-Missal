import Foundation
import Combine
import WebKit

/// Loads the publisher's page on-device. The IPA contains no lectionary text.
/// WebKit handles its own HTTP cache according to publisher cache directives.
@MainActor
final class ReadingsLoader: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var sections: [(String, String)] = []
    @Published private(set) var celebration: String?
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published private(set) var revision = 0

    private var webView: WKWebView?
    private var watchdog: Task<Void, Never>?
    private var requestedURL: URL?
    // A small, process-only cache of already displayed readings; never written to disk.
    private var sessionCache: [URL: (sections: [(String, String)], celebration: String?, expires: Date)] = [:]
    private var cacheExpiry: Date?
    private var recentURLs: [URL] = []

    func load(_ url: URL, retry: Bool = false) {
        watchdog?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        requestedURL = url
        cacheExpiry = nil
        sections = []
        celebration = nil
        error = nil
        revision += 1

        if !retry, let cached = sessionCache[url], cached.expires > Date() {
            sections = cached.sections
            celebration = cached.celebration
            isLoading = false
            return
        }

        isLoading = true
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = self
        webView = web
        web.load(URLRequest(url: url, cachePolicy: retry ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy, timeoutInterval: 30))
        watchdog = Task { [weak self, weak web] in
            try? await Task.sleep(nanoseconds: 40_000_000_000)
            guard !Task.isCancelled, let self, let web, self.webView === web else { return }
            self.fail("The publisher did not respond in time. Please try again.")
        }
    }

    // Verified against the USCCB daily-reading DOM: each .b-verse contains
    // header.content-header (h3.name + p.address), then the reading body.
    // Bound every extraction to that block and stop at the next content header.
    static let extractionScript = #"""
    (() => {
      const clean = value => value.replace(/\u00a0/g, ' ')
        .split('\n').map(line => line.replace(/[ \t]+/g, ' ').trim())
        .join('\n').replace(/\n{3,}/g, '\n\n').trim();
      const name = value => clean(value).replace(/\s+/g, ' ');
      const kind = title => {
        if (/^(?:Reading (?:1|I)|First Reading)$/i.test(title)) return 'first';
        if (/^(?:Reading (?:2|II)|Second Reading)$/i.test(title)) return 'second';
        if (/^Responsorial Psalm$/i.test(title)) return 'psalm';
        if (/^(?:Alleluia|Gospel Acclamation|Verse Before the Gospel)$/i.test(title)) return 'acclamation';
        if (/^Gospel$/i.test(title)) return 'gospel';
        return 'other';
      };
      // textContent alone loses explicit BRs; innerText can disappear on an
      // off-screen WebView. Walk the DOM and preserve verse/paragraph breaks.
      const read = node => {
        if (node.nodeType === 3) return node.nodeValue || '';
        if (node.nodeType !== 1) return '';
        if (node.matches('script,style,nav,button,form,[hidden],[aria-hidden="true"]')) return '';
        if (node.tagName === 'BR') return '\n';
        const value = Array.from(node.childNodes, read).join('');
        return /^(P|DIV|H[1-6]|LI|BLOCKQUOTE)$/.test(node.tagName) ? '\n' + value + '\n' : value;
      };
      const sections = [];
      for (const block of document.querySelectorAll('.b-verse')) {
        for (const header of block.querySelectorAll('header.content-header')) {
          const heading = header.querySelector('h3.name, h2, h3, h4');
          if (!heading) continue;
          const title = name(heading.textContent || '');
          if (!title) continue;
          const citation = name(header.querySelector('.address')?.textContent || '');
          let body = '';
          for (let sibling = header.nextSibling; sibling; sibling = sibling.nextSibling) {
            if (sibling.nodeType === 1 && sibling.matches('header.content-header')) break;
            body += read(sibling);
          }
          body = clean(body);
          if (!body) continue;
          sections.push({title, kind: kind(title), body: [citation, body].filter(Boolean).join('\n\n')});
        }
      }
      return {
        celebration: name(document.querySelector('.b-lectionary h2')?.textContent || ''),
        date: document.querySelector('.b-pager .current time')?.getAttribute('datetime') || '',
        sections
      };
    })()
    """#

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView else { return }
        webView.evaluateJavaScript(Self.extractionScript) { [weak self, weak webView] result, error in
            Task { @MainActor in
                guard let self, let webView, self.webView === webView else { return }
                if let error { self.fail(error.localizedDescription); return }
                guard let result = result as? [String: Any],
                      let raw = result["sections"] as? [[String: String]] else {
                    self.fail("Unable to parse the publisher's reading page.")
                    return
                }
                let kinds = Set(raw.compactMap { $0["kind"] })
                guard kinds.isSuperset(of: ["first", "psalm", "second", "gospel"]) else {
                    self.fail("The publisher did not return a complete Sunday reading page. Please try again.")
                    return
                }
                guard let url = self.requestedURL else { return }
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
                formatter.dateFormat = "MMddyy"
                let requestedDate = formatter.date(from: url.deletingPathExtension().lastPathComponent)
                formatter.dateFormat = "yyyy-MM-dd"
                if let requestedDate, let returnedDate = result["date"] as? String,
                   !returnedDate.isEmpty, returnedDate != formatter.string(from: requestedDate) {
                    self.fail("The publisher returned readings for a different date. Please try again.")
                    return
                }
                self.sections = raw.compactMap { item in
                    guard let title = item["title"], let body = item["body"], !body.isEmpty else { return nil }
                    return (title, body)
                }
                let title = result["celebration"] as? String
                self.celebration = title?.isEmpty == false ? title : nil
                self.sessionCache.removeValue(forKey: url)
                self.recentURLs.removeAll { $0 == url }
                if let expires = self.cacheExpiry, expires > Date() {
                    self.sessionCache[url] = (self.sections, self.celebration, expires)
                    self.recentURLs.append(url)
                    if self.recentURLs.count > 8 {
                        self.sessionCache.removeValue(forKey: self.recentURLs.removeFirst())
                    }
                }
                self.finish()
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if self.webView === webView, navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse {
            if response.statusCode >= 400 {
                decisionHandler(.cancel)
                fail("The publisher returned HTTP \(response.statusCode). Please try again later.")
                return
            }
            // Only keep parsed pages across date changes when the publisher
            // explicitly permits a fresh cache lifetime. Respect no-store/no-cache.
            let directives = (response.value(forHTTPHeaderField: "Cache-Control") ?? "")
                .lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if !directives.contains(where: { $0.hasPrefix("no-store") || $0.hasPrefix("no-cache") }),
               let maxAge = directives.first(where: { $0.hasPrefix("max-age=") }),
               let seconds = Double(maxAge.dropFirst("max-age=".count)) {
                let age = Double(response.value(forHTTPHeaderField: "Age") ?? "") ?? 0
                cacheExpiry = Date().addingTimeInterval(max(0, min(900, seconds - age)))
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail(error.localizedDescription) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if self.webView === webView { fail(error.localizedDescription) }
    }

    private func fail(_ message: String) {
        error = message
        finish()
    }

    private func finish() {
        watchdog?.cancel()
        watchdog = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        isLoading = false
        revision += 1
    }
}
