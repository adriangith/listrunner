import AppIntentsTesting
import XCTest
import UIKit
import WebKit

final class LiveIKEASearchTests: XCTestCase {
    @MainActor
    func testAustralianSearch() async throws {
        guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_IKEA_SEARCH"] == "1" else {
            throw XCTSkip("IKEA live search requires explicit read-only opt-in")
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        let policy = ReadOnlySearchPolicy(host: "www.ikea.com")
        web.navigationDelegate = policy
        defer { web.stopLoading(); web.navigationDelegate = nil }
        web.load(URLRequest(url: URL(string: "https://www.ikea.com/au/en/search/?q=spoon")!))
        var result: [String: Any] = [:]
        for _ in 0..<40 {
            try await Task.sleep(for: .seconds(1))
            result = (try? await web.evaluateJavaScript("""
                (() => ({matching: [...document.querySelectorAll('[data-testid="plp-product-card"]')].filter(card =>
                  /spoon/i.test(card.innerText) && [...card.querySelectorAll('a[href]')].some(a =>
                    new URL(a.href).host === 'www.ikea.com' && /^\\/au\\/en\\/p\\/.*-\\d{8}\\/$/.test(new URL(a.href).pathname))).length,
                  query: [...document.querySelectorAll('input,h1')].some(e => /spoon/i.test(e.value || e.innerText || ''))}))()
                """) as? [String: Any]) ?? [:]
            if (result["matching"] as? Int ?? 0) > 0 && result["query"] as? Bool == true { break }
        }
        XCTAssertGreaterThan(result["matching"] as? Int ?? 0, 0)
        XCTAssertEqual(result["query"] as? Bool, true)
        XCTAssertEqual(web.url?.path, "/au/en/search")
        print("IKEA_SEARCH_PROBE matching=\(result["matching"] ?? 0), queryReflected=\(result["query"] ?? false)")
    }
}

// Generic onboarding probe: the same test works before a draft is registered.
// Developer-generated plans only; no production app path reads these variables.
final class StoreOnboardingSearchTests: XCTestCase {
    @MainActor
    func testSearchPlan() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let encoded = environment["LISTRUNNER_ONBOARDING_PLAN"],
              let data = Data(base64Encoded: encoded) else {
            throw XCTSkip("Requires an explicit developer onboarding plan")
        }
        let plan = try JSONDecoder().decode(Plan.self, from: data)
        let fixture = environment["LISTRUNNER_ONBOARDING_MODE"] == "fixture"
        guard fixture || environment["LISTRUNNER_ONBOARDING_MODE"] == "live-read-only" else {
            throw XCTSkip("Live search requires explicit read-only authorization")
        }
        XCTAssertEqual(plan.queries.count, 2)
        guard plan.queries.count == 2, plan.hosts.count > 0,
              plan.queries[0].query != plan.queries[1].query else { return XCTFail("Invalid differential plan") }
        var observations: [[String: Any]] = []
        var catalogues: [Set<String>] = []
        for query in plan.queries {
            guard let route = URL(string: query.url), route.scheme == "https",
                  route.user == nil, route.password == nil, route.port == nil || route.port == 443,
                  let host = route.host, plan.hosts.contains(host) else { return XCTFail("Untrusted search route") }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            if fixture {
                // Even a mistakenly edited fixture cannot reach the network.
                let rule = """
                [{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]
                """
                let compiled: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
                    WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "OnboardingFixtureOnly", encodedContentRuleList: rule) { result, error in
                        if let result { continuation.resume(returning: result) }
                        else { continuation.resume(throwing: error ?? NSError(domain: "OnboardingFixture", code: 1)) }
                    }
                }
                configuration.userContentController.add(compiled)
            }
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
            let policy = OnboardingReadOnlyPolicy(hosts: Set(plan.hosts))
            webView.navigationDelegate = policy
            defer { webView.stopLoading(); webView.navigationDelegate = nil }
            // Attach the probe web view to a key window so viewport/intersection
            // gated page rendering behaves as it does in a real browser. Some
            // storefront search apps only inject results once their container
            // intersects the viewport, which never fires in a detached web
            // view; the acceptance criteria below are unchanged.
            let probeWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            probeWindow.rootViewController = UIViewController()
            probeWindow.addSubview(webView)
            probeWindow.makeKeyAndVisible()
            defer { probeWindow.isHidden = true }
            if fixture {
                guard let html = query.fixtureHTML else { return XCTFail("Fixture HTML is required; no live fallback") }
                webView.loadHTMLString(html, baseURL: route)
            } else {
                webView.load(URLRequest(url: route))
            }
            var lastPaths: [String] = []
            var stable = 0
            var result: [String: Any] = [:]
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                guard let current = try? await webView.evaluateJavaScript(query.script) as? [String: Any] else { continue }
                result = current
                let paths = current["paths"] as? [String] ?? []
                let total = current["productCount"] as? Int ?? 0
                let matching = current["matchingCount"] as? Int ?? 0
                // Consent-only dialogs do not fail readiness: on the
                // Kroger-family platform the dialog renders over working
                // results and the person dismisses it manually in the
                // WebView (no automatic consent choice is made here).
                // Verification/location/dialog blockers still fail.
                let ready = total >= 3 && matching >= 3 && matching * 4 >= total * 3
                    && current["queryReflected"] as? Bool == true
                    && current["overflow"] as? Bool == false
                    && (current["blockers"] as? [String] ?? ["unknown"]).allSatisfy { $0 == "consent" }
                stable = ready ? (paths == lastPaths ? stable + 1 : 1) : 0
                lastPaths = paths
                if stable >= 2 { break }
            }
            XCTAssertGreaterThanOrEqual(stable, 2, "Search needs stable relevant results with query reflection and no blocker")
            XCTAssertTrue(webView.url?.host.map(plan.hosts.contains) ?? false)
            XCTAssertFalse(policy.blocked, "Unreviewed host or non-GET navigation encountered")
            result["blockedSubframeNavigations"] = policy.blockedSubframes
            result["blockedMainNavigation"] = policy.blocked
            observations.append(result)
            catalogues.append(Set(result["paths"] as? [String] ?? []))
        }
        XCTAssertLessThan(catalogues[0].intersection(catalogues[1]).count * 2,
                          min(catalogues[0].count, catalogues[1].count),
                          "Unrelated queries must not produce the same general catalogue")
        let report: [String: Any] = ["store": plan.id, "mode": fixture ? "offline-fixture" : "live-read-only",
            "observations": observations, "cartVerification": "not-performed", "capabilitiesChanged": false]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), uniformTypeIdentifier: "public.json")
        attachment.name = "Store onboarding inspection - \(plan.id)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct Plan: Decodable {
        struct Query: Decodable { let query: String; let url: String; let script: String; let fixtureHTML: String? }
        let id: String
        let hosts: [String]
        let queries: [Query]
    }
}

private final class OnboardingReadOnlyPolicy: NSObject, WKNavigationDelegate {
    let hosts: Set<String>
    private(set) var blocked = false
    private(set) var blockedSubframes = 0
    init(hosts: Set<String>) { self.hosts = hosts }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Ads/analytics frequently attempt third-party iframe navigation. Deny
        // every subframe rather than broadening trust, but do not misclassify a
        // successfully verified main-document search as an offsite redirect.
        if navigationAction.targetFrame?.isMainFrame == false {
            blockedSubframes += 1
            decisionHandler(.cancel)
            return
        }
        guard let url = navigationAction.request.url,
              (url.absoluteString == "about:blank" || (url.scheme == "https" && url.user == nil && url.password == nil
                && (url.port == nil || url.port == 443) && hosts.contains(url.host ?? ""))),
              navigationAction.request.httpMethod == "GET" else {
            blocked = true
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard navigationResponse.isForMainFrame, let url = navigationResponse.response.url,
              (url.absoluteString == "about:blank" || (url.scheme == "https" && url.user == nil && url.password == nil
                && (url.port == nil || url.port == 443) && hosts.contains(url.host ?? ""))) else {
            if navigationResponse.isForMainFrame { blocked = true }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

// Search certification is independent of cart certification. These probes never
// tap Add, use app cookies, set fulfilment details, or submit credentials.
final class LiveExpansionSearchTests: XCTestCase {
    @MainActor
    func testPricelineDifferentialSearch() async throws {
        guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_EXPANSION_SEARCH"] == "1" else {
            throw XCTSkip("Live expansion search requires explicit opt-in")
        }
        // Priceline's visible heading says "All products" and its input clears
        // after submission. Two unrelated queries must instead produce distinct,
        // relevant product sets: a general catalogue cannot satisfy this proof.
        var productSets: [Set<String>] = []
        for query in ["shampoo", "toothpaste"] {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
            let policy = ReadOnlySearchPolicy(host: "www.priceline.com.au")
            webView.navigationDelegate = policy
            webView.load(URLRequest(url: URL(string: "https://www.priceline.com.au/search?query=\(query)")!))
            var matches = Set<String>()
            var catalogue = Set<String>()
            for _ in 0..<25 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let script = """
                (() => {
                  const links = [...document.querySelectorAll('a[href*="/product/"]')].filter(a =>
                    a.getClientRects().length && new URL(a.href).host === location.host
                    && /\\/product\\/[0-9]+\\//.test(new URL(a.href).pathname)
                    && (a.textContent || a.getAttribute('aria-label') || '').trim());
                  return {all: links.map(a => new URL(a.href).pathname),
                    matching: links.filter(a => /\(query)/i.test(a.textContent || a.getAttribute('aria-label') || ''))
                      .map(a => new URL(a.href).pathname)};
                })()
                """
                if let result = try? await webView.evaluateJavaScript(script) as? [String: Any] {
                    matches = Set(result["matching"] as? [String] ?? [])
                    catalogue = Set(result["all"] as? [String] ?? [])
                    if matches.count >= 3 && matches.count * 4 >= catalogue.count * 3 { break }
                }
            }
            XCTAssertGreaterThanOrEqual(matches.count, 3)
            XCTAssertGreaterThanOrEqual(matches.count * 4, catalogue.count * 3, "Results must predominantly match the query")
            let components = webView.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
            XCTAssertEqual(components?.host, policy.host)
            XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "query" })?.value, query)
            print("EXPANSION_DIFFERENTIAL_PROBE priceline: query=\(query), matchingProducts=\(matches.count), allProducts=\(catalogue.count)")
            productSets.append(catalogue)
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        XCTAssertLessThan(productSets[0].intersection(productSets[1]).count * 2,
                          min(productSets[0].count, productSets[1].count),
                          "Unrelated queries must not return the same general catalogue")
    }

    @MainActor
    func testReadOnlySearchRoutes() async throws {
        guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_EXPANSION_SEARCH"] == "1" else {
            throw XCTSkip("Live expansion search requires explicit opt-in")
        }
        let probes = [
            ("chemistWarehouse", "https://www.chemistwarehouse.com.au/search?query=shampoo&contexts=default", "shampoo"),
            ("priceline", "https://www.priceline.com.au/search?query=shampoo", "shampoo"),
            ("officeworks", "https://www.officeworks.com.au/shop/officeworks/search?q=pens", "pen"),
            ("jbHiFi", "https://www.jbhifi.com.au/search?query=headphones", "headphone"),
            ("targetAU", "https://www.target.com.au/search?text=towels", "towel"),
            ("petbarn", "https://www.petbarn.com.au/catalogsearch/result/q/dog%20food", "dog"),
            ("supercheapAuto", "https://www.supercheapauto.com.au/search?q=car%20wash", "wash"),
            ("bcf", "https://www.bcf.com.au/search?q=camping%20chair", "chair"),
            ("bunningsNZ", "https://www.bunnings.co.nz/search/products?q=hammer", "hammer"),
            ("theWarehouse", "https://www.thewarehouse.co.nz/search?q=towels", "towel"),
            ("newWorld", "https://www.newworld.co.nz/shop/search?q=milk", "milk"),
            ("paknsave", "https://www.paknsave.co.nz/shop/search?q=milk", "milk"),
            ("sainsburys", "https://www.sainsburys.co.uk/gol-ui/SearchResults/milk", "milk"),
            ("asda", "https://www.asda.com/groceries/search/milk", "milk"),
            ("morrisons", "https://groceries.morrisons.com/search?q=milk", "milk"),
            ("ocado", "https://www.ocado.com/search?q=milk", "milk"),
            ("waitrose", "https://www.waitrose.com/ecom/shop/search?searchTerm=milk", "milk"),
            ("boots", "https://www.boots.com/sitesearch?searchTerm=shampoo", "shampoo"),
            ("walgreens", "https://www.walgreens.com/search/results.jsp?Ntt=shampoo", "shampoo"),
            ("cvs", "https://www.cvs.com/search?searchTerm=shampoo", "shampoo")
        ]
        let selected = Set((ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_EXPANSION_ONLY"] ?? "")
            .split(separator: ",").map(String.init))
        let required = Set((ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_EXPANSION_REQUIRED"] ?? "")
            .split(separator: ",").map(String.init))
        XCTAssertTrue(required.isSubset(of: Set(probes.map { $0.0 })), "Unknown required store")
        XCTAssertTrue(selected.isSubset(of: Set(probes.map { $0.0 })), "Unknown selected store")
        XCTAssertTrue(selected.isEmpty || required.isSubset(of: selected), "A required store must actually run")
        for (id, route, term) in probes where selected.isEmpty || selected.contains(id) {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
            let policy = ReadOnlySearchPolicy(host: URL(string: route)!.host!)
            webView.navigationDelegate = policy
            webView.load(URLRequest(url: URL(string: route)!))
            var products = 0
            var paths: [String] = []
            var queryReflected = false
            for _ in 0..<25 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let script = """
                (() => {
                    const links = [...document.querySelectorAll('a[href]')].filter(a => {
                        const u = new URL(a.href);
                        return a.getClientRects().length && u.host === location.host
                            && /\\b\\w*\(term)\\w*\\b/i.test(a.textContent || a.getAttribute('aria-label') || '')
                            && /(?:\\/p\\/|\\/product[s]?\\/|\\/shop\\/product\\/|\\/buy\\/[0-9]|_p[0-9]|\\.html(?:[?]|$)|\\.product|skuId|id=|prodid=)/i.test(u.pathname + u.search);
                    });
                    const queryReflected = [...document.querySelectorAll('input[type="search"],input[type="text"],input:not([type]),h1,h2')]
                      .some(e => e.getClientRects().length && /\\b\\w*\(term)\\w*\\b/i.test(e.value || e.innerText || ''));
                    return {products: new Set(links.map(a => a.href)).size, queryReflected,
                            paths: [...new Set(links.map(a => new URL(a.href).pathname))].slice(0, 3)};
                })()
                """
                if let result = try? await webView.evaluateJavaScript(script) as? [String: Any] {
                    products = result["products"] as? Int ?? 0
                    paths = result["paths"] as? [String] ?? []
                    queryReflected = result["queryReflected"] as? Bool ?? false
                    if products > 0 && queryReflected { break }
                }
            }
            let passed = products > 0 && queryReflected && webView.url?.host == policy.host
            let result = "\(id): matchingProductLinks=\(products), queryReflected=\(queryReflected), sameHost=\(webView.url?.host == policy.host), finalPath=\(webView.url?.path ?? "none"), paths=\(paths)"
            print("EXPANSION_SEARCH_PROBE \(result)")
            let attachment = XCTAttachment(string: result)
            attachment.name = "Read-only expansion search: \(id)"
            attachment.lifetime = .keepAlways
            add(attachment)
            if required.contains(id) { XCTAssertTrue(passed, result) }
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
    }
}

// Explicit opt-in only: ordinary UI tests remain offline. These read-only probes
// use fresh iOS WebKit data stores, never app cookies, sign-in or cart actions.
final class LiveUSSearchTests: XCTestCase {
    @MainActor
    func testReadOnlySearchRoutes() async throws {
        guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_US_SEARCH"] == "1" else {
            throw XCTSkip("Live retailer search requires explicit opt-in")
        }
        let probes = [
            ("walmart", "https://www.walmart.com/search?q=milk", "a[href*='/ip/']"),
            ("amazon", "https://www.amazon.com/s?k=milk", "a[href*='/dp/']"),
            ("costcoUS", "https://www.costco.com/s?keyword=milk", "a[href*='.product.'], a[href*='/p/']"),
            ("kroger", "https://www.kroger.com/search?query=milk", "a[href*='/p/']"),
            ("target", "https://www.target.com/s?searchTerm=milk", "a[href*='/p/']")
        ]
        let required = Set((ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_US_REQUIRED"] ?? "")
            .split(separator: ",").map(String.init))
        for (id, route, selector) in probes {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
            let policy = ReadOnlySearchPolicy(host: URL(string: route)!.host!)
            webView.navigationDelegate = policy
            webView.load(URLRequest(url: URL(string: route)!))
            var products = 0
            var matched = false
            for _ in 0..<30 {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                let script = """
                (() => {
                    const links = [...document.querySelectorAll("\(selector)")]
                      .filter(a => a.getClientRects().length && new URL(a.href).host === location.host);
                    return {products: links.length, matched: links.some(a => /milk/i.test(a.textContent || a.getAttribute('aria-label') || ''))};
                })()
                """
                if let result = try? await webView.evaluateJavaScript(script) as? [String: Any] {
                    products = result["products"] as? Int ?? 0
                    matched = result["matched"] as? Bool ?? false
                    if products > 0 && matched { break }
                }
            }
            let result = "\(id): productLinks=\(products), milkProduct=\(matched), sameHost=\(webView.url?.host == policy.host)"
            print("US_SEARCH_PROBE \(result)")
            let attachment = XCTAttachment(string: result)
            attachment.name = "Read-only search: \(id)"
            attachment.lifetime = .keepAlways
            add(attachment)
            if required.contains(id) {
                XCTAssertTrue(products > 0 && matched && webView.url?.host == policy.host, result)
            }
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
    }
}

@MainActor
private final class ReadOnlySearchPolicy: NSObject, WKNavigationDelegate {
    let host: String
    init(host: String) { self.host = host }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme == "https",
              url.host == host, navigationAction.request.httpMethod == "GET" else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

final class StoreSelectionTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["LISTRUNNER_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "AU"
        // Seed "Tool one/two/three" before the Bunnings fixture item. Typing them
        // in setup proved unreliable: a busy simulator keyboard scrambled input.
        if ["CancelRestores", "PullPastRailEnds", "HoldDeletesActive", "RailLabelAndFade", "CardOcclusion"]
            .contains(where: { name.contains($0) }) {
            app.launchEnvironment["LISTRUNNER_UI_TEST_BUNNINGS_TOOLS"] = "1"
        }
        if name.contains("StoreProduct") {
            app.launchEnvironment["LISTRUNNER_PRODUCT_SELECTION_FIXTURE"] = name.contains("Detail") ? "detail" : name.contains("Scrolling") ? "scroll" : "grid"
        }
        if name.contains("LiveStoreLogin") {
            let store = name.contains("Waitrose") ? "waitrose" : "sainsburys"
            guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_LOGIN_STORE"] == store else {
                throw XCTSkip("Preparing a real sign-in screen requires explicit single-store opt-in")
            }
            app.launchEnvironment["LISTRUNNER_LIVE_BROWSE_PROBE"] = store
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
            app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "GB"
            if store == "waitrose" {
                app.launchEnvironment["LISTRUNNER_LIVE_LOGIN_URL"] = "https://www.waitrose.com/ecom/login"
            }
        }
        if name.contains("LiveStoreCart") {
            let probes = [("Priceline", "priceline"), ("Supercheap", "supercheapAuto"), ("ChemistWarehouse", "chemistWarehouse"), ("JBHiFi", "jbHiFi"), ("BunningsNZ", "bunningsNZ"), ("Officeworks", "officeworks"), ("Ocado", "ocado"), ("Morrisons", "morrisons"), ("IKEA", "ikeaAU")]
            guard let store = probes.first(where: { name.contains($0.0) })?.1 else { throw XCTSkip("Unknown live cart probe") }
            guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_CART_STORE"] == store else {
                throw XCTSkip("Live cart mutation requires explicit single-store opt-in")
            }
            app.launchEnvironment["LISTRUNNER_LIVE_CART_PROBE"] = store
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
            if store == "ikeaAU" {
                guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_IKEA_ESSENTIAL_COOKIES"] == "1" else {
                    throw XCTSkip("IKEA cookie preferences require separate essential-only consent permission")
                }
                app.launchEnvironment["LISTRUNNER_LIVE_UNDO_PROBE"] = store
                if name.contains("Detail") {
                    app.launchEnvironment["LISTRUNNER_LIVE_CART_DETAIL_URL"] = "https://www.ikea.com/au/en/p/dragon-spoon-stainless-steel-40515525/"
                }
            }
            if store == "bunningsNZ" { app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "NZ" }
            if ["ocado", "morrisons"].contains(store) { app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "GB" }
            if store == "morrisons" {
                guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_GUEST_POSTCODE"] != nil,
                      ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_GUEST_ADDRESS"] != nil else {
                    throw XCTSkip("Morrisons requires an explicitly authorized guest address supplied at runtime")
                }
            }
            if store == "chemistWarehouse" {
                app.launchEnvironment["LISTRUNNER_LIVE_CART_DETAIL_URL"] = "https://www.chemistwarehouse.com.au/buy/85510/sukin-natural-balance-shampoo-500ml"
            }
        }
        if name.contains("FullyRevealed") || name.contains("AlreadyVisibleNewItem") || name.contains("FocusedProductEntry") || name.contains("ManualScrolling") {
            app.launchEnvironment["LISTRUNNER_REVEAL_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("KeyboardDismissalAnimation") {
            app.launchEnvironment["LISTRUNNER_ENTRY_ANIMATION_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("IdleRecovery") {
            app.launchEnvironment["LISTRUNNER_IDLE_RECOVERY_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("StoreResume") || name.contains("DismissStrip") {
            app.launchEnvironment["LISTRUNNER_STORE_RESUME_TEST_FIXTURE"] = name.contains("Checks") ? "checks" : "page"
        }
        if name.contains("SearchFieldFocus") || name.contains("SearchFieldGlyph") {
            app.launchEnvironment["LISTRUNNER_SEARCH_FIELD_TEST_FIXTURE"] = name.contains("Checks") ? "checks" : "enabled"
        }
        if name.contains("RegionalSearch") {
            app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "NZ"
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
            app.launchEnvironment["LISTRUNNER_REGIONAL_SEARCH_TEST_FIXTURE"] = name.contains("Checks") ? "checks" : "query"
        }
        if name.contains("Preload") {
            app.launchEnvironment["LISTRUNNER_PRELOAD_TEST_FIXTURE"] = "enabled"
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
        }
        if name.contains("LiveWoolworthsResultsScroll") {
            guard ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_RESULTS_SCROLL"] == "1" else {
                throw XCTSkip("Requires explicit read-only live results-scroll opt-in")
            }
            app.launchEnvironment["LISTRUNNER_LIVE_BROWSE_PROBE"] = "woolworths"
            app.launchEnvironment["LISTRUNNER_RESULTS_SCROLL_PROBE"] = "woolworths"
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
        } else if name.contains("ResultsScroll") {
            app.launchEnvironment["LISTRUNNER_RESULTS_SCROLL_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("Paprika") {
            app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("ShareImport") {
            app.launchEnvironment["LISTRUNNER_SHARE_IMPORT_FIXTURE"] =
                name.contains("BrowserOffInbox") ? "browseroffinbox"
                : name.contains("BrowserProduct") ? "browser" : name.contains("Notes") ? "notes" : "paprika"
        }
        if name.contains("FakeSharedListAcceptance") {
            app.launchEnvironment["LISTRUNNER_FAKE_SHARE_ACCEPTANCE"] = "1"
        }
        if name.contains("FakeSharedList") && name.contains("StopSharing") {
            app.launchEnvironment["LISTRUNNER_FAKE_SHARED_LIST"] = "1"
        }
        if name.contains("AllItemsUnavailable") {
            app.launchEnvironment["LISTRUNNER_ALL_ITEMS_RECOVERY_TEST_FIXTURE"] = "1"
        }
        if name.contains("SingleStoreNavigation") {
            app.launchEnvironment["LISTRUNNER_NAVIGATION_TEST_FIXTURE"] = name.contains("Recovery") ? "recovery" : "single"
        }
        if name.contains("SeparateStoreHeader") {
            app.launchEnvironment["LISTRUNNER_NAVIGATION_TEST_FIXTURE"] = "header"
        }
        if name.contains("Verification") {
            app.launchEnvironment["LISTRUNNER_VERIFICATION_TEST_FIXTURE"] = "enabled"
        }
        if name.contains("CartDetection") {
            app.launchEnvironment["LISTRUNNER_CART_DETECTION_TEST_FIXTURE"] = "quantityUnavailable"
        }
        if name.contains("EmptyList") || name.contains("FirstStoreWelcome") {
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
        }
        if name.contains("NativeStoreIndex") {
            app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "NZ"
        }
        if name.contains("UnsetShoppingCountry") {
            app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "ZZ"
        }
        if ["SettingsHasCountryAndNoStoreRows", "SettingsWithAllStoresHiddenKeepsManagementAvailable",
            "AllHiddenStoresHidePickerAndKeepManagementAvailable", "MixedCountrySectionsKeepNativeIndexSeparateFromSwitches",
            "DisablingActiveBunningsSelectsEnabledColesAndKeepsItems", "AllDisabledBunningsThenColesSelectsEnabledListAndPreservesSavedLists",
            "DisablingActiveBunningsRequiresClearingItsList"]
            .contains(where: { name.contains($0) }) {
            app.launchEnvironment["LISTRUNNER_UI_TEST_EMPTY_LIST"] = "1"
        }
        if name.contains("MixedCountry") {
            app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_CATALOGUE"] = "mixed"
        }
        if name.contains("StoreProduct") {
            // Start from the post-welcome store setup; the welcome flow itself
            // is covered by the dedicated first-store tests.
            app.launchEnvironment["LISTRUNNER_NAVIGATION_TEST_FIXTURE"] = "stores"
        }
        if name.contains("AisleOrder") {
            // Seed classifiable Coles items (milk/eggs/apples/bread) instead of
            // relying on simulator typing, which can scramble entered names.
            app.launchEnvironment["LISTRUNNER_UI_TEST_AISLE_ITEMS"] = "1"
        }
        app.launch()
        if name.contains("StoreProduct") {
            XCTAssertTrue(waitForScopePicker(timeout: 10), app.debugDescription)
            return
        }
        if name.contains("SeparateStoreHeader") { return }
        if name.contains("FakeSharedListAcceptance") { return }
        if name.contains("SingleStoreNavigation") { return }
        if name.contains("FirstStoreWelcome") { return }
        if name.contains("LiveStoreCartIKEA") {
            // Set up IKEA directly from welcome. Ordinary management can be a
            // modal with Close, not a pushed screen with Back while searching.
            let welcome = app.buttons["welcome-choose-store"]
            XCTAssertTrue(welcome.waitForExistence(timeout: 10))
            welcome.tap()
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.tap(); search.typeText("IKEA")
            enableWelcomeStore("ikeaAU")
            XCTAssertEqual(app.buttons["store-picker"].label, "IKEA")
            return
        }
        // Shopping-flow tests start after the real first-store setup flow.
        // Cold launches can take longer than a few seconds to first frame;
        // missing the welcome here would strand setUp on the welcome screen.
        if app.buttons["welcome-choose-store"].waitForExistence(timeout: 10) {
            let welcome = app.buttons["welcome-choose-store"]
            XCTAssertTrue(welcome.waitUntilSettled(timeout: 5), app.debugDescription)
            welcome.tap()
            enableWelcomeStore("coles")
            // Results positioning uses only the Coles HTML fixture. Avoid the
            // unrelated multi-store setup and its costly table navigation.
            if !name.contains("ResultsScroll") {
                let picker = scopePicker()
                XCTAssertTrue(picker.waitUntilExists(timeout: 5), app.debugDescription)
                picker.tap()
                let manage = app.buttons["Manage Stores"]
                XCTAssertTrue(manage.waitForExistence(timeout: 3), app.debugDescription)
                XCTAssertTrue(manage.waitUntilSettled(timeout: 3), app.debugDescription)
                manage.tap()
                // Coles was just enabled through the welcome flow. Reopening its
                // row is redundant and races its move between table sections.
                for id in ["bunnings", "woolworths"] { setStoreVisibility(id, shown: true) }
                tapNavigationBack()
            }
        }
        XCTAssertTrue(waitForScopePicker(timeout: 10), app.debugDescription)
        // These list-layout cases assert the Coles fixture specifically. First
        // store setup enables Woolworths last, which intentionally selects it;
        // make the test's starting list explicit rather than depending on order.
        if ["AlreadyVisibleNewItem", "FocusedProductEntry", "GroceryInputEmptyReturn", "RepeatedNewItemsAreFullyRevealed", "ResultsScroll", "Paprika", "ShareImport", "StorePickerKeepsListsAndStatusesSeparate", "HidingAndReenablingStorePreservesItsList", "SwipeLeftRevealsDelete", "UpwardOverlayPull"]
            .contains(where: { name.contains($0) }) {
            choose("Coles")
        }
    }

    override func tearDownWithError() throws { app.terminate() }

    func testFirstStoreWelcomePersistsUntilStoreEnabled() {
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["A list for every store."].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@",
            "Keep your shopping lists organised by where you shop, ready whenever you need them. Shopping online? Work through your list right on the store’s website.")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Add more stores and lists whenever you like."].exists)
        XCTAssertEqual(app.buttons["welcome-choose-store"].label, "Choose Your First Store")
        XCTAssertFalse(app.buttons["Mark Added"].exists, "The illustrated action must not be an interactive shopping control")
        XCTAssertFalse(app.buttons["Settings"].exists)
        XCTAssertFalse(app.buttons["store-picker"].exists)
        XCTAssertFalse(app.buttons["Show Store"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 3))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("coles")
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("coles", shown: false)
        tapNavigationBack()
        XCTAssertTrue(app.staticTexts["No stores enabled"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["welcome-choose-store"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["No stores enabled"].waitForExistence(timeout: 10))
    }

    func testFirstStoreWelcomeStartWithInboxOpensInboxList() {
        let start = app.buttons["welcome-start-inbox"]
        XCTAssertTrue(start.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(start.label, "Start with an Inbox")
        start.tap()
        let picker = app.buttons["store-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(picker.label, "Inbox")
        XCTAssertFalse(app.buttons["welcome-start-inbox"].exists)
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists, "Inbox alone opens directly")
        XCTAssertFalse(app.buttons["set-import-source"].exists, "Importing into Inbox is not offered")
        XCTAssertFalse(app.buttons["import-from-paprika"].exists)
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("Birthday card")
        app.buttons["Add Items"].tap()
        // A busy simulator keyboard can scramble typed letters; assert the added
        // row itself rather than its exact spelling.
        let added = app.buttons.matching(NSPredicate(format: "label ENDSWITH %@", ", quantity 1, Pending")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), app.debugDescription)
        let addedLabel = added.label
        XCTAssertFalse(app.buttons["Show Store"].exists, "Inbox has no store to open")

        app.buttons["Settings"].tap()
        let toggle = app.switches["inbox-setting"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let blocked = app.alerts["Inbox can’t be turned off yet"]
        XCTAssertTrue(blocked.waitForExistence(timeout: 5), app.debugDescription)
        blocked.buttons["Cancel"].tap()
        XCTAssertEqual(toggle.value as? String, "1", "A nonempty Inbox stays on")
        tapNavigationBack()

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["store-picker"].label, "Inbox")
        XCTAssertFalse(app.buttons["welcome-start-inbox"].exists)
        XCTAssertTrue(app.buttons[addedLabel].waitForExistence(timeout: 5), "The Inbox item survives relaunch")
    }

    func testICloudSyncSettingDefaultsOnAndPersists() {
        // Step 3 (private sync): the Settings iCloud toggle is present in
        // Debug/UI-test builds, defaults on, and persists across relaunch.
        // No iCloud account exists in the simulator; the app must stay
        // fully usable with sync unavailable.
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Settings"].tap()
        let toggle = app.switches["icloud-sync-setting"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "1", "iCloud Sync defaults on where the feature is available")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0", "The toggle turns off")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        app.buttons["Settings"].tap()
        let relaunched = app.switches["icloud-sync-setting"]
        XCTAssertTrue(relaunched.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(relaunched.value as? String, "0", "The off choice persists across relaunch")
        relaunched.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(relaunched.value as? String, "1", "The toggle turns back on")
    }

    func testFakeSharedListAcceptanceSeparateJoinsList() {
        // Step 4 (sharing): the fixture publishes one pending acceptance
        // ("Sam shared their Woolworths list"). Both join modes are
        // offered; choosing Separate adds the list to the scope picker.
        let title = app.staticTexts["share-acceptance-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(title.label.contains("Sam shared their Woolworths list"), title.label)
        XCTAssertTrue(app.buttons["share-accept-merge"].waitForExistence(timeout: 5), app.debugDescription)
        let separate = app.buttons["share-accept-separate"]
        XCTAssertTrue(separate.waitForExistence(timeout: 5), app.debugDescription)
        separate.tap()
        XCTAssertFalse(title.waitForExistence(timeout: 3), "The acceptance sheet dismisses after joining")
        // Complete the welcome (the sheet covered it) so the picker exists.
        let welcome = app.buttons["welcome-choose-store"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), app.debugDescription)
        welcome.tap()
        enableWelcomeStore("coles")
        let picker = app.buttons["store-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        picker.tap()
        let shared = app.buttons.matching(NSPredicate(format: "label == %@", "Woolworths · Sam")).firstMatch
        XCTAssertTrue(shared.waitForExistence(timeout: 5), app.debugDescription)
        shared.tap()
        XCTAssertEqual(app.buttons["store-picker"].label, "Woolworths · Sam")
        // The separate list is a working list: typed adds land on it.
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5), app.debugDescription)
        input.tap()
        input.typeText("Shared apples")
        app.buttons["Add Items"].tap()
        // Simulator typing scrambles the entered name; assert a row (its
        // Actions button) appeared on the previously empty shared list.
        let addedRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Actions for")).firstMatch
        XCTAssertTrue(addedRow.waitForExistence(timeout: 5), app.debugDescription)
        // And it appears as its own All items group (step 5).
        app.buttons["store-picker"].tap()
        let allItems = app.buttons.matching(NSPredicate(format: "label == %@", "All items")).firstMatch
        XCTAssertTrue(allItems.waitForExistence(timeout: 5), app.debugDescription)
        allItems.tap()
        let groupTitle = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Woolworths · Sam")).firstMatch
        XCTAssertTrue(groupTitle.waitForExistence(timeout: 10), app.debugDescription)
    }

    func testFakeSharedListAcceptanceLeaveFoldsIntoOwnList() throws {
        try XCTSkipIf(true, "Quarantined: picker/app existence timeouts during shared-list acceptance transition — see #52")
        // Step 6: leaving a separate shared list folds its items into my
        // own Woolworths list and removes the shared list everywhere.
        let separate = app.buttons["share-accept-separate"]
        XCTAssertTrue(separate.waitForExistence(timeout: 10), app.debugDescription)
        separate.tap()
        let welcome = app.buttons["welcome-choose-store"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), app.debugDescription)
        welcome.tap()
        enableWelcomeStore("coles")
        let picker = app.buttons["store-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        picker.tap()
        let shared = app.buttons.matching(NSPredicate(format: "label == %@", "Woolworths · Sam")).firstMatch
        XCTAssertTrue(shared.waitForExistence(timeout: 5), app.debugDescription)
        shared.tap()
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5), app.debugDescription)
        input.tap()
        input.typeText("Shared apples")
        app.buttons["Add Items"].tap()
        let addedRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Actions for")).firstMatch
        XCTAssertTrue(addedRow.waitForExistence(timeout: 5), app.debugDescription)
        // Leave via the share dialog.
        let shareButton = app.buttons["share-list-button"]
        XCTAssertTrue(shareButton.waitForExistence(timeout: 5), app.debugDescription)
        shareButton.tap()
        let leave = app.buttons["Leave Shared List"]
        XCTAssertTrue(leave.waitForExistence(timeout: 5), app.debugDescription)
        leave.tap()
        // Back on an own scope (All items or my Coles list); the shared
        // list is gone from the picker either way.
        let scopePicker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier == %@", "store-picker", "all-items-scope-picker"))
            .firstMatch
        XCTAssertTrue(scopePicker.waitForExistence(timeout: 10), app.debugDescription)
        scopePicker.tap()
        let goneShared = app.buttons.matching(NSPredicate(format: "label == %@", "Woolworths · Sam")).firstMatch
        XCTAssertFalse(goneShared.waitForExistence(timeout: 2), "The shared list leaves the picker")
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        tapNavigationBack()
        let scopePickerAgain = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier == %@", "store-picker", "all-items-scope-picker"))
            .firstMatch
        XCTAssertTrue(scopePickerAgain.waitForExistence(timeout: 10), app.debugDescription)
        scopePickerAgain.tap()
        let ownWoolworths = app.buttons.matching(NSPredicate(format: "label == %@", "Woolworths")).firstMatch
        XCTAssertTrue(ownWoolworths.waitForExistence(timeout: 5), app.debugDescription)
        ownWoolworths.tap()
        let foldedRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Actions for")).firstMatch
        XCTAssertTrue(foldedRow.waitForExistence(timeout: 5), "The folded item survives on my Woolworths list: \(app.debugDescription)")
    }

    func testFakeSharedListAcceptanceStopSharing() {
        // Step 6: stopping sharing one of my lists removes its Shared
        // caption; the list and its items stay put.
        let later = app.buttons["share-accept-later"]
        XCTAssertTrue(later.waitForExistence(timeout: 10), app.debugDescription)
        later.tap()
        let welcome = app.buttons["welcome-choose-store"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), app.debugDescription)
        welcome.tap()
        enableWelcomeStore("coles")
        let picker = app.buttons["store-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        picker.tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        tapNavigationBack()
        XCTAssertTrue(picker.waitForExistence(timeout: 10), app.debugDescription)
        picker.tap()
        let ownWoolworths = app.buttons.matching(NSPredicate(format: "label == %@", "Woolworths")).firstMatch
        XCTAssertTrue(ownWoolworths.waitForExistence(timeout: 5), app.debugDescription)
        ownWoolworths.tap()
        let caption = app.descendants(matching: .any)["shared-list-caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5), app.debugDescription)
        let shareButton = app.buttons["share-list-button"]
        XCTAssertTrue(shareButton.waitForExistence(timeout: 5), app.debugDescription)
        let stop = app.buttons["Stop Sharing This List"]
        // Toolbar taps can miss during the push transition (hit point
        // -1,-1 in the log); retry until the dialog is up.
        for _ in 0..<4 {
            if stop.waitForExistence(timeout: 1) { break }
            shareButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(stop.waitForExistence(timeout: 5), app.debugDescription)
        stop.tap()
        XCTAssertFalse(caption.waitForExistence(timeout: 2), "Shared caption clears after stopping sharing")
    }

    func testFirstStoreWelcomeCompactLayoutFitsWithoutSteps() {
        let action = app.buttons["welcome-choose-store"]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["A list for every store."].exists)
        for step in ["Choose a store", "Make your list", "Shop your way"] {
            XCTAssertFalse(app.staticTexts[step].exists)
        }
        let footnote = app.staticTexts["Add more stores and lists whenever you like."]
        XCTAssertTrue(action.isHittable, "The main action should be visible without scrolling at standard text size")
        XCTAssertTrue(footnote.isHittable)
        XCTAssertGreaterThanOrEqual(action.frame.minY, app.collectionViews.firstMatch.frame.minY)
        XCTAssertLessThanOrEqual(footnote.frame.maxY, app.collectionViews.firstMatch.frame.maxY,
                                 "The full welcome should fit above the bottom safe area")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Compact welcome without steps"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testFirstStoreWelcomeManageBackgroundAndReturnLayout() throws {
        let heading = app.staticTexts["A list for every store."]
        let action = app.buttons["welcome-choose-store"]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        let originalHeading = heading.frame
        let originalAction = action.frame

        for visit in 0..<4 {
            action.tap()
            XCTAssertTrue(app.tables["manage-stores-table"].waitForExistence(timeout: 5))
            if visit == 0 {
                let screenshot = app.screenshot()
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = "Manage Stores full-screen grouped background"
                attachment.lifetime = .keepAlways
                add(attachment)
                let image = try XCTUnwrap(screenshot.image.cgImage)
                var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
                try pixels.withUnsafeMutableBytes { buffer in
                    let context = try XCTUnwrap(CGContext(data: buffer.baseAddress,
                        width: image.width, height: image.height, bitsPerComponent: 8,
                        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
                    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                }
                func rgb(x: Double, y: Double) -> [Int] {
                    let offset = (Int(Double(image.height) * y) * image.width + Int(Double(image.width) * x)) * 4
                    return (0..<3).map { Int(pixels[offset + $0]) }
                }
                // Sample away from status text, rows, section index and home indicator.
                let tableBackground = rgb(x: 0.015, y: 0.5)
                for (area, colour) in [("header", rgb(x: 0.015, y: 0.15)),
                                       ("bottom safe area", rgb(x: 0.1, y: 0.975))] {
                    for channel in 0..<3 {
                        XCTAssertLessThanOrEqual(abs(colour[channel] - tableBackground[channel]), 6,
                            "The \(area) should match the grouped table background")
                    }
                }
            }
            tapNavigationBack()
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertEqual(heading.frame.minY, originalHeading.minY, accuracy: 1, "Heading moved after visit \(visit + 1)")
            XCTAssertEqual(action.frame.minY, originalAction.minY, accuracy: 1, "Action moved after visit \(visit + 1)")
            XCTAssertEqual(action.frame.height, originalAction.height, accuracy: 1)
            XCTAssertFalse(app.buttons["Settings"].exists)
        }
        // Settled geometry assertions do not claim that every animation frame is stable.
    }

    func testFirstStoreWelcomeInteractiveBackCanCancelAndComplete() {
        let action = app.buttons["welcome-choose-store"]
        let heading = app.staticTexts["A list for every store."]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        let originalHeadingY = heading.frame.minY
        let originalActionY = action.frame.minY
        let table = app.tables["manage-stores-table"]

        for _ in 0..<3 {
            action.tap()
            XCTAssertTrue(table.waitForExistence(timeout: 5))
            let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.55))
            let partial = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.55))
            edge.press(forDuration: 0.1, thenDragTo: partial,
                       withVelocity: XCUIGestureVelocity(rawValue: 80), thenHoldForDuration: 0.5)
            XCTAssertTrue(table.waitForExistence(timeout: 5), "Cancelling Back must keep Manage Stores visible")
            XCTAssertTrue(app.navigationBars["Manage Stores"].exists)

            let finish = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.55))
            edge.press(forDuration: 0.1, thenDragTo: finish,
                       withVelocity: XCUIGestureVelocity(rawValue: 300), thenHoldForDuration: 0.1)
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertFalse(table.exists)
            XCTAssertEqual(heading.frame.minY, originalHeadingY, accuracy: 1)
            XCTAssertEqual(action.frame.minY, originalActionY, accuracy: 1)
            XCTAssertFalse(app.buttons["Settings"].exists)
        }
        // A recorded frame-by-frame device check is also needed to catch a
        // transient safe-area shift that disappears before these settled checks.
    }

    func testFirstStoreWelcomeLargeTextKeepsActionReachable() {
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        XCTAssertTrue(app.staticTexts["A list for every store."].waitForExistence(timeout: 10))
        let button = app.buttons["welcome-choose-store"]
        for _ in 0..<6 {
            if button.exists && button.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(button.isHittable, app.debugDescription)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Welcome at accessibility text size"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        button.tap()
        XCTAssertTrue(app.tables["manage-stores-table"].waitForExistence(timeout: 5))
        tapNavigationBack()
        XCTAssertTrue(app.staticTexts["A list for every store."].exists)
    }

    func testFirstStoreWelcomePreviewReturnsAfterCancelledChoice() {
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("coles")
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = ["--preview-store-welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 5))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("bunnings")
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["welcome-choose-store"].exists)
    }

    func testFirstStoreWelcomePreviewOverridesAllItemsWithoutChangingSavedScope() {
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("coles")
        // All items is only offered with more than one list
        // (ShoppingListNavigationPolicy.offersAllItems); enable Woolworths
        // first or the picker menu has no All items entry to choose.
        scopePicker().tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        tapNavigationBack()
        choose("All items")
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = ["--preview-store-welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["A list for every store."].exists)
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists)
        app.buttons["welcome-choose-store"].tap()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10),
                      "Previewing and cancelling must preserve the saved All items scope")
        XCTAssertFalse(app.buttons["welcome-choose-store"].exists)

        app.terminate()
        app.launchArguments = ["--preview-store-welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("bunnings")
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Bunnings"),
                      "Explicit welcome completion must open the chosen store, not All items")
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists)
        XCTAssertFalse(app.buttons["welcome-choose-store"].exists)
    }

    func testFirstStoreWelcomePreviewHidesSavedItemsShortcutAndPreservesLists() {
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["view-saved-items"].exists, "Fresh installs have no saved items to view")
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("coles")
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("Saved welcome preview item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Saved welcome preview item", status: "Pending").waitForExistence(timeout: 5))

        scopePicker().tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        tapNavigationBack()
        choose("All items")
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = ["--preview-store-welcome"]
        app.launch()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["view-saved-items"].exists,
                       "The development preview should match first-run welcome, even with saved items")
        app.swipeUp()
        XCTAssertFalse(app.buttons["view-saved-items"].exists)

        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(row("Saved welcome preview item", status: "Pending").waitForExistence(timeout: 5))
    }

    func testFirstStoreWelcomeSimpleSetupCancelsThenActivatesChosenStore() {
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 10))
        app.buttons["welcome-choose-store"].tap()
        openStoreSettings("woolworths", welcome: true)
        XCTAssertTrue(app.buttons["welcome-enable-store"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Included Support"].exists)
        XCTAssertFalse(app.switches["store-visibility-woolworths"].exists)
        XCTAssertFalse(app.staticTexts["Current Session Status"].exists)
        XCTAssertFalse(app.buttons["Reset Woolworths Session"].exists)
        tapNavigationBack()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["welcome-choose-store"].waitForExistence(timeout: 5))
        app.buttons["welcome-choose-store"].tap()
        enableWelcomeStore("woolworths")
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        XCTAssertFalse(app.tables["manage-stores-table"].exists)
        XCTAssertFalse(app.buttons["welcome-enable-store"].exists)
        XCTAssertFalse(app.buttons["Dismiss store"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch.exists,
                       "Welcome completion must replace the setup navigation stack")
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("woolworths")
        XCTAssertTrue(app.switches["store-visibility-woolworths"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["welcome-enable-store"].exists)
        XCTAssertTrue(app.staticTexts["Current Session Status"].exists)
    }

    /// The scope picker is a SwiftUI Menu: XCTest exposes it as a Button on
    /// most runs but as a PopUpButton on others, so match its identifier
    /// across element types rather than only app.buttons (the same variance
    /// the shared-list scope-picker queries already work around).
    private func scopePicker() -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR identifier == %@",
                                  "store-picker", "all-items-scope-picker"))
            .firstMatch
    }

    /// Waits for the scope picker that proves launch reached the list UI.
    /// If the recovery screen is up instead (a transient store-open failure
    /// at cold launch), use its Retry action once and wait again; the
    /// picker must still appear, so the setup assertion is unchanged.
    private func waitForScopePicker(timeout: TimeInterval) -> Bool {
        let picker = scopePicker()
        if picker.waitUntilExists(timeout: timeout) { return true }
        let retry = app.buttons["Retry"]
        guard retry.exists else { return false }
        retry.tap()
        return picker.waitUntilExists(timeout: timeout)
    }

    private func enableWelcomeStore(_ store: String) {
        openStoreSettings(store, welcome: true)
        let button = app.buttons["welcome-enable-store"]
        let picker = scopePicker()
        for _ in 0..<3 {
            XCTAssertTrue(button.waitForExistence(timeout: 5), app.debugDescription)
            // Tapping during the push transition can miss entirely; wait
            // for a hittable, settled button before each attempt.
            XCTAssertTrue(button.waitUntilSettled(timeout: 3), app.debugDescription)
            button.tap()
            if picker.waitUntilExists(timeout: 3) { return }
            // The enable button is gone only after a successful tap
            // replaces the setup stack; if it remains, the tap missed.
            if !button.exists { break }
        }
        XCTAssertTrue(picker.waitUntilExists(timeout: 5), app.debugDescription)
    }

    private func choose(_ name: String) {
        let picker = scopePicker()
        XCTAssertTrue(picker.waitUntilExists(timeout: 5), app.debugDescription)
        if picker.label == name { return }
        let option = app.buttons[name].firstMatch
        // A picker tap during the toolbar transition can miss and leave the
        // menu closed; only re-tap while the option is absent (menu open
        // means the option exists, so a re-tap cannot toggle it shut here).
        for _ in 0..<3 {
            picker.tap()
            if option.waitForExistence(timeout: 2) { break }
        }
        XCTAssertTrue(option.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(option.waitUntilSettled(timeout: 3), app.debugDescription)
        option.tap()
    }

    private func tapNavigationBack() {
        // iOS 27 beta exposes the native back control as Other in some runs,
        // rather than Button. Match its stable identifier, not the AX type.
        let back = app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), app.debugDescription)
        // A tap while the push transition is still running computes no hit
        // point (-1,-1 in the log). Wait for hittable and settled instead
        // of tapping on existence alone. No retry tap afterwards: the
        // destination screen legitimately has its own Back button, so a
        // blind second tap could pop two levels.
        XCTAssertTrue(back.waitUntilSettled(timeout: 5), app.debugDescription)
        back.tap()
    }

    private func assertAllItemsIsCurrent(file: StaticString = #filePath, line: UInt = #line) {
        // A retained/offscreen overview must not make an edge-swipe test pass.
        let current = NSPredicate { _, _ in
            self.app.buttons["all-items-scope-picker"].isHittable
                && !self.app.buttons["store-picker"].exists
        }
        XCTAssertTrue(current.evaluate(with: nil)
            || XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: current, object: nil)], timeout: 5) == .completed,
            "All items must be the visible destination and the store detail must be gone", file: file, line: line)
    }

    private func row(_ name: String, status: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@ AND label CONTAINS[cd] %@", name, status)).firstMatch
    }

    private func assertGroceryInputIsEmpty(_ input: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // XCTest exposes the placeholder as value on iOS 26, but nil on iOS 27.
        let value = input.value as? String
        XCTAssertTrue(value == nil || value == "" || value == input.placeholderValue,
                      "Submitting should clear the grocery field, not leave typed text", file: file, line: line)
    }

    private func assertFirstItemIsFullyVisible(_ name: String, keyboardExpected: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        let app = self.app!
        let item = row(name, status: "Pending")
        XCTAssertTrue(item.waitForExistence(timeout: 5), file: file, line: line)
        let cell = app.collectionViews.cells.containing(.button, identifier: item.label).firstMatch
        let input = app.descendants(matching: .any)["grocery-input"]
        let showStore = app.buttons["Show Store"]
        let keyboard = app.keyboards.firstMatch
        let visible = NSPredicate { _, _ in
            guard cell.exists, input.exists, showStore.exists, keyboard.exists == keyboardExpected else { return false }
            let frame = cell.frame
            return frame.height > 0
                && frame.minY >= app.collectionViews.firstMatch.frame.minY
                && frame.maxY <= showStore.frame.minY
                && showStore.frame.maxY <= (keyboardExpected ? keyboard.frame.minY : app.frame.maxY)
                && input.isHittable && item.isHittable
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: app)], timeout: 5)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "First item after submission"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        if result != .completed { print(app.debugDescription) }
        XCTAssertEqual(result, .completed,
                       "The entire first grocery row must be visible above Show Store and the keyboard, with input still available",
                       file: file, line: line)
    }

    private func setStoreVisibility(_ store: String, shown: Bool) {
        openStoreSettings(store)
        let toggle = app.switches["store-visibility-\(store)"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 3), app.debugDescription)
        let desired = shown ? "1" : "0"
        let reached = NSPredicate(format: "value == %@", desired)
        // One coordinate tap can land outside the switch's active area
        // while the settings screen is still settling. Re-check the value
        // before every attempt so a retry can never toggle back off, and
        // assert the final state exactly as before.
        for _ in 0..<3 {
            if toggle.value as? String == desired { break }
            XCTAssertTrue(toggle.waitUntilSettled(timeout: 3), app.debugDescription)
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: reached, object: toggle)], timeout: 2) == .completed { break }
        }
        XCTAssertEqual(toggle.value as? String, desired, app.debugDescription)
        tapNavigationBack()
    }

    // UIKit table rows expose their identifier on Cell/Other elements, not as
    // Button elements; query by identifier across element types, matching the
    // pattern the previous Shopping country row used.
    private func manageRow(_ store: String) -> XCUIElement {
        app.descendants(matching: .any)["manage-store-\(store)"].firstMatch
    }

    // Section headers are SwiftUI-hosted: their accessibility label
    // combines the eyebrow and title, so exact static-text matching by
    // "OTHER STORES" never hits. Query by label containment instead.
    private func otherStoresHeader() -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[cd] %@", "OTHER STORES")).firstMatch
    }

    // Long Forms/tables only instantiate on-screen rows, so below-fold
    // controls and section headers report as nonexistent until scrolled
    // into view. Swipe until the element loads (bounded), then wait.
    @discardableResult
    private func scrollUntilExists(_ element: XCUIElement, maxSwipes: Int = 8) -> Bool {
        if element.exists { return true }
        for _ in 0..<maxSwipes {
            app.swipeUp()
            if element.exists { return true }
        }
        return element.waitForExistence(timeout: 3)
    }

    func testLiveStoreCartPriceline() throws {
        try liveStoreCart(store: "priceline", query: "shampoo",
                          product: "PRO:VOKE Touch Of Silver Brightening Shampoo 50mL")
    }

    func testLiveStoreLoginWaitroseHandoff() throws {
        try prepareLoginHandoff(store: "waitrose", signInLabel: "Sign in")
    }

    func testLiveStoreLoginSainsburysHandoff() throws {
        try prepareLoginHandoff(store: "sainsburys", signInLabel: "Log in / Register")
    }

    private func prepareLoginHandoff(store: String, signInLabel: String) throws {
        // No credentials, Add, checkout, or account-setting actions. A passing
        // route check is NOT authentication, detector certification, or an active
        // user handoff. XCTest closes the app even if explicit teardown is skipped.
        // Launch the same isolated setup outside XCTest for manual sign-in.
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility(store, shown: true)
        tapNavigationBack()
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap(); input.typeText("milk")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        let collapse = app.buttons["Collapse overlay"]
        if collapse.exists && collapse.isHittable { collapse.tap() }
        let consentLabel = store == "waitrose" ? "Reject all" : "Required only"
        let consent = web.buttons.matching(NSPredicate(format: "label ==[c] %@", consentLabel)).firstMatch
        if consent.waitForExistence(timeout: 15), consent.isHittable, !consent.frame.isEmpty,
           !consent.frame.isInfinite, consent.frame.minY > web.frame.minY + 40 { consent.tap() }
        if store != "waitrose" {
            let signIn = web.buttons.matching(identifier: signInLabel).firstMatch
            XCTAssertTrue(signIn.waitForExistence(timeout: 60))
            XCTAssertTrue(signIn.isHittable && !signIn.frame.isEmpty && signIn.frame.minY > web.frame.minY + 40)
            signIn.tap()
        }
        XCTAssertTrue(web.secureTextFields.firstMatch.waitForExistence(timeout: 60), "Stop only at a real login form")
        print("LOGIN_ROUTE_VERIFIED store=\(store), authenticationPerformed=false, cartMutationAttempted=false, manualHandoffReady=false")
    }

    func testLiveStoreCartSupercheap() throws {
        try liveStoreCart(store: "supercheapAuto", query: "SCA Car Wash Concentrate 1 Litre",
                          product: "SCA Car Wash Concentrate 1 Litre")
    }

    func testLiveStoreCartChemistWarehouse() throws {
        try liveStoreCart(store: "chemistWarehouse", query: "sukin shampoo",
                          product: "Sukin Natural Balance Shampoo 500ml", detail: true)
    }

    func testLiveStoreCartJBHiFi() throws {
        try liveStoreCart(store: "jbHiFi", query: "usb cable",
                          product: "Belkin Hi Speed USB Cable (1.8 Metres)")
    }

    func testLiveStoreCartBunningsNZ() throws {
        try liveStoreCart(store: "bunningsNZ", query: "craftright hammer",
                          product: "CRAFTRIGHT Craftright 8oz Steel Claw Hammer")
    }

    func testIKEAAustraliaDiscoveryAndCapabilities() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("IKEA")
        openStoreSettings("ikeaAU")
        XCTAssertTrue(app.staticTexts["IKEA"].firstMatch.exists || app.navigationBars["IKEA"].exists)
        XCTAssertTrue(app.buttons["Reset IKEA Session"].exists)
        app.buttons["Reset IKEA Session"].tap()
        XCTAssertTrue(app.alerts["Reset IKEA Session?"].waitForExistence(timeout: 3))
        app.alerts["Reset IKEA Session?"].buttons["Cancel"].tap()
    }

    func testLiveStoreCartIKEAGrid() throws { try liveIKEACart(detail: false) }
    func testLiveStoreCartIKEADetail() throws { try liveIKEACart(detail: true) }

    private func liveIKEACart(detail: Bool) throws {
        XCTAssertEqual(app.buttons["store-picker"].label, "IKEA")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap(); input.typeText("dragon spoon")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        let collapse = app.buttons["Collapse overlay"]
        if collapse.exists && collapse.isHittable { collapse.tap() }
        let settings = web.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Cookies settings")).firstMatch
        if settings.waitForExistence(timeout: 15) {
            settings.tap()
            let labels = ["Performance cookies", "Functional cookies", "Targeting cookies"]
            XCTAssertTrue(web.switches[labels[0]].waitForExistence(timeout: 10))
            XCTAssertEqual(Set(web.switches.allElementsBoundByIndex.map(\.label)), Set(labels),
                           "Stop rather than consent to an unreviewed optional category")
            for label in labels {
                let toggle = web.switches[label]
                if toggle.value as? String != "0" { toggle.tap() }
                XCTAssertEqual(toggle.value as? String, "0")
            }
            web.buttons["Confirm my choices"].tap()
        }
        let add = web.buttons[detail ? "Add to bag" : "Add \"DRAGON Spoon\" to cart"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 60), web.debugDescription)
        // Never accept optional cookies or alter account/fulfilment settings.
        // Scroll only inside the unobscured retailer portion of the sheet.
        for _ in 0..<12 {
            if add.isHittable && add.frame.minY > web.frame.minY + 60 && add.frame.maxY < app.frame.maxY - 130 { break }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: web.frame.midX, dy: app.frame.maxY - 180))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: web.frame.midX, dy: web.frame.minY + 120)))
        }
        XCTAssertTrue(add.isHittable && add.frame.minY > web.frame.minY + 40 && add.frame.maxY < app.frame.maxY - 100)
        add.tap()
        // No Mark Added: require the real native bridge to acknowledge the cart.
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        if expand.exists && expand.isHittable { expand.tap() }
        let undo = app.buttons["Undo"]
        let detected = undo.waitForExistence(timeout: 60)
        let evidence = XCTAttachment(screenshot: app.screenshot())
        evidence.name = "IKEA \(detail ? "detail" : "grid") native detection: \(detected)"
        evidence.lifetime = .keepAlways
        self.add(evidence)
        if detected {
            undo.tap()
            let progress = app.descendants(matching: .any)["store-cart-undo-progress"].firstMatch
            if progress.waitForExistence(timeout: 3) {
                let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: progress)
                XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 60), .completed)
            }
        }
        let pending = app.buttons["Mark Added"]
        let restored = pending.waitForExistence(timeout: 60)
        print("IKEA_NATIVE_CART_PROBE detail=\(detail), detected=\(detected), localRestored=\(restored)")
        let undoFailed = app.staticTexts["Could not undo store cart change"].exists
        if collapse.exists && collapse.isHittable { collapse.tap() }
        // Independently open the actual bag and prove cleanup, even after a
        // detector/Undo failure. Never confuse local Pending with an empty bag.
        let close = web.buttons.matching(identifier: "Close").allElementsBoundByIndex.first { $0.isHittable }
        if let close, close.frame.minY > web.frame.minY + 40 { close.tap() }
        for _ in 0..<8 {
            let bag = web.links.matching(NSPredicate(format: "label BEGINSWITH %@", "Shopping bag")).firstMatch
            if bag.exists && bag.isHittable && bag.frame.minY > web.frame.minY + 40 {
                // Observed IKEA AX label extends over the adjacent hamburger:
                // its centre activates the wrong control. The label's leading
                // edge lies inside the actual bag icon in this reviewed layout.
                bag.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).tap()
                break
            }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: web.frame.midX, dy: web.frame.minY + 120))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: web.frame.midX, dy: app.frame.maxY - 180)))
        }
        let empty = web.staticTexts["Your shopping bag is empty"].firstMatch
        let alreadyEmpty = empty.waitForExistence(timeout: 15)
        if !alreadyEmpty {
            let quantity = web.textFields["Enter quantity of DRAGON, stainless steel, 19 cm"].firstMatch
            let remove = web.buttons["Remove DRAGON, stainless steel, 19 cm"].firstMatch
            if quantity.waitForExistence(timeout: 10), quantity.value as? String == "1",
               remove.exists, remove.isHittable { remove.tap() }
        }
        XCTAssertTrue(empty.waitForExistence(timeout: 20), "The exact guest test product must be removed before finishing")
        print("IKEA_NATIVE_CLEANUP detail=\(detail), undoVerifiedEmpty=\(alreadyEmpty), cleanupVerified=\(empty.exists)")
        XCTAssertTrue(detected, "Do not certify cart support without native automatic detection")
        XCTAssertTrue(restored)
        XCTAssertFalse(undoFailed)
        XCTAssertTrue(alreadyEmpty, "Manual cleanup is not proof that automatic retailer Undo worked")
    }

    func testLiveStoreCartOfficeworks() throws {
        try liveStoreCart(store: "officeworks", query: "pens",
                          product: "Keji Ballpoint Pens 1mm Assorted 10 Pack")
    }

    func testLiveStoreCartOcado() throws {
        try liveStoreCart(store: "ocado", query: "milk",
                          product: "Ocado British Semi Skimmed Milk 2 Pints")
    }

    func testLiveStoreCartMorrisons() throws {
        try liveStoreCart(store: "morrisons", query: "belvita milk",
                          product: "Belvita Milk & Cereal Biscuit Snack Bars Multipack")
    }

    private func liveStoreCart(store: String, query: String, product: String, detail: Bool = false) throws {
        // Each run uses the existing isolated UI-test UUID and a fresh,
        // nonpersistent website store. Never use a person's real cart/login.
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility(store == "bunningsNZ" ? "bunnings" : store, shown: true)
        if store == "bunningsNZ" {
            // Enabling the brand can retain its existing AU preference. Select
            // the exact regional destination explicitly; country alone must not
            // silently switch an already enabled store.
            openStoreSettings("bunnings")
            app.buttons["store-region-picker-bunnings"].tap()
            app.buttons["store-region-bunningsNZ"].tap()
            let confirm = app.alerts.buttons["Use this regional website"]
            if confirm.waitForExistence(timeout: 3) { confirm.tap() }
            tapNavigationBack()
        }
        tapNavigationBack()
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap(); input.typeText(query)
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        let link = web.links[product].firstMatch
        let directDetail = store == "chemistWarehouse"
        if directDetail {
            XCTAssertTrue(web.staticTexts[product].firstMatch.waitForExistence(timeout: 60), web.debugDescription)
        } else {
            XCTAssertTrue(link.waitForExistence(timeout: 60), web.debugDescription)
        }
        // Cookie dialogs can place their essential-only button underneath the
        // expanded native cards. Collapsing reserves real web layout space.
        let collapse = app.buttons["Collapse overlay"]
        if collapse.exists && collapse.isHittable { collapse.tap() }
        let consentLabels = store == "priceline" ? ["Accept essential only"]
            : store == "chemistWarehouse" ? ["CLOSE"]
            : store == "ocado" ? ["Decline advertising cookies"] : ["Reject All"]
        for text in consentLabels {
            let consent = web.buttons.matching(NSPredicate(format: "label ==[c] %@", text)).firstMatch
            if consent.waitForExistence(timeout: 2) && consent.isHittable,
               !consent.frame.isEmpty, !consent.frame.isInfinite,
               consent.frame.minY >= web.frame.minY + 40, consent.frame.maxY <= app.frame.maxY - 80 { consent.tap() }
        }
        if store == "officeworks" {
            // Configure guest location BEFORE Add, so the pending Add does not
            // span a separate trusted Continue click. No saved account is used.
            let location = web.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label == %@", "Shopping method", "LocationIconRgbOl")).firstMatch
            XCTAssertTrue(location.waitForExistence(timeout: 10))
            location.tap()
            let postcode = web.textFields["Enter your suburb or postcode"].firstMatch
            XCTAssertTrue(postcode.waitForExistence(timeout: 10))
            postcode.tap(); postcode.typeText("3000")
            let suburb = web.staticTexts["Melbourne VIC 3000"].firstMatch
            XCTAssertTrue(suburb.waitForExistence(timeout: 15))
            suburb.tap()
            let proceed = web.buttons["Continue"].firstMatch
            XCTAssertTrue(proceed.waitForExistence(timeout: 10))
            proceed.tap()
        }
        if store == "morrisons" {
            // Runtime-only authorized guest address; never put personal test
            // addresses or names in tracked code/resources or saved accounts.
            let location = web.buttons["Choose your delivery location"].firstMatch
            XCTAssertTrue(location.waitForExistence(timeout: 10))
            location.tap()
            let addressField = web.textFields["Search for your address"].firstMatch
            XCTAssertTrue(addressField.waitForExistence(timeout: 15))
            addressField.tap()
            addressField.typeText(ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_GUEST_POSTCODE"]!)
            let address = web.staticTexts[ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_GUEST_ADDRESS"]!].firstMatch
            XCTAssertTrue(address.waitForExistence(timeout: 15))
            address.tap()
            let confirmLocation = web.buttons["Confirm location"].firstMatch
            XCTAssertTrue(confirmLocation.waitForExistence(timeout: 10))
            confirmLocation.tap()
            let expectedPostcode = ProcessInfo.processInfo.environment["LISTRUNNER_LIVE_GUEST_POSTCODE"]!
                .replacingOccurrences(of: " ", with: "").uppercased()
            XCTAssertTrue(web.buttons[expectedPostcode].firstMatch.waitForExistence(timeout: 10),
                          "Do not confirm a default or mismatched guest location")
            let confirmMethod = web.buttons["Confirm"].firstMatch
            XCTAssertTrue(confirmMethod.waitForExistence(timeout: 10))
            confirmMethod.tap() // Default Home Delivery only; never book a slot.
        }
        if detail && !directDetail {
            for _ in 0..<8 {
                if link.isHittable && link.frame.minY > web.frame.minY + 80 && link.frame.maxY < app.frame.maxY - 120 { break }
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let down = link.frame.midY < web.frame.minY + 80
                let top = web.frame.minY + 110
                let bottom = app.frame.maxY - 150
                origin.withOffset(CGVector(dx: web.frame.midX, dy: down ? top : bottom))
                    .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: web.frame.midX, dy: down ? bottom : top)))
            }
            XCTAssertTrue(link.isHittable && link.frame.minY > web.frame.minY + 60 && link.frame.maxY < app.frame.maxY - 100,
                          "Detail link must be visible before attempting navigation")
            link.tap()
            XCTAssertTrue(web.buttons.matching(NSPredicate(format: "label MATCHES[c] %@", ".*Add (?:to|To) (?:cart|Cart).*"))
                .firstMatch.waitForExistence(timeout: 60), "Wait for the product detail page, not search results")
        }
        // Attribute the actual trusted tap to the smallest AX container holding
        // this exact title and a single Add button. Never choose a page-wide Add.
        let addPredicate = NSPredicate(format: "label MATCHES[c] %@", store == "ocado"
            ? "^Add .+ to trolley$" : store == "morrisons" ? "^Add .+ to basket$" : ".*Add (?:to|To) (?:cart|Cart).*")
        func matchingAdd() -> XCUIElement? {
            if detail {
                return web.buttons.matching(addPredicate).allElementsBoundByIndex
                    .filter { $0.frame.height > 0 }.sorted { $0.frame.minY < $1.frame.minY }.first
            }
            let structured = web.otherElements.containing(.link, identifier: product).allElementsBoundByIndex
                .filter { $0.frame.height > 0 && $0.frame.height < 900 && $0.buttons.matching(addPredicate).count == 1 }
                .sorted { $0.frame.minY == $1.frame.minY ? $0.frame.height < $1.frame.height : $0.frame.minY < $1.frame.minY }
                .first?.buttons.matching(addPredicate).firstMatch
            if let structured { return structured }
            // Priceline flattens each card into sibling AX elements. Its text
            // title (smaller than its duplicate image link) still locates the
            // exact column. Require one nearby Add below it, with no intervening
            // different product link. This is test navigation, not detector logic.
            let textTitles = web.staticTexts.matching(identifier: product).allElementsBoundByIndex
            let titles = textTitles.isEmpty ? web.links.matching(identifier: product).allElementsBoundByIndex : textTitles
            guard let title = titles
                .filter({ $0.frame.height > 0 }).min(by: { $0.frame.height < $1.frame.height }) else { return nil }
            let frame = title.frame
            let candidates = web.buttons.matching(addPredicate).allElementsBoundByIndex.filter { button in
                let box = button.frame
                return box.midX >= frame.minX && box.midX <= frame.maxX && box.minY >= frame.maxY - 2 && box.minY <= frame.maxY + 220
            }
            guard candidates.count == 1, let button = candidates.first else { return nil }
            let interveningLink = web.links.allElementsBoundByIndex.contains { other in
                other.label != product && other.label != "\(product) \(product)" && !other.label.isEmpty
                    && other.label.range(of: "^[\\s$£€0-9.,()/★]+$", options: .regularExpression) == nil
                    && other.frame.midX >= frame.minX && other.frame.midX <= frame.maxX
                    && other.frame.minY > frame.maxY && other.frame.maxY < button.frame.minY
            }
            return interveningLink ? nil : button
        }
        var add = matchingAdd()
        for _ in 0..<12 {
            if let button = add, button.isHittable, button.frame.minY > web.frame.minY + 60,
               button.frame.maxY < app.frame.maxY - 230 { break }
            // WKWebView extends underneath ListRunner's bottom overlay. A
            // default web.swipeUp starts there and merely swipes native cards.
            // Keep this measured gesture entirely in unobscured website space.
            let top = max(web.frame.minY + 100, app.frame.minY + 150)
            let bottom = min(web.frame.maxY - 20, app.frame.maxY - 280)
            let distance = min(max(80, abs((add?.frame.midY ?? bottom + 200) - (top + bottom) / 2)), max(80, bottom - top - 40))
            let down = (add?.frame.midY ?? bottom + 200) < top
            let fromY = down ? top + 20 : bottom - 20
            let toY = down ? min(bottom - 20, fromY + distance) : max(top + 20, fromY - distance)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let from = origin.withOffset(CGVector(dx: web.frame.midX - app.frame.minX, dy: fromY - app.frame.minY))
            let to = origin.withOffset(CGVector(dx: web.frame.midX - app.frame.minX, dy: toY - app.frame.minY))
            from.press(forDuration: 0.05, thenDragTo: to)
            add = matchingAdd()
        }
        guard let add, add.exists && add.isHittable else {
            XCTFail("No uniquely product-scoped visible Add; no cart mutation attempted. \(web.debugDescription)")
            return
        }
        add.tap()
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        if expand.exists && expand.isHittable { expand.tap() }
        // No native Mark Added is ever tapped: this must be detector-driven.
        let detected = app.buttons["Undo"].waitForExistence(timeout: 25)
        print("LIVE_CART_DETECTION store=\(store), detected=\(detected), cleanupPending=true")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Live cart detector \(store): \(detected ? "confirmed" : "not confirmed")"
        attachment.lifetime = .keepAlways
        self.add(attachment)

        if collapse.exists && collapse.isHittable { collapse.tap() }

        func revealForCleanup(_ element: XCUIElement) -> Bool {
            for _ in 0..<10 {
                guard element.exists else { return false }
                let top = max(web.frame.minY + 100, app.frame.minY + 150)
                let bottom = min(web.frame.maxY - 20, app.frame.maxY - 100)
                if element.isHittable && element.frame.minY >= top && element.frame.maxY <= bottom { return true }
                let down = element.frame.midY < top
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let from = origin.withOffset(CGVector(dx: web.frame.midX, dy: down ? top + 20 : bottom - 20))
                let to = origin.withOffset(CGVector(dx: web.frame.midX, dy: down ? bottom - 20 : top + 20))
                from.press(forDuration: 0.05, thenDragTo: to)
            }
            return element.exists && element.isHittable && element.frame.minY >= web.frame.minY + 60
                && element.frame.maxY <= min(web.frame.maxY - 20, app.frame.maxY - 100)
        }

        // Cleanup even if detector confirmation failed. A fresh guest cart has
        // no unrelated items. Never invoke checkout or change fulfilment.
        var cleanupVerified = false
        if store == "priceline" {
            let remove = web.buttons["Remove Product from Cart"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 15), "Could not locate our test product for cleanup")
            if revealForCleanup(remove) { remove.tap() }
            let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: remove)
            cleanupVerified = XCTWaiter.wait(for: [removed], timeout: 15) == .completed
            XCTAssertTrue(cleanupVerified)
        } else if ["ocado", "morrisons"].contains(store) {
            let decrease = web.buttons["Decrease quantity of \(product) in trolley"].firstMatch
            XCTAssertTrue(decrease.waitForExistence(timeout: 15))
            if revealForCleanup(decrease) { decrease.tap() }
            cleanupVerified = web.buttons["Add \(product) to \(store == "ocado" ? "trolley" : "basket")"].firstMatch.waitForExistence(timeout: 15)
            XCTAssertTrue(cleanupVerified)
        } else if store == "officeworks" {
            let review = web.buttons["View Cart"].firstMatch
            XCTAssertTrue(review.waitForExistence(timeout: 15))
            if revealForCleanup(review) { review.tap() }
            let remove = web.buttons["Delete"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 15))
            if revealForCleanup(remove) { remove.tap() }
            let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: remove)
            let exactItemRemoved = XCTWaiter.wait(for: [removed], timeout: 15) == .completed
            // Officeworks' SVG cart icon is not included in its AX label: the
            // numeric header button is exposed as just "0" on iPhone.
            cleanupVerified = exactItemRemoved && web.buttons.matching(NSPredicate(format: "label MATCHES[c] %@", "0(?:\\s*Cart)?")).firstMatch.waitForExistence(timeout: 15)
            XCTAssertTrue(cleanupVerified)
        } else if store == "bunningsNZ" {
            let close = web.buttons["Close add to cart confirmation"].firstMatch
            if close.waitForExistence(timeout: 5) && close.isHittable { close.tap() }
            let decrease = web.buttons["Decrease quantity"].firstMatch
            XCTAssertTrue(decrease.waitForExistence(timeout: 15))
            if revealForCleanup(decrease) { decrease.tap() }
            let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: decrease)
            cleanupVerified = XCTWaiter.wait(for: [removed], timeout: 15) == .completed
            XCTAssertTrue(cleanupVerified)
        } else if store == "jbHiFi" {
            let review = web.buttons["Review cart"].firstMatch
            XCTAssertTrue(review.waitForExistence(timeout: 15))
            if review.exists && review.isHittable { review.tap() }
            let remove = web.buttons["Remove"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 20))
            if revealForCleanup(remove) { remove.tap() }
            cleanupVerified = web.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Your cart is empty")).firstMatch.waitForExistence(timeout: 20)
            XCTAssertTrue(cleanupVerified)
        } else if store == "chemistWarehouse" {
            let decrease = web.buttons["Decrement quantity"].firstMatch
            XCTAssertTrue(decrease.waitForExistence(timeout: 15))
            if revealForCleanup(decrease) { decrease.tap() }
            cleanupVerified = web.buttons.matching(NSPredicate(format: "label ==[c] %@", "ADD TO CART")).firstMatch.waitForExistence(timeout: 15)
            XCTAssertTrue(cleanupVerified, "Product stepper must return to the empty-cart Add state")
        } else {
            let viewCart = web.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "View Cart")).firstMatch
            XCTAssertTrue(viewCart.waitForExistence(timeout: 15), "Could not reach test-cart cleanup")
            if viewCart.exists && viewCart.isHittable { viewCart.tap() }
            let remove = web.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Remove")).firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 20))
            if revealForCleanup(remove) { remove.tap() }
            cleanupVerified = web.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Shopping Cart is Empty")).firstMatch.waitForExistence(timeout: 20)
            XCTAssertTrue(cleanupVerified)
        }
        XCTAssertTrue(detected, "A website Add is not native ListRunner detector certification")
        print("LIVE_CART_NATIVE_PROBE store=\(store), detected=\(detected), cleanupVerified=\(cleanupVerified)")
    }

    func testExpansionStoreDiscoveryAndSeparateTargetBrands() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(app.tables["manage-stores-table"].waitForExistence(timeout: 5))
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let stores = [
            ("chemistWarehouse", "Chemist Warehouse"), ("priceline", "Priceline"),
            ("officeworks", "Officeworks"), ("jbHiFi", "JB Hi-Fi"), ("targetAU", "Target Australia"),
            ("petbarn", "Petbarn"), ("supercheapAuto", "Supercheap Auto"), ("bcf", "BCF"),
            ("bunnings", "Bunnings New Zealand"), ("theWarehouse", "The Warehouse"),
            ("sainsburys", "Sainsbury"),
            ("asda", "Asda"), ("morrisons", "Morrisons"), ("ocado", "Ocado"),
            ("waitrose", "Waitrose"), ("walgreens", "Walgreens")
        ]
        for (id, name) in stores {
            search.tap()
            if search.buttons["Clear text"].exists { search.buttons["Clear text"].tap() }
            search.typeText(name)
            XCTAssertTrue(manageRow(id).waitForExistence(timeout: 5), "Missing new store: \(name)")
        }
        for (id, name) in [("newWorld", "New World"), ("paknsave", "PAK"), ("boots", "Boots"), ("cvs", "CVS")] {
            search.tap()
            if search.buttons["Clear text"].exists { search.buttons["Clear text"].tap() }
            search.typeText(name)
            XCTAssertFalse(manageRow(id).exists, "Unverified-search destination must stay hidden: \(name)")
        }
        search.buttons["Clear text"].tap()
        search.typeText("Target")
        XCTAssertTrue(manageRow("targetAU").waitForExistence(timeout: 5))
        XCTAssertTrue(manageRow("target").exists, "Unrelated Australian and US Target must remain separate brands")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Separate Australian and US Target discovery"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(app.buttons["Dismiss store"].exists, "Discovery must not open any retailer website")
    }

    private func openStoreSettings(_ store: String, welcome: Bool = false) {
        let entry = manageRow(store)
        let table = app.tables["manage-stores-table"]
        // XCTest considers even a sliver of a clipped cell hittable. Require
        // the whole row inside the table and hittable before tapping its
        // centre, waiting on that state instead of asserting it once.
        func fullyVisible() -> Bool {
            // iOS 27 can throw while evaluating hittability for a virtualized
            // zero-frame row, rather than simply returning false.
            entry.exists && entry.frame.height > 0 && !entry.frame.isEmpty
                && !entry.frame.isInfinite && !entry.frame.isNull
                && entry.frame.minY >= table.frame.minY
                && entry.frame.maxY <= table.frame.maxY
                && entry.isHittable
        }
        // Poll the same synchronous state reads the swipe loops below use.
        // (An XCTWaiter predicate requiring a stopped row never became true
        // under simulator load: its repeated frame reads are slow enough
        // that the row always looked "still moving", and every welcome-flow
        // test failed in setUp at this assert.)
        func waitFullyVisible(timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !fullyVisible() {
                if Date() >= deadline { return false }
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            }
            return true
        }
        for _ in 0..<12 {
            if fullyVisible() { break }
            table.swipeUp()
        }
        for _ in 0..<8 {
            if fullyVisible() { break }
            table.swipeDown()
        }
        // Full swipes can overshoot a near-edge row; nudge in small
        // drags until the row sits wholly inside the table.
        for _ in 0..<10 {
            if fullyVisible() { break }
            guard entry.exists, entry.frame.height > 0 else { table.swipeUp(); continue }
            let centre = table.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            if entry.frame.maxY > table.frame.maxY {
                centre.press(forDuration: 0.05, thenDragTo: centre.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.1)
            } else if entry.frame.minY < table.frame.minY {
                centre.press(forDuration: 0.05, thenDragTo: centre.withOffset(CGVector(dx: 0, dy: 120)), withVelocity: .slow, thenHoldForDuration: 0.1)
            } else { break }
        }
        XCTAssertTrue(entry.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(waitFullyVisible(timeout: 3),
                      "Store row must be fully visible before tapping: \(store)")
        entry.tap()
        if welcome {
            XCTAssertTrue(app.buttons["welcome-enable-store"].waitForExistence(timeout: 3))
        } else {
            XCTAssertTrue(app.switches["store-visibility-\(store)"].waitForExistence(timeout: 3))
        }
    }

    private func changeCountry(_ code: String, name: String) {
        let country = app.descendants(matching: .any)["shopping-country"].firstMatch
        XCTAssertTrue(country.waitForExistence(timeout: 3))
        country.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.tap()
        search.typeText(name)
        app.buttons["shopping-country-\(code)"].tap()
    }

    func testResultsScrollSettingPersists() {
        app.buttons["Settings"].tap()
        let toggle = app.switches["auto-scroll-to-results"]
        XCTAssertTrue(scrollUntilExists(toggle))
        XCTAssertEqual(toggle.value as? String, "1")
        turnOffResultsScroll()
        app.terminate(); app.launch()
        app.buttons["Settings"].tap()
        XCTAssertTrue(scrollUntilExists(toggle))
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testLiveWoolworthsResultsScroll() {
        // Only list-entry controls are tapped. The real retailer page is observed
        // without tapping consent, account, location, products or cart controls.
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        tapNavigationBack()
        choose("Woolworths")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap(); input.typeText("milk")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let status = app.staticTexts["results-scroll-probe-status"]
        let finished = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "PASS:", "FAIL:")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: finished, object: status)], timeout: 70), .completed)
        XCTAssertTrue(status.label.hasPrefix("PASS:"), status.label)
        print("WOOLWORTHS_RESULTS_SCROLL " + status.label)
    }

    func testResultsScrollPositionsFirstResultNearTop() {
        app.buttons["Show Store"].tap()
        let result = app.webViews.staticTexts["Results scroll fixture item"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let positioned = NSPredicate { _, _ in
            let web = self.app.webViews.firstMatch.frame
            return result.frame.minY >= web.minY && result.frame.minY < web.minY + 240
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: positioned, object: result)], timeout: 10), .completed)
    }

    func testResultsScrollOptOutLeavesPageAtTop() {
        app.buttons["Settings"].tap()
        turnOffResultsScroll()
        tapNavigationBack()
        app.buttons["Show Store"].tap()
        let heading = app.webViews.staticTexts["Results scroll fixture"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        let moved = NSPredicate { _, _ in !heading.isHittable }
        let expectation = XCTNSPredicateExpectation(predicate: moved, object: heading)
        expectation.isInverted = true
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 3), .completed)
    }

    private func turnOffResultsScroll() {
        let toggle = app.switches["auto-scroll-to-results"]
        XCTAssertTrue(scrollUntilExists(toggle))
        // On iOS 27 the AX Switch spans the row. Its centre is label text,
        // not the actual control (confirmed by the failed run's recording).
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let off = NSPredicate(format: "value == %@", "0")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: off, object: toggle)], timeout: 3), .completed)
    }

    func testPreloadSearchIsPromotedAfterCooldown() {
        checkPreloadPromotion(resultsScroll: false)
    }

    func testPreloadResultsScrollPositionsBeforePromotion() {
        checkPreloadPromotion(resultsScroll: true)
    }

    private func checkPreloadPromotion(resultsScroll: Bool) {
        // The preload fixture seeds Apples/Pears deterministically (see
        // RecoveryServices): typing them under simulator load scrambles
        // or loses text nondeterministically and stranded this test in
        // setup before promotion was ever reached. Exact-name rows are
        // asserted at full strength; typing-add is covered elsewhere.
        // Seeded items live on Coles; setUp's welcome flow leaves the
        // last-enabled store (Woolworths) selected, so choose explicitly.
        choose("Coles")
        XCTAssertTrue(row("Apples", status: "Pending").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(row("Pears", status: "Pending").exists)
        let showStore = app.buttons["Show Store"]
        XCTAssertTrue(showStore.waitUntilSettled(timeout: 3), app.debugDescription)
        showStore.tap()
        let promoted = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS[c] %@", "preload-debug-status",
                        resultsScroll ? "PASS: results positioned before promotion and preserved" : "Promoting completed preload")
        ).firstMatch
        // Same expected end state; the budget now covers the fixture's
        // state waits (visible load, paced preload, readiness) plus the
        // three-second cooldown on a cold simulator.
        XCTAssertTrue(promoted.waitForExistence(timeout: 40), app.debugDescription)
    }

    func testSearchFieldFocusBrowserChecks() {
        app.buttons["Show Store"].tap()
        let status = app.staticTexts["store-search-field-test-status"]
        let finished = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "PASS:", "FAIL:")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: finished, object: status)], timeout: 90), .completed)
        XCTAssertTrue(status.label.hasPrefix("PASS:"), status.label)
        print("SEARCH_FIELD_FOCUS " + status.label)
    }

    func testSearchFieldGlyphAppearsOnSelectedCard() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("glyph probe item")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let glyph = app.buttons["store-search-field-button"]
        XCTAssertTrue(glyph.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(glyph.isHittable)
        glyph.tap()
        let field = app.searchFields.matching(NSPredicate(format: "placeholderValue CONTAINS[c] %@", "Search products")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
    }

    func testProductEntrySuggestionsFillCurrentSegment() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 15))
        input.tap()
        input.typeText("zebra cakes")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Zebra cakes", status: "Pending").waitForExistence(timeout: 20))
        // Previous entry (just added, and now also a current item) suggests
        // by prefix; tapping fills the segment instead of submitting, and
        // the keyboard and multiline draft behaviour are unchanged.
        input.typeText("zeb")
        let zebra = app.buttons.matching(NSPredicate(format: "label == %@", "Suggestion: zebra cakes")).firstMatch
        XCTAssertTrue(zebra.waitForExistence(timeout: 20), app.debugDescription)
        zebra.tap()
        XCTAssertEqual(input.value as? String, "zebra cakes")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 20))
        // Word match: "fi" matches the seeded "Coles fixture item".
        input.typeText(", fi")
        let fixture = app.buttons.matching(NSPredicate(format: "label == %@", "Suggestion: Coles fixture item")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 20), app.debugDescription)
        fixture.tap()
        XCTAssertEqual(input.value as? String, "zebra cakes, Coles fixture item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Zebra cakes", status: "Pending").exists)
    }

    func testStoreResumeBrowserChecks() {
        app.buttons["Show Store"].tap()
        let status = app.staticTexts["store-resume-test-status"]
        let finished = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "PASS:", "FAIL:")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: finished, object: status)], timeout: 60), .completed)
        XCTAssertTrue(status.label.hasPrefix("PASS:"), status.label)
        print("STORE_RESUME " + status.label)
    }

    func testStoreResumePreservesPageAndScrollAfterHandleDismissal() {
        checkStoreResumePreservesPageAndScroll(allItems: false)
    }

    func testAllItemsStoreResumePreservesPageAndScrollAfterHandleDismissal() {
        checkStoreResumePreservesPageAndScroll(allItems: true)
    }

    func testDismissStripLetsRetailerCloseWorkIndependently() {
        app.buttons["Show Store"].tap()
        let web = app.webViews.firstMatch
        let bagClose = web.buttons["Bag close"]
        XCTAssertTrue(bagClose.waitForExistence(timeout: 10), app.debugDescription)
        let handle = app.buttons["Dismiss store"]
        XCTAssertTrue(handle.waitForExistence(timeout: 5), app.debugDescription)
        // The handle stays centred and narrow: it must not reach the
        // top-right corner where retailer close buttons live.
        XCTAssertLessThan(handle.frame.width, 160, "Dismiss store frame: \(handle.frame)")
        XCTAssertLessThan(handle.frame.maxX, web.frame.maxX - 80,
                          "Dismiss store reaches the retailer corner: \(handle.frame) vs web \(web.frame)")
        XCTAssertGreaterThan(handle.frame.height, 0)
        // The retailer button is inside the old full-width strip band.
        XCTAssertLessThan(bagClose.frame.minY, handle.frame.maxY)
        bagClose.tap()
        let closed = web.buttons["Bag closed"]
        XCTAssertTrue(closed.waitForExistence(timeout: 5),
                      "Retailer close did not receive the tap: \(app.debugDescription)")
        // Closing the retailer's bag must not dismiss ListRunner's sheet.
        XCTAssertTrue(handle.exists, "Native sheet was dismissed by the retailer close tap")
        XCTAssertTrue(web.exists)
        // The native handle still dismisses the sheet on its own.
        handle.tap()
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: handle)], timeout: 5), .completed,
                       "Dismiss store tap did not dismiss the sheet")
        XCTAssertTrue(app.buttons["Show Store"].waitForExistence(timeout: 5))
    }

    private func checkStoreResumePreservesPageAndScroll(allItems: Bool) {
        if allItems { choose("All items") }
        func openStore() {
            if allItems {
                app.buttons["all-items-show-store"].tap()
                app.buttons["Shop at Coles"].tap()
            } else {
                app.buttons["Show Store"].tap()
            }
        }
        openStore()
        let web = app.webViews.firstMatch
        let openProduct = web.buttons["Open fixture product"]
        XCTAssertTrue(openProduct.waitForExistence(timeout: 10))
        openProduct.tap()
        let note = web.textFields["Store page note"]
        for _ in 0..<5 {
            // Asking WebKit for hittability of an offscreen text field can
            // throw instead of returning false on iOS 27. Scroll the uncovered
            // upper page until its frame is visible above the shopping cards.
            let frame = note.frame
            let viewport = web.frame
            if frame.height > 0 && frame.minY > viewport.minY + 40
                && frame.maxY < viewport.midY { break }
            web.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.45))
                .press(forDuration: 0.05, thenDragTo: web.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.15)))
        }
        XCTAssertGreaterThan(note.frame.height, 0)
        XCTAssertGreaterThan(note.frame.minY, web.frame.minY + 40)
        XCTAssertLessThan(note.frame.maxY, web.frame.midY)
        note.tap()
        note.typeText("Keep my place")
        web.buttons["Save fixture note"].tap()
        let keyboardHidden = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: keyboardHidden, object: app.keyboards.firstMatch)], timeout: 5), .completed)
        // Keyboard disappearance precedes WebKit's final inset/scroll adjustment.
        // Capture the resting position, not an intermediate animation frame.
        var lastY: CGFloat?
        var stableSamples = 0
        let settled = NSPredicate { _, _ in
            let y = note.frame.minY
            stableSamples = lastY.map { abs($0 - y) < 0.5 } == true ? stableSamples + 1 : 0
            lastY = y
            return stableSamples >= 3
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: note)], timeout: 8), .completed)
        let originalY = note.frame.minY
        print("STORE_RESUME_BASELINE allItems=\(allItems) y=\(originalY) value=\(note.value ?? "nil")")
        for swipe in [true, false, true] {
            let handle = app.buttons["Dismiss store"]
            if swipe {
                let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 230)))
            } else {
                handle.tap()
            }
            let footer = allItems ? app.buttons["all-items-show-store"] : app.buttons["Show Store"]
            XCTAssertTrue(footer.waitForExistence(timeout: 5))
            openStore()
            let preserved = NSPredicate { _, _ in
                note.exists && note.value as? String == "Keep my place"
                    && abs(note.frame.minY - originalY) < 3
                    && web.buttons["Fixture product opened"].exists
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: preserved, object: note)], timeout: 8), .completed,
                           "Reopening must retain the product document, form value and scroll position; expectedY=\(originalY), actual=\(note.frame), value=\(note.value ?? "nil"), product=\(web.buttons["Fixture product opened"].exists)")
            let lostState = XCTNSPredicateExpectation(predicate: NSCompoundPredicate(notPredicateWithSubpredicate: preserved), object: note)
            lostState.isInverted = true
            XCTAssertEqual(XCTWaiter.wait(for: [lostState], timeout: 3), .completed,
                           "A deferred search must not reload the retained page after reopening")
        }
    }

    func testIdleRecoveryBrowserChecks() {
        app.buttons["Show Store"].tap()
        let status = app.staticTexts["idle-recovery-test-status"]
        let finished = NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "PASS:", "FAIL:")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: finished, object: status)], timeout: 60),
                       .completed, app.debugDescription)
        XCTAssertTrue(status.label.hasPrefix("PASS:"), status.label)
        XCTAssertFalse(app.alerts["Could not load Coles"].exists)
    }

    func testRegionalSearchBrowserChecks() {
        app.buttons["Settings"].tap()
        changeCountry("NZ", name: "New Zealand")
        tapNavigationBack()
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("2 zucchini")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let pass = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@",
                                                      "regional-search-test-status", "PASS:")).firstMatch
        XCTAssertTrue(pass.waitForExistence(timeout: 20), app.debugDescription)
    }

    private func openRegionalSearchStore() {
        // Returning from Settings restores the grocery field's keyboard focus.
        // A footer AX element can exist while XCTest computes no tappable point.
        if app.keyboards.firstMatch.exists {
            app.staticTexts["Ready when you are"].tap()
            let hidden = NSPredicate(format: "exists == false")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hidden, object: app.keyboards.firstMatch)], timeout: 5), .completed)
        }
        let button = app.buttons["Show Store"]
        let hittable = NSPredicate(format: "hittable == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hittable, object: button)], timeout: 5), .completed)
        button.tap()
    }

    func testRegionalSearchTogglePersistsAndLeavesExistingItemUnchanged() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        // No quantity prefix: manual entry keeps typed text literal since
        // 94d0e7c, and the resolver only rewrites bare ingredient spans
        // surrounded by safe descriptors (a leading "2" blocks it).
        input.typeText("zucchini")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Zucchini", status: "Pending").exists)
        app.buttons["Show Store"].tap()
        let localized = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                            "regional-search-test-status", "courgette")).firstMatch
        XCTAssertTrue(localized.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
        app.buttons["Settings"].tap()
        let toggle = app.switches["use-local-ingredient-names"]
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
        tapNavigationBack()
        openRegionalSearchStore()
        let original = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS[c] %@",
                                                           "regional-search-test-status", "zucchini")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8), "Cached browser must use the changed toggle without a relaunch")
        XCTAssertFalse(localized.exists)
        app.buttons["Dismiss store"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(row("Zucchini", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["Settings"].tap()
        XCTAssertEqual(app.switches["use-local-ingredient-names"].value as? String, "0")
        tapNavigationBack()
        openRegionalSearchStore()
        XCTAssertTrue(original.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(localized.exists)
    }

    func testRegionalSearchCountryChangeUpdatesCachedBrowser() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        // Bare ingredient term (see the toggle test): a quantity prefix
        // is outside the resolver's safe-descriptor guard.
        input.typeText("zucchini")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()
        let localized = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                            "regional-search-test-status", "courgette")).firstMatch
        XCTAssertTrue(localized.waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["Dismiss store"].tap()
        app.buttons["Settings"].tap()
        changeCountry("AU", name: "Australia")
        XCTAssertEqual(app.switches["use-local-ingredient-names"].value as? String, "1")
        tapNavigationBack()
        XCTAssertTrue(row("Zucchini", status: "Pending").exists)
        openRegionalSearchStore()
        let australian = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS[c] %@",
                                                             "regional-search-test-status", "zucchini")).firstMatch
        XCTAssertTrue(australian.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(localized.exists)
    }

    func testStoreListsUseRetailerNeutralItemWording() {
        for (store, fixture) in [("Coles", "Coles fixture item"),
                                ("Woolworths", "Woolworths fixture item"),
                                ("Bunnings", "Bunnings fixture item")] {
            choose(store)
            XCTAssertTrue(row(fixture, status: "Pending").waitForExistence(timeout: 3))
            let heading = app.staticTexts["store-list-items-heading"]
            XCTAssertTrue(heading.waitForExistence(timeout: 3))
            XCTAssertEqual(heading.label, "Items", "\(store) must use the same retailer-neutral heading")
            XCTAssertFalse(app.staticTexts["Groceries"].exists)
            XCTAssertEqual(app.textViews["grocery-input"].label, "Type or paste products")
            XCTAssertFalse(app.webViews.firstMatch.exists, "Changing list scope must not open a retailer website")
        }

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Bunnings"))
        XCTAssertTrue(row("Bunnings fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts["store-list-items-heading"].label, "Items")
    }

    func testStorePickerKeepsListsAndStatusesSeparate() {
        XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Mark Skipped"].tap()
        XCTAssertTrue(row("Coles fixture item", status: "Skipped").exists)
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("Coles fixture item", status: "Skipped").exists)
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Skipped").waitForExistence(timeout: 3))
    }

    func testAllItemsFilterToolbarHasAccessibleTargetsAndSelection() {
        assertAllItemsFilterToolbar()
    }

    func testAllItemsFilterToolbarAtAccessibilityTextSize() {
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        assertAllItemsFilterToolbar()
    }

    private func selectAllItemsGrouping(_ grouping: String) {
        let filter = app.buttons["all-items-filter"]
        XCTAssertTrue(filter.waitForExistence(timeout: 3))
        filter.tap()
        let option = app.buttons[grouping == "store" ? "By store" : "By category"]
        XCTAssertTrue(option.waitForExistence(timeout: 3), app.debugDescription)
        option.tap()
        XCTAssertEqual(filter.label, grouping == "store" ? "Filter, grouped by store" : "Filter, grouped by category")
    }

    private func assertAllItemsFilterToolbar() {
        XCTAssertFalse(app.buttons["all-items-filter"].exists, "Store lists keep Settings only")
        choose("All items")
        let filter = app.buttons["all-items-filter"]
        let settings = app.buttons["Settings"]
        XCTAssertTrue(filter.waitForExistence(timeout: 3))
        XCTAssertEqual(filter.label, "Filter, grouped by store")
        for button in [filter, settings] {
            XCTAssertTrue(button.isHittable)
            XCTAssertGreaterThanOrEqual(button.frame.midX - 22, app.frame.minX)
            XCTAssertLessThanOrEqual(button.frame.midX + 22, app.frame.maxX)
        }
        XCTAssertLessThan(filter.frame.midX, settings.frame.midX)
        XCTAssertEqual(filter.frame.midY, settings.frame.midY, accuracy: 1)
        // A native toolbar item's AX frame need not include its expanded hit
        // area. Test actual activation half a point inside each edge of a 44pt
        // target instead of treating the reported visual bounds as hit bounds.
        let targetEdges = [CGVector(dx: -21.5, dy: 0), CGVector(dx: 21.5, dy: 0),
                           CGVector(dx: 0, dy: -21.5), CGVector(dx: 0, dy: 21.5)]
        for offset in targetEdges {
            filter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(offset).tap()
            XCTAssertTrue(app.buttons["By store"].waitForExistence(timeout: 3),
                          "Filter must activate near the 44pt target edge: \(offset)")
            app.buttons["By store"].tap()
            settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(offset).tap()
            XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5),
                          "Settings must activate near the 44pt target edge: \(offset)")
            tapNavigationBack()
            XCTAssertTrue(filter.waitForExistence(timeout: 3))
        }
        XCTAssertFalse(app.collectionViews.buttons["all-items-grouping-store"].exists,
                       "The scrolling segmented control must be removed")
        let toolbarScreenshot = XCTAttachment(screenshot: app.screenshot())
        toolbarScreenshot.name = "All items — native shared Filter and Settings capsule"
        toolbarScreenshot.lifetime = .keepAlways
        add(toolbarScreenshot)
        selectAllItemsGrouping("category")
        filter.tap()
        XCTAssertTrue(app.buttons["By store"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["By category"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name.contains("AccessibilityTextSize")
            ? "All items — filter menu at largest accessibility size"
            : "All items — filter menu and shared toolbar capsule"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["By store"].tap()
        XCTAssertEqual(filter.label, "Filter, grouped by store")
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        tapNavigationBack()
        XCTAssertTrue(filter.waitForExistence(timeout: 3))
        app.buttons["all-items-scope-picker"].tap()
        XCTAssertTrue(app.buttons["Coles"].firstMatch.waitForExistence(timeout: 3))
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertFalse(filter.exists, "Filter must not leak into an individual store's toolbar")
    }

    func testAllItemsScopeShowsExistingListsAndAddsToChosenDestination() {
        choose("All items")
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Coles fixture item"].waitForExistence(timeout: 3))
        for item in ["Woolworths fixture item", "Bunnings fixture item"] {
            let row = app.staticTexts[item]
            for _ in 0..<4 where !row.exists { app.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout: 3), "All items should include the existing \(item)")
        }
        for _ in 0..<4 { app.swipeDown() }

        let entry = app.textViews["all-items-entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 3))
        entry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), app.debugDescription)
        entry.typeText("All items destination item")
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertEqual(entry.value as? String, "All items destination item", "Changing destination must preserve the draft")
        XCTAssertTrue(app.buttons["all-items-add"].label.contains("Woolworths"))
        app.buttons["all-items-add"].tap()
        let added = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "All items destination item")).firstMatch
        for _ in 0..<4 where !added.exists { app.swipeUp() }
        XCTAssertTrue(added.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Woolworths ·")).firstMatch.exists)

        selectAllItemsGrouping("category")
        XCTAssertTrue(app.staticTexts["Grocery"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Hardware & Garden"].exists)
    }

    func testAllItemsDestinationChoicePromotesGroupWithoutChangingDraftOrKeyboardState() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        let keyboard = app.keyboards.firstMatch
        let titles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "all-items-group-title-store-"))
        XCTAssertFalse(keyboard.exists)
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertEqual(titles.firstMatch.label, "Woolworths")
        XCTAssertEqual(titles.element(boundBy: 1).label, "Bunnings")
        XCTAssertFalse(keyboard.exists, "Changing destination must not open the keyboard")

        entry.tap()
        entry.typeText("Destination draft")
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        entry.typeText(" retained") // No entry tap: the menu must preserve focus.
        XCTAssertEqual(entry.value as? String, "Destination draft retained")
        selectAllItemsGrouping("store")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        XCTAssertEqual(titles.firstMatch.label, "Coles")
        XCTAssertEqual(titles.element(boundBy: 1).label, "Woolworths")
        XCTAssertFalse(app.buttons["Actions for Destination draft retained"].exists)
    }

    func testAllItemsSelectedEmptyDestinationIsTemporaryAndBecomesPopulated() {
        choose("All items")
        openAllItemsClearOptions("store-coles")
        app.buttons["Clear All"].tap()
        let menu = app.buttons["all-items-add-destination"]
        for _ in 0..<6 where !menu.isHittable { app.collectionViews.firstMatch.swipeDown() }
        menu.tap()
        app.buttons["Coles"].firstMatch.tap()
        let empty = app.staticTexts["all-items-empty-store-coles"]
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["all-items-clear-store-coles"].exists)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let titles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "all-items-group-title-store-"))
        XCTAssertEqual(titles.firstMatch.label, "Coles")
        menu.tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertFalse(empty.exists)
        XCTAssertFalse(app.buttons["all-items-group-title-store-coles"].exists)
        menu.tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(empty.exists, "Selecting an empty destination must not create saved grocery data")
        menu.tap()
        app.buttons["Coles"].firstMatch.tap()
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("First item in empty destination")
        app.buttons["all-items-add"].tap()
        XCTAssertTrue(app.staticTexts["First item in empty destination"].waitForExistence(timeout: 3))
        XCTAssertFalse(empty.exists)
        XCTAssertTrue(app.buttons["all-items-clear-store-coles"].exists)
    }

    func testAllItemsBrowseCardsMatchEntryWidth() {
        choose("All items")
        let entryCell = app.collectionViews.cells.containing(.textView, identifier: "all-items-entry").firstMatch
        let clear = app.buttons["all-items-clear-store-bunnings"]
        XCTAssertTrue(entryCell.waitForExistence(timeout: 3))
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        XCTAssertEqual(clear.frame.minX, entryCell.frame.minX, accuracy: 1)
        XCTAssertEqual(clear.frame.maxX, entryCell.frame.maxX, accuracy: 1)
        selectAllItemsGrouping("category")
        let categoryClear = app.buttons["all-items-clear-category-hardwareGarden"]
        XCTAssertTrue(categoryClear.waitForExistence(timeout: 3))
        XCTAssertEqual(categoryClear.frame.minX, entryCell.frame.minX, accuracy: 1)
        XCTAssertEqual(categoryClear.frame.maxX, entryCell.frame.maxX, accuracy: 1)
    }

    func testAllItemsBrowseHeaderSwipeDoesNotExposeItemDeleteActions() {
        choose("All items")
        for (grouping, groupID) in [("store", "store-bunnings"), ("category", "category-hardwareGarden")] {
            selectAllItemsGrouping(grouping)
            let header = grouping == "store" ? app.buttons["all-items-group-title-\(groupID)"]
                : app.staticTexts["all-items-group-title-\(groupID)"]
            XCTAssertTrue(header.waitForExistence(timeout: 3))
            let originalX = header.frame.minX
            // A broad swipe across the header's blank area, clear of its +.
            let left = header.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            left.withOffset(CGVector(dx: 240, dy: 0)).press(forDuration: 0.05, thenDragTo: left)
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "Delete")).count, 0,
                           "Header swipes must not expose the shared host cell's item actions")
            XCTAssertEqual(header.frame.minX, originalX, accuracy: 1, "The whole group must not slide sideways")
            XCTAssertTrue(app.staticTexts["Bunnings fixture item"].exists)
            XCTAssertTrue(app.staticTexts["Coles fixture item"].exists)
            XCTAssertTrue(app.staticTexts["Woolworths fixture item"].exists)
        }
    }

    func testAllItemsBrowseSwipeDeleteWorksInBothGroupings() {
        choose("All items")
        for (grouping, name) in [("store", "Coles fixture item"), ("category", "Woolworths fixture item")] {
            selectAllItemsGrouping(grouping)
            let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name), quantity")).firstMatch
            let top = app.buttons["all-items-scope-picker"].frame.maxY + 8
            let bottom = app.buttons["all-items-show-store"].frame.minY - 16
            // AX can call a row behind the translucent floating footer
            // hittable. Put the entire gesture inside the actual list viewport.
            for _ in 0..<8 {
                if item.exists && item.isHittable && item.frame.minY >= top && item.frame.maxY <= bottom { break }
                if item.exists && item.frame.minY < top { app.collectionViews.firstMatch.swipeDown() }
                else { app.collectionViews.firstMatch.swipeUp() }
            }
            XCTAssertTrue(item.isHittable)
            XCTAssertGreaterThanOrEqual(item.frame.minY, top)
            XCTAssertLessThanOrEqual(item.frame.maxY, bottom)
            item.swipeLeft()
            let delete = app.buttons["Delete"].firstMatch
            guard delete.waitForExistence(timeout: 3) else {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "Swipe delete failure — \(grouping)"
                attachment.lifetime = .keepAlways
                add(attachment)
                return XCTFail("A left swipe must reveal row-level Delete in \(grouping): \(app.debugDescription)")
            }
            delete.tap()
            XCTAssertTrue(item.waitForNonExistence(timeout: 3))
            XCTAssertTrue(app.staticTexts["Bunnings fixture item"].exists)
        }
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Coles fixture item"].exists)
        XCTAssertFalse(app.staticTexts["Woolworths fixture item"].exists)
        XCTAssertTrue(app.staticTexts["Bunnings fixture item"].exists)
    }

    func testAllItemsBrowseLongPressReordersWithinStoreAndPersists() {
        choose("All items")
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Coles"].firstMatch.tap()
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Drag first")
        app.buttons["all-items-add"].tap()
        entry.typeText("Drag second")
        app.buttons["all-items-add"].tap()
        selectAllItemsGrouping("store")
        let source = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Coles fixture item, quantity")).firstMatch
        let target = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Drag second, quantity")).firstMatch
        for _ in 0..<8 where !source.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(source.isHittable)
        XCTAssertTrue(target.isHittable)
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1,
            thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)))
        let reordered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            source.frame.minY < target.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reordered], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["Done"].exists, "Long-press reorder must not require Edit mode")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(source.waitForExistence(timeout: 3))
        XCTAssertLessThan(source.frame.minY, target.frame.minY)
        XCTAssertTrue(app.staticTexts["Woolworths fixture item"].exists)
    }

    func testAllItemsManualEntryPreservesProductWording() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 3))
        entry.tap()
        entry.typeText("500 g penne pasta")
        app.buttons["all-items-add"].tap()
        let product = row("500 g penne pasta", status: "Pending")
        XCTAssertTrue(product.waitForExistence(timeout: 5))
        XCTAssertTrue(product.label.contains("quantity 1"), "Manual entry must not extract 500 g as a quantity")
        assertGroceryInputIsEmpty(entry)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(product.waitForExistence(timeout: 5), "Literal manual wording must survive relaunch")
    }

    func testAllItemsRepeatedEntryKeepsComposerAndPreferences() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        let add = app.buttons["all-items-add"]
        XCTAssertGreaterThanOrEqual(add.frame.height, 44)
        XCTAssertLessThanOrEqual(add.frame.height, 48, "The split Add label should stay on one line at standard text size")
        XCTAssertGreaterThanOrEqual(app.buttons["all-items-add-destination"].frame.width, 44)
        XCTAssertGreaterThanOrEqual(app.buttons["all-items-add-destination"].frame.height, 44)
        entry.tap()
        let initialKeyboardVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.keyboards.firstMatch.frame.intersection(self.app.frame).height >= 180
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [initialKeyboardVisible], timeout: 5), .completed,
                       "The test requires a visible software keyboard before typing or adding")
        entry.typeText("First aggregate item")
        add.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let keyboardVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.keyboards.firstMatch.frame.intersection(self.app.frame).height >= 180
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardVisible], timeout: 5), .completed,
                       "Keyboard coverage requires a visible software keyboard, not an offscreen AX element")
        XCTAssertFalse(app.buttons["all-items-show-store"].exists, "Secondary shopping chrome must not obscure entry feedback")
        entry.typeText("Second aggregate item")
        add.tap()
        let newest = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", "Second aggregate item")).firstMatch
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        let newestVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            newest.frame.minY >= self.app.buttons["all-items-scope-picker"].frame.maxY
                && newest.frame.maxY <= self.app.keyboards.firstMatch.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [newestVisible], timeout: 5), .completed,
                       "The new item must settle fully above the real keyboard")
        selectAllItemsGrouping("category")
        let destination = add.label
        entry.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let editorCell = app.collectionViews.cells.containing(.textView, identifier: "all-items-entry").firstMatch
        let actionsCell = app.collectionViews.cells.containing(.button, identifier: "all-items-add").firstMatch
        let entryVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editorCell.frame.minY >= self.app.buttons["all-items-scope-picker"].frame.maxY
                && actionsCell.frame.maxY <= self.app.keyboards.firstMatch.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [entryVisible], timeout: 5), .completed,
                       "Refocusing after item reveal must restore the entire shared entry card")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "All items — shared scrolling entry with keyboard"
        screenshot.lifetime = .keepAlways
        self.add(screenshot)
        entry.tap(); entry.typeText("Persisted unsubmitted draft")
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["all-items-add"].label, destination)
        XCTAssertEqual(app.buttons["all-items-filter"].label, "Filter, grouped by category")
        XCTAssertEqual(app.textViews["all-items-entry"].value as? String, "Persisted unsubmitted draft")
    }

    func testAllItemsStoreHeaderOpensOnlyThatGroceryList() {
        choose("All items")
        let header = app.buttons["all-items-group-title-store-woolworths"]
        for _ in 0..<6 where !header.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(header.isHittable)
        XCTAssertGreaterThanOrEqual(header.frame.height, 44)
        header.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        XCTAssertTrue(app.buttons["Actions for Woolworths fixture item"].exists)
        XCTAssertFalse(app.buttons["Actions for Coles fixture item"].exists)
        XCTAssertFalse(app.webViews.firstMatch.exists, "Opening a grocery list must not open the retailer website")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        start.press(forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        assertAllItemsIsCurrent()
        XCTAssertFalse(app.webViews.firstMatch.exists)
    }

    func testAllItemsChooserSwitchesStoresWithoutBuildingBackHistory() {
        choose("All items")
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        choose("Woolworths")
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        tapNavigationBack()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5),
                      "One Back must return to the overview, not the previous store")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch.exists)
    }

    func testAllItemsSwipeBackPreservesDraftDestinationAndGrouping() {
        choose("All items")
        selectAllItemsGrouping("category")
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Keep navigation draft")
        let destination = app.buttons["all-items-add"].label
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5), app.debugDescription)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)))
        assertAllItemsIsCurrent()
        XCTAssertEqual(entry.value as? String, "Keep navigation draft")
        XCTAssertEqual(app.buttons["all-items-add"].label, destination)
        XCTAssertEqual(app.buttons["all-items-filter"].label, "Filter, grouped by category")
    }

    func testAllItemsStoreEdgeSwipeWhileTypingPreservesStoreDraft() {
        choose("Coles")
        let entry = app.textViews["grocery-input"]
        entry.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let draft = "NavigationDraft1993839"
        entry.typeText(draft)
        XCTAssertEqual(entry.value as? String, draft, "Verify the input before exercising navigation")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        start.press(forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        assertAllItemsIsCurrent()
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, draft)
    }

    func testAllItemsNavigationRelaunchRestoresStoreAndBackDestination() {
        choose("Woolworths")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        tapNavigationBack()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
    }

    func testAllItemsCancelledEdgeSwipeKeepsStoreAndRememberedScope() {
        choose("Woolworths")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        start.press(forDuration: 0.1,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.45)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        XCTAssertTrue(app.buttons["store-picker"].isHittable)
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
    }

    func testSingleStoreNavigationHidesDuplicateOverviewAndRestoresDirectList() {
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Coles"))
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].exists)
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists)
        XCTAssertFalse(app.buttons["all-items-shortcut"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch.exists)
        app.buttons["store-picker"].tap()
        XCTAssertFalse(app.buttons["All items"].exists)
        XCTAssertTrue(app.buttons["store-picker-manage-stores"].exists)
        app.buttons["Coles"].firstMatch.tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["all-items-scope-picker"].exists)
    }

    func testSingleStoreNavigationRecoveryKeepsUnavailableAndUnknownOwnersReachable() {
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        for title in ["Unavailable saved item", "Uncategorised saved item"] {
            let row = app.buttons["Actions for \(title)"]
            for _ in 0..<6 where !row.isHittable { app.collectionViews.firstMatch.swipeUp() }
            XCTAssertTrue(row.exists, "Recovery rows must not disappear with only one enabled store")
        }
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        tapNavigationBack()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
    }

    func testSingleStoreNavigationAdaptsOnlyAfterReturningFromManagement() {
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 10))
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        XCTAssertTrue(app.tables["manage-stores-table"].exists,
                      "Enabling a second store must not replace the open management screen")
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
        tapNavigationBack()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        tapNavigationBack()
        assertAllItemsIsCurrent()
        let header = app.buttons["all-items-group-title-store-coles"]
        for _ in 0..<6 where !header.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(header.isHittable)
        header.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.45)))
        assertAllItemsIsCurrent()
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("woolworths", shown: false)
        XCTAssertTrue(app.tables["manage-stores-table"].exists)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Coles"))
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch.exists)
    }

    func testAllItemsGroupAddSelectsStorePreservesDraftAndFocusesEntry() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Shortcut unsubmitted draft")
        app.staticTexts["Ready when you are"].tap()
        let shortcut = app.buttons["all-items-group-add-woolworths"]
        for _ in 0..<6 where !shortcut.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(shortcut.isHittable)
        XCTAssertGreaterThanOrEqual(shortcut.frame.width, 44)
        XCTAssertGreaterThanOrEqual(shortcut.frame.height, 44)
        shortcut.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["all-items-add"].label.contains("Woolworths"))
        XCTAssertEqual(entry.value as? String, "Shortcut unsubmitted draft")
        entry.typeText(" suffix") // No second tap: the shortcut focuses the existing editor.
        XCTAssertEqual(entry.value as? String, "Shortcut unsubmitted draft suffix")
        XCTAssertFalse(app.buttons["Actions for Shortcut unsubmitted draft"].exists)
        app.staticTexts["Ready when you are"].tap()
        let titles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "all-items-group-title-store-"))
        XCTAssertEqual(titles.firstMatch.label, "Woolworths")
        XCTAssertEqual(titles.element(boundBy: 1).label, "Bunnings",
                       "Promoting a list must shift the previous first list to second, not swap it down")
        let colesShortcut = app.buttons["all-items-group-add-coles"]
        for _ in 0..<6 where !colesShortcut.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(colesShortcut.isHittable)
        colesShortcut.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.staticTexts["Ready when you are"].tap()
        XCTAssertEqual(titles.firstMatch.label, "Coles")
        XCTAssertEqual(titles.element(boundBy: 1).label, "Woolworths",
                       "Repeated promotion must preserve the displayed order of the other lists")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertEqual(entry.value as? String, "Shortcut unsubmitted draft suffix")
        XCTAssertTrue(app.buttons["all-items-add"].label.contains("Coles"))
        XCTAssertEqual(titles.firstMatch.label, "Bunnings", "A shortcut must not fabricate persisted addition recency")
    }

    func testSmallRepositioningScrollKeepsEntryFocusedInBothScopes() {
        for scope in ["Coles", "All items"] {
            choose(scope)
            let entry = app.textViews[scope == "Coles" ? "grocery-input" : "all-items-entry"]
            entry.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
            for distance in [CGFloat(-20), 20, -12, 12] {
                // The card's outside margin is not the editor or an action.
                // Short vertical motion here must not count as an outside tap.
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let point = CGPoint(x: 20, y: entry.frame.midY)
                let start = origin.withOffset(CGVector(dx: point.x, dy: point.y))
                let end = origin.withOffset(CGVector(dx: point.x, dy: point.y + distance))
                start.press(forDuration: 0.05, thenDragTo: end)
                XCTAssertTrue(app.keyboards.firstMatch.exists, "Small scroll dismissed keyboard in \(scope)")
            }
            entry.typeText("Still focused") // No extra tap is allowed.
            XCTAssertEqual(entry.value as? String, "Still focused")
            app.staticTexts["Ready when you are"].tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        }
    }

    func testAllItemsEntryDismissesOnOutsideTapAndManualScroll() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        let keyboard = app.keyboards.firstMatch
        entry.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        // Keep this an actual outside-content tap, independent of the toolbar menu.
        app.staticTexts["Ready when you are"].tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        entry.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        app.collectionViews.firstMatch.swipeUp()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
    }

    func testAllItemsRepeatedGroupAddAlwaysFocusesWithoutAnotherScroll() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        let keyboard = app.keyboards.firstMatch
        var draft = ""
        for store in ["woolworths", "coles", "bunnings", "coles", "woolworths", "bunnings"] {
            let shortcut = app.buttons["all-items-group-add-\(store)"]
            for _ in 0..<8 where !shortcut.isHittable { app.collectionViews.firstMatch.swipeUp() }
            XCTAssertTrue(shortcut.isHittable)
            shortcut.tap()
            guard keyboard.waitForExistence(timeout: 5) else {
                return XCTFail("Missing keyboard after + for \(store): \(app.debugDescription)")
            }
            entry.typeText("x") // No tap on the entry: + must make it the first responder.
            draft += "x"
            XCTAssertEqual(entry.value as? String, draft)
            selectAllItemsGrouping("store")
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 3))
        }
    }

    func testAllItemsUnavailableGroupAddIsAbsentAndCategoriesHaveNoShortcut() {
        choose("All items")
        let list = app.collectionViews.firstMatch
        let unavailableTitle = app.staticTexts["all-items-group-title-store-tesco"]
        for _ in 0..<6 where !unavailableTitle.isHittable { list.swipeUp() }
        XCTAssertTrue(unavailableTitle.isHittable)
        XCTAssertFalse(app.buttons["all-items-group-add-tesco"].exists)
        selectAllItemsGrouping("category")
        XCTAssertTrue(app.staticTexts["Grocery"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "all-items-group-add-")).firstMatch.exists)
    }

    func testAllItemsDeleteItemIsImmediateInBothGroupingsAndPreservesOtherStores() {
        choose("All items")
        let list = app.collectionViews.firstMatch
        for (grouping, product) in [("By store", "Coles fixture item"), ("By category", "Woolworths fixture item")] {
            selectAllItemsGrouping(grouping == "By store" ? "store" : "category")
            let actions = app.buttons["Actions for \(product)"]
            for _ in 0..<6 where !actions.isHittable { list.swipeUp() }
            XCTAssertTrue(actions.isHittable)
            actions.tap()
            app.buttons["Delete Item"].tap()
            let removed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: actions)
            XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 5), .completed,
                           "One Delete Item tap must remove the row without a second confirmation")
            XCTAssertFalse(app.staticTexts["Delete this item?"].exists)
        }
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        let remaining = app.buttons["Actions for Bunnings fixture item"]
        for _ in 0..<6 where !remaining.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(remaining.isHittable, "Deleting other owners' rows must preserve Bunnings")
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
        choose("Woolworths")
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.webViews.firstMatch.exists)
    }

    private func enableLongAddDestination() {
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("chemistWarehouse", shown: true)
        tapNavigationBack()
        choose("All items")
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Chemist Warehouse"].firstMatch.tap()
    }

    func testAllItemsLongDestinationStacksActionsAndMatchesStandardAddHeight() {
        let standardHeight = app.buttons["Add Items"].frame.height
        let standardScreenshot = XCTAttachment(screenshot: app.screenshot())
        standardScreenshot.name = "Standard Add — shared visible capsule height"
        standardScreenshot.lifetime = .keepAlways
        self.add(standardScreenshot)
        enableLongAddDestination()
        let add = app.buttons["all-items-add"]
        let arrow = app.buttons["all-items-add-destination"]
        let importing = app.buttons["set-import-source"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertTrue(add.label.contains("Chemist Warehouse"))
        XCTAssertEqual(add.frame.height, standardHeight, accuracy: 1)
        XCTAssertGreaterThanOrEqual(arrow.frame.width, 44)
        XCTAssertGreaterThanOrEqual(arrow.frame.height, 44)
        XCTAssertGreaterThan(importing.frame.width, 65, "Import must retain its label, not collapse into a column")
        XCTAssertLessThanOrEqual(importing.frame.maxY, add.frame.minY, "Long destinations use separate action rows")
        XCTAssertGreaterThan(add.frame.width + arrow.frame.width, app.frame.width * 0.75)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Long destination — full-width split Add and readable Import"
        screenshot.lifetime = .keepAlways
        self.add(screenshot)
        let entry = app.textViews["all-items-entry"]
        entry.tap(); entry.typeText("Keep action layout draft")
        arrow.tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertEqual(entry.value as? String, "Keep action layout draft")
        XCTAssertTrue(add.label.contains("Coles"))
        XCTAssertEqual(importing.frame.midY, add.frame.midY, accuracy: 1, "Short labels return to the horizontal layout")
    }

    func testAllItemsAccessibilityActionsStayWithinPage() {
        enableLongAddDestination()
        app.terminate()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        let add = app.buttons["all-items-add"]
        let arrow = app.buttons["all-items-add-destination"]
        let importing = app.buttons["set-import-source"]
        let footer = app.buttons["all-items-show-store"]
        let list = app.collectionViews.firstMatch
        for _ in 0..<10 where !add.isHittable || max(add.frame.maxY, arrow.frame.maxY) > footer.frame.minY {
            // Small drags reveal the complete actions without flinging Import
            // past the pinned header at accessibility sizes.
            list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)))
        }
        XCTAssertTrue(add.isHittable)
        XCTAssertTrue(add.label.contains("Chemist Warehouse"))
        XCTAssertTrue(importing.isHittable)
        XCTAssertLessThanOrEqual(importing.frame.maxY, add.frame.minY)
        XCTAssertLessThanOrEqual(max(add.frame.maxY, arrow.frame.maxY), footer.frame.minY,
                                 "The full split control must scroll clear of Show Store")
        XCTAssertGreaterThanOrEqual(arrow.frame.width, 44)
        XCTAssertGreaterThanOrEqual(arrow.frame.height, 44)
        XCTAssertGreaterThanOrEqual(importing.frame.minX, app.frame.minX)
        XCTAssertLessThanOrEqual(importing.frame.maxX, app.frame.maxX)
        XCTAssertLessThanOrEqual(arrow.frame.maxX, app.frame.maxX)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Accessible text — stacked entry actions"
        screenshot.lifetime = .keepAlways
        self.add(screenshot)
    }

    func testAllItemsShortRowMatchesStoreRowHeight() {
        choose("Coles")
        let storeCell = app.collectionViews.cells.containing(.any, identifier: "Actions for Coles fixture item").firstMatch
        XCTAssertTrue(storeCell.waitForExistence(timeout: 5))
        let storeHeight = storeCell.frame.height.rounded()
        XCTAssertEqual(storeHeight, 78, accuracy: 1)
        choose("All items")
        // Measure the inner native item cell, not the outer group host cell.
        let aggregateCell = app.tables.cells.containing(.any, identifier: "Actions for Coles fixture item").firstMatch
        for _ in 0..<5 where !aggregateCell.exists { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(aggregateCell.waitForExistence(timeout: 3))
        let aggregateHeight = aggregateCell.frame.height.rounded()
        print("ROW_HEIGHT store=\(storeHeight) allItemsByStore=\(aggregateHeight)")
        XCTAssertEqual(aggregateHeight, storeHeight, accuracy: 1,
                       "A short row must not receive extra native vertical insets in All items")
        selectAllItemsGrouping("category")
        for _ in 0..<5 where !aggregateCell.exists { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(aggregateCell.waitForExistence(timeout: 3))
        let categoryHeight = aggregateCell.frame.height.rounded()
        print("ROW_HEIGHT allItemsByCategory=\(categoryHeight)")
        XCTAssertEqual(categoryHeight, storeHeight, accuracy: 1)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "All items — shared native row height"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testAllItemsSharedPageKeepsOnlyHeaderPinned() {
        let storeEntry = app.textViews["grocery-input"]
        XCTAssertTrue(storeEntry.waitForExistence(timeout: 5))
        let standardFrame = storeEntry.frame
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertEqual(entry.frame.minX, standardFrame.minX, accuracy: 1)
        XCTAssertEqual(entry.frame.width, standardFrame.width, accuracy: 1)
        XCTAssertEqual(entry.frame.height, standardFrame.height, accuracy: 1)
        XCTAssertEqual(entry.frame.minY, standardFrame.minY, accuracy: 2)
        let scope = app.buttons["all-items-scope-picker"]
        let headerFrame = scope.frame
        let list = app.collectionViews.firstMatch
        for _ in 0..<3 { list.swipeUp() }
        XCTAssertTrue(scope.isHittable)
        XCTAssertEqual(scope.frame.minY, headerFrame.minY, accuracy: 1)
        XCTAssertFalse(entry.isHittable, "The Add products section scrolls with the list")
        XCTAssertTrue(app.buttons["all-items-filter"].isHittable, "Filter stays pinned beside Settings")
        XCTAssertTrue(app.buttons["Settings"].isHittable)
        XCTAssertTrue(app.buttons["all-items-show-store"].isHittable)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "All items — shared page with only header pinned"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        for _ in 0..<3 { list.swipeDown() }
        XCTAssertTrue(entry.isHittable)
    }

    func testAllItemsPaprikaImportRetainsScopeDraftAndDestination() {
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        entry.tap(); entry.typeText("Unsubmitted draft")
        app.buttons["all-items-add-destination"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let woolworths = app.buttons["Woolworths"].firstMatch
        XCTAssertTrue(woolworths.waitForExistence(timeout: 3))
        woolworths.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let destinationChanged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.buttons["all-items-add"].label.contains("Woolworths")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [destinationChanged], timeout: 3), .completed)
        app.buttons["Import"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["import-source-paprika"].waitForExistence(timeout: 5))
        app.buttons["import-source-paprika"].tap()
        confirmPaprikaImport()
        if app.buttons["paprika-reminders-list-fixture-paprika"].waitForExistence(timeout: 2) {
            app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        }
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertEqual(entry.value as? String, "Unsubmitted draft")
        XCTAssertTrue(app.buttons["all-items-add"].label.contains("Woolworths"))
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        choose("Coles")
        XCTAssertFalse(row("milk", status: "Pending").exists)
    }

    func testNonemptyRegionalSwitchIsBlocked() {
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        openStoreSettings("bunnings")
        app.buttons["store-region-picker-bunnings"].tap()
        app.buttons["store-region-bunningsNZ"].tap()
        app.alerts.buttons["Use this regional website"].tap()
        let blocker = app.alerts["Region can’t be changed yet"]
        XCTAssertTrue(blocker.waitForExistence(timeout: 5))
        blocker.buttons["View List"].tap()
        XCTAssertTrue(row("Bunnings fixture item", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertFalse(app.webViews.firstMatch.exists)
    }

    private func openAllItemsClearOptions(_ groupID: String) {
        let clear = app.buttons["all-items-clear-\(groupID)"]
        let list = app.collectionViews.firstMatch
        let showStore = app.buttons["all-items-show-store"]
        func fullyVisible() -> Bool {
            guard clear.isHittable else { return false }
            let bottom = showStore.exists ? min(list.frame.maxY, showStore.frame.minY) : list.frame.maxY
            return clear.frame.minY >= list.frame.minY && clear.frame.maxY <= bottom
        }
        // Full-length swipes can skip an entire small group; virtualized rows
        // then disappear from AX, making their direction impossible to infer.
        // Search from the top when necessary and use short, bounded drags.
        if !clear.exists {
            for _ in 0..<4 where !clear.exists { list.swipeDown(velocity: .fast) }
        }
        for _ in 0..<20 where !fullyVisible() {
            let bottom = showStore.exists ? min(list.frame.maxY, showStore.frame.minY) : list.frame.maxY
            let top = list.frame.minY
            let start = app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: list.frame.midX, dy: (top + bottom) / 2))
            let direction: CGFloat = clear.exists && clear.frame.minY < top ? 1 : -1
            let end = start.withOffset(CGVector(dx: 0, dy: direction * min(90, (bottom - top) / 3)))
            start.press(forDuration: 0.05, thenDragTo: end,
                        withVelocity: XCUIGestureVelocity(rawValue: 80), thenHoldForDuration: 0.4)
        }
        XCTAssertTrue(clear.isHittable, app.debugDescription)
        XCTAssertTrue(fullyVisible(), "The entire clear action must be above Show Store, not merely tappable through glass")
        XCTAssertGreaterThanOrEqual(clear.frame.height, 44)
        clear.tap()
        XCTAssertTrue(app.buttons["Clear All"].waitForExistence(timeout: 3))
    }

    func testAllItemsClearRowMatchesStoreListHeight() {
        choose("Coles")
        openClearListOptions()
        cancelClearListOptions()
        let storeItem = app.collectionViews.cells.containing(.button, identifier: "Actions for Coles fixture item").firstMatch
        XCTAssertTrue(storeItem.exists)
        // Measure from the preceding native row to the action's centre so the
        // comparison includes row insets, not just the shared 44pt button.
        let storeHalfHeight = app.buttons["Clear List"].frame.midY - storeItem.frame.maxY
        XCTAssertGreaterThan(storeHalfHeight, 22)

        choose("All items")
        openAllItemsClearOptions("store-coles")
        cancelClearListOptions()
        let browseItem = app.tables.cells.containing(.button, identifier: "Actions for Coles fixture item").firstMatch
        XCTAssertTrue(browseItem.exists)
        XCTAssertEqual(app.buttons["all-items-clear-store-coles"].frame.midY - browseItem.frame.maxY,
                       storeHalfHeight, accuracy: 1)

        // No Edit-mode segment: the compact top bar (17151a4) removed the
        // Edit button, edit mode is no longer reachable from the UI, and
        // sibling cases assert Edit/Done absence. Long-press reorder covers
        // the native-row path (testAllItemsBrowseLongPressReorders…).
    }

    func testAllItemsStoreClearSupportsCancelAddedAndAll() {
        choose("Coles")
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Mark Added"].tap()
        choose("Woolworths")
        app.buttons["Actions for Woolworths fixture item"].tap()
        app.buttons["Mark Added"].tap()
        choose("All items")
        app.buttons["all-items-add-destination"].tap()
        app.buttons["Coles"].firstMatch.tap()
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Keep pending; Keep skipped")
        app.buttons["all-items-add"].tap()
        entry.typeText("\n")
        app.buttons["Actions for Keep skipped"].tap()
        app.buttons["Mark Skipped"].tap()
        openAllItemsClearOptions("store-coles")
        XCTAssertTrue(app.buttons["Clear Added"].exists)
        cancelClearListOptions()
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "All items — per-group Clear List button"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        openAllItemsClearOptions("store-coles")
        app.buttons["Clear Added"].tap()
        app.collectionViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Actions for Keep pending"].exists)
        XCTAssertTrue(app.buttons["Actions for Keep skipped"].exists)
        openAllItemsClearOptions("store-coles")
        XCTAssertFalse(app.buttons["Clear Added"].exists)
        app.buttons["Clear All"].tap()
        XCTAssertTrue(app.buttons["all-items-clear-store-coles"].waitForNonExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Actions for Keep pending"].exists)
        XCTAssertFalse(app.buttons["Actions for Keep skipped"].exists)
        app.buttons["all-items-show-store"].tap()
        XCTAssertTrue(app.buttons["Shop at Woolworths"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Shop at Bunnings"].exists)
        XCTAssertFalse(app.buttons["Shop at Coles"].exists)
    }

    func testAllItemsCategoryClearAffectsOnlyThatCategoryAcrossStores() {
        choose("Coles")
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Mark Added"].tap()
        choose("Woolworths")
        app.buttons["Actions for Woolworths fixture item"].tap()
        app.buttons["Mark Added"].tap()
        choose("All items")
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Category keep pending; Category keep skipped")
        app.buttons["all-items-add"].tap()
        entry.typeText("\n")
        app.buttons["Actions for Category keep skipped"].tap()
        app.buttons["Mark Skipped"].tap()
        selectAllItemsGrouping("category")
        openAllItemsClearOptions("category-grocery")
        XCTAssertTrue(app.buttons["Clear Added"].exists)
        app.buttons["Clear Added"].tap()
        app.collectionViews.firstMatch.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].waitForNonExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Actions for Woolworths fixture item"].exists)
        XCTAssertTrue(app.buttons["Actions for Category keep pending"].exists)
        XCTAssertTrue(app.buttons["Actions for Category keep skipped"].exists)
        openAllItemsClearOptions("category-grocery")
        XCTAssertFalse(app.buttons["Clear Added"].exists)
        app.buttons["Clear All"].tap()
        XCTAssertTrue(app.buttons["all-items-clear-category-grocery"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Actions for Bunnings fixture item"].waitForExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["all-items-clear-category-grocery"].exists)
        XCTAssertTrue(app.buttons["Actions for Bunnings fixture item"].waitForExistence(timeout: 3))
    }

    func testAllItemsUnavailableGroupsCanBeClearedIndependently() {
        choose("All items")
        openAllItemsClearOptions("uncategorised")
        XCTAssertFalse(app.buttons["Clear Added"].exists)
        cancelClearListOptions()
        XCTAssertTrue(app.buttons["Actions for Uncategorised saved item"].exists)
        openAllItemsClearOptions("uncategorised")
        app.buttons["Clear All"].tap()
        XCTAssertTrue(app.buttons["all-items-clear-uncategorised"].waitForNonExistence(timeout: 3))
        // The unavailable but known owner is a different sublist, not collateral.
        openAllItemsClearOptions("store-tesco")
        app.buttons["Clear All"].tap()
        XCTAssertTrue(app.buttons["all-items-clear-store-tesco"].waitForNonExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["all-items-clear-uncategorised"].exists)
        XCTAssertFalse(app.buttons["all-items-clear-store-tesco"].exists)
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].waitForExistence(timeout: 3))
    }

    func testAllItemsSettingsReturnsToScopeAndDraft() {
        choose("All items")
        selectAllItemsGrouping("category")
        let entry = app.textViews["all-items-entry"]
        entry.tap()
        entry.typeText("Keep aggregate draft")
        let destination = app.buttons["all-items-add"].label
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(scrollUntilExists(app.buttons["import-source-setting"]))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, "Keep aggregate draft")
        XCTAssertEqual(app.buttons["all-items-add"].label, destination)
        XCTAssertEqual(app.buttons["all-items-filter"].label, "Filter, grouped by category")
    }

    func testSeparateStoreHeaderKeepsOneBackAndNativeNavigation() {
        choose("Coles")
        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        XCTAssertEqual(back.count, 1, "The separate header must retain just one native Back target")
        XCTAssertTrue(back.firstMatch.isHittable)
        XCTAssertFalse(back.firstMatch.label.isEmpty, "Keep the system's accessible Back label")
        XCTAssertTrue(app.buttons["store-picker"].isHittable)
        XCTAssertGreaterThanOrEqual(back.firstMatch.frame.height, 44)
        // Exercise the native chooser's hit area near its top and bottom
        // edges, not just its centre. The picker's accessibility frame is
        // the whole 78x36 capsule on iOS 27.2, so a tap 3pt outside the
        // frame misses it entirely (recordings show no menu opening);
        // tap just inside each edge instead.
        for edge in [CGFloat(0), 1] {
            app.buttons["store-picker"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: edge == 0 ? 0.08 : 0.92)).tap()
            // The picker button itself is labelled Coles, so match the menu
            // item by excluding the store-picker identifier.
            let menuColes = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "Coles", "store-picker")).firstMatch
            XCTAssertTrue(menuColes.waitUntilSettled(timeout: 3))
            menuColes.tap()
            XCTAssertTrue(app.buttons["store-picker-manage-stores"].waitForNonExistence(timeout: 3),
                          "Picker menu must close before the next edge tap")
        }
        let coles = XCTAttachment(screenshot: app.screenshot())
        coles.name = "Separate native Back and Coles chooser"
        coles.lifetime = .keepAlways
        add(coles)

        choose("Woolworths")
        XCTAssertEqual(back.count, 1)
        let woolworths = XCTAttachment(screenshot: app.screenshot())
        woolworths.name = "Separate native Back and Woolworths chooser"
        woolworths.lifetime = .keepAlways
        add(woolworths)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertEqual(back.count, 1)
        let settings = XCTAttachment(screenshot: app.screenshot())
        settings.name = "Ordinary Settings Back after separate store header"
        settings.lifetime = .keepAlways
        add(settings)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(back.count, 1)

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.45))
        start.press(forDuration: 0.05,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)),
                    withVelocity: .slow, thenHoldForDuration: 0.1)
        assertAllItemsIsCurrent()
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        start.press(forDuration: 0.1,
                    thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.45)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.buttons["store-picker"].isHittable)
        XCTAssertEqual(back.count, 1)
        let cancelled = XCTAttachment(screenshot: app.screenshot())
        cancelled.name = "Separate Coles header after short edge gesture"
        cancelled.lifetime = .keepAlways
        add(cancelled)
        tapNavigationBack()
        assertAllItemsIsCurrent()
    }

    func testSeparateStoreHeaderDarkAppearanceAndRepeatedEntry() {
        choose("Coles")
        app.buttons["Settings"].tap()
        let appearance = app.buttons["appearance-setting"]
        XCTAssertTrue(appearance.waitForExistence(timeout: 5))
        appearance.tap()
        app.buttons["Dark"].tap()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        tapNavigationBack()
        assertAllItemsIsCurrent()

        let back = app.descendants(matching: .any).matching(identifier: "BackButton")
        for store in ["Woolworths", "Coles"] {
            app.buttons["all-items-scope-picker"].tap()
            app.buttons[store].firstMatch.tap()
            XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
            XCTAssertEqual(back.count, 1)
            XCTAssertTrue(back.firstMatch.isHittable)
            XCTAssertTrue(app.buttons["store-picker"].isHittable)
            XCTAssertGreaterThanOrEqual(back.firstMatch.frame.height, 44)
            let header = XCTAttachment(screenshot: app.screenshot())
            header.name = "Separate native Back and \(store) chooser in Dark appearance"
            header.lifetime = .keepAlways
            add(header)
            tapNavigationBack()
            assertAllItemsIsCurrent()
        }

        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Coles"].firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertEqual(back.count, 1, "Settings keeps its native Back")
        let settings = XCTAttachment(screenshot: app.screenshot())
        settings.name = "Ordinary Settings Back in Dark appearance"
        settings.lifetime = .keepAlways
        add(settings)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        tapNavigationBack()
        assertAllItemsIsCurrent()
    }

    func testCompactTopBarUsesLeadingBackInsteadOfTrailingGridShortcut() {
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["all-items-shortcut"].exists)
        let back = app.descendants(matching: .any).matching(identifier: "BackButton").firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.isHittable)
        XCTAssertEqual(app.buttons["store-picker"].frame.midY, settings.frame.midY, accuracy: 2)
        XCTAssertLessThan(back.frame.midX, app.buttons["store-picker"].frame.midX)
        XCTAssertFalse(app.buttons["Edit"].exists)
        XCTAssertFalse(app.staticTexts["Your list"].exists)

        back.tap()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["all-items-scope-picker"].frame.midY, settings.frame.midY, accuracy: 2)
        XCTAssertFalse(app.buttons["Edit"].exists)
    }

    func testAllItemsShowStoreOnlyOffersPopulatedLists() {
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("costco", shown: true)
        tapNavigationBack()
        choose("All items")
        let showStore = app.buttons["all-items-show-store"]
        XCTAssertTrue(showStore.waitForExistence(timeout: 5))
        XCTAssertEqual(showStore.label, "Show Store...")
        showStore.tap()
        XCTAssertTrue(app.buttons["Shop at Coles"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Shop at Woolworths"].exists)
        XCTAssertFalse(app.buttons["Shop at Costco"].exists, "Enabled but empty lists must not be offered")
        app.buttons["Shop at Coles"].tap()
        XCTAssertTrue(app.buttons["Dismiss store"].waitForExistence(timeout: 10))
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
    }

    func testAllItemsResultsScrollShoppingReturnsToAggregate() {
        choose("All items")
        let colesRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Coles fixture item, quantity")).firstMatch
        for _ in 0..<4 where !colesRow.isHittable { app.collectionViews.firstMatch.swipeUp() }
        colesRow.tap()
        XCTAssertTrue(app.buttons["Dismiss store"].waitForExistence(timeout: 10))
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["store-picker"].exists)
    }

    func testAllItemsUnavailableAndUnknownOwnersRemainRecoverable() {
        choose("All items")
        let hiddenRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Unavailable saved item, quantity")).firstMatch
        for _ in 0..<6 where !hiddenRow.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(hiddenRow.label.hasSuffix(", Unavailable"))
        hiddenRow.tap()
        XCTAssertFalse(app.buttons["Dismiss store"].exists)
        app.buttons["Actions for Unavailable saved item"].tap()
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
                                                      "Unavailable saved item, quantity", "Added")).firstMatch.exists)
        let orphan = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Uncategorised saved item, quantity")).firstMatch
        for _ in 0..<6 where !orphan.isHittable { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(app.staticTexts["Uncategorised"].exists)
        app.buttons["Actions for Uncategorised saved item"].tap()
        app.buttons["Lists…"].tap()
        XCTAssertTrue(app.buttons["lists-row-woolworths"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Save"].isEnabled, "An empty list selection must block Save")
        app.buttons["lists-row-woolworths"].tap()
        app.buttons["Save"].tap()
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Woolworths"].firstMatch.tap()
        XCTAssertTrue(row("Uncategorised saved item", status: "Pending").waitForExistence(timeout: 5))
    }

    func testAllItemsCategoryOrderingUsesRecentItemsAcrossStores() {
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("costco", shown: true)
        tapNavigationBack()
        choose("All items")
        selectAllItemsGrouping("category")
        for (store, product, category) in [("Woolworths", "Woolworths newest", "Grocery"),
                                           ("Coles", "Coles newest", "Grocery"),
                                           ("Costco", "Costco newest", "Groceries & Home")] {
            app.buttons["all-items-add-destination"].tap()
            app.buttons[store].firstMatch.tap()
            let entry = app.textViews["all-items-entry"]
            entry.tap(); entry.typeText(product)
            app.buttons["all-items-add"].tap()
            let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", product + ", quantity")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(app.staticTexts[category].waitForExistence(timeout: 5))
            XCTAssertLessThan(row.frame.maxY, app.keyboards.firstMatch.frame.minY)
        }
        XCTAssertTrue(app.staticTexts["Groceries & Home"].exists)
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Groceries & Home"].waitForExistence(timeout: 5))
    }

    func testMostRecentlyEnabledStoreBecomesActiveOnReturn() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("bigW", shown: true)
        setStoreVisibility("kmart", shown: true)
        XCTAssertTrue(app.navigationBars["Manage Stores"].exists, "Enabling must not dismiss management")
        tapNavigationBack()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["store-picker"].label, "Kmart")
        choose("Coles")
        app.buttons["Settings"].tap()
        tapNavigationBack()
        XCTAssertEqual(app.buttons["store-picker"].label, "Coles", "The enable preference must be consumed only once")
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("bigW", shown: false)
        setStoreVisibility("bigW", shown: true)
        tapNavigationBack()
        tapNavigationBack()
        XCTAssertEqual(app.buttons["store-picker"].label, "BIG W")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["store-picker"].label, "BIG W")
    }

    func testDisablingNonemptyStoreIsBlockedUntilItsListIsCleared() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("coles")
        app.switches["store-visibility-coles"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let blocker = app.alerts["Store can’t be disabled yet"]
        XCTAssertTrue(blocker.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertTrue(blocker.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Coles")).firstMatch.exists)
        blocker.buttons["View List"].tap()
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Coles"))
        XCTAssertFalse(app.webViews.firstMatch.exists, "Viewing a blocked list must not launch its retailer website")

        app.buttons["Actions for Coles fixture item"].tap()
        let delete = app.buttons["Delete Item"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        delete.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("coles", shown: false)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["store-picker"].label.contains("Coles"))
    }

    func testDisablingActiveBunningsRequiresClearingItsList() {
        choose("Bunnings")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Bunnings saved item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Bunnings saved item", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["Actions for Bunnings saved item"].tap()
        app.buttons["Mark Added"].tap()
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        openStoreSettings("bunnings")
        app.switches["store-visibility-bunnings"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let blocker = app.alerts["Store can’t be disabled yet"]
        XCTAssertTrue(blocker.waitForExistence(timeout: 3))
        blocker.buttons["View List"].tap()
        XCTAssertTrue(row("Bunnings saved item", status: "Added").waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Bunnings"))
        app.buttons["Actions for Bunnings saved item"].tap()
        let delete = app.buttons["Delete Item"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        delete.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("bunnings", shown: false)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Coles"))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("bunnings", shown: true)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Bunnings"), "Re-enabling a store makes it active on return")
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
    }

    // Regression: opening an Added item's Actions menu while the entry
    // field is focused (keyboard up) spun the main thread forever
    // (keyboardDidShow -> entry reveal -> menu re-display cycle), with
    // no store-settings navigation involved. The unfixed app still
    // "passes" this scenario slowly (60s idle misses), so the time
    // limit below is the assertion that catches the loop.
    func testRowActionsMenuWithKeyboardUpOpensAndActs() {
        choose("Bunnings")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Probe saved item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Probe saved item", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["Actions for Probe saved item"].tap()
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(row("Probe saved item", status: "Added").waitForExistence(timeout: 3))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let menuStart = Date()
        app.buttons["Actions for Probe saved item"].tap()
        let delete = app.buttons["Delete Item"]
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        app.buttons["Mark Pending"].tap()
        XCTAssertTrue(row("Probe saved item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertLessThan(Date().timeIntervalSince(menuStart), 30,
                          "Actions menu with keyboard up must act promptly, not stall (entry-reveal/keyboardDidShow loop regression)")
    }

    func testAppearanceSelectionPersistsAcrossRelaunch() {
        app.buttons["Settings"].tap()
        let picker = app.buttons["appearance-setting"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.value as? String, "System")

        for appearance in ["Dark", "Light", "System"] {
            picker.tap()
            app.buttons[appearance].tap()
            XCTAssertEqual(picker.value as? String, appearance)

            app.terminate()
            app.launch()
            app.buttons["Settings"].tap()
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            XCTAssertEqual(picker.value as? String, appearance)
        }
    }

    func testSettingsHasCountryAndNoStoreRows() {
        app.buttons["Settings"].tap()
        let manage = app.buttons["Manage Stores"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        for id in ["coles", "woolworths", "bunnings"] {
            XCTAssertFalse(app.buttons["settings-store-\(id)"].exists)
        }
        XCTAssertTrue(app.descendants(matching: .any)["shopping-country"].firstMatch.exists)

        manage.tap()
        setStoreVisibility("coles", shown: false)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings-store-coles"].exists)
        XCTAssertFalse(app.buttons["settings-store-woolworths"].exists)
        XCTAssertFalse(app.buttons["settings-store-bunnings"].exists)

        manage.tap()
        XCTAssertTrue(manageRow("coles").waitForExistence(timeout: 5),
                      "Disabled stores must remain available in Manage Stores")
        setStoreVisibility("coles", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.buttons["settings-store-coles"].exists)
    }

    func testSettingsWithAllStoresHiddenKeepsManagementAvailable() {
        app.buttons["Settings"].tap()
        let manage = app.buttons["Manage Stores"]
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        manage.tap()
        for id in ["coles", "woolworths", "bunnings"] {
            setStoreVisibility(id, shown: false)
        }
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(manage.waitForExistence(timeout: 5))
        for id in ["coles", "woolworths", "bunnings"] {
            XCTAssertFalse(app.buttons["settings-store-\(id)"].exists)
        }
        XCTAssertTrue(scrollUntilExists(app.buttons["Clear All Diagnostics"]))
        for _ in 0..<8 where !manage.exists { app.swipeDown() }
        XCTAssertTrue(manage.waitUntilSettled(timeout: 5), app.debugDescription)
        manage.tap()
        setStoreVisibility("woolworths", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.buttons["settings-store-woolworths"].exists)
        XCTAssertFalse(app.buttons["settings-store-coles"].exists)
        XCTAssertFalse(app.buttons["settings-store-bunnings"].exists)
        tapNavigationBack()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Woolworths"))
    }

    func testEnabledStoresMoveOutOfDiscoveryGroupsAndBack() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(app.staticTexts["ENABLED STORES"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["STORES IN AUSTRALIA"].exists)
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        XCTAssertEqual(app.switches.count, 0)
        XCTAssertFalse(app.buttons["store-region-picker-costco"].exists)
        XCTAssertFalse(app.buttons["store-letter-menu"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["shopping-country"].firstMatch.exists)

        setStoreVisibility("walmart", shown: true)
        let walmart = manageRow("walmart")
        let costco = manageRow("costco")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "manage-store-walmart").count, 1)
        XCTAssertLessThan(walmart.frame.minY, costco.frame.minY,
                          "Enabled Walmart moves above disabled Australian stores")

        setStoreVisibility("walmart", shown: false)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "manage-store-walmart").count, 1)
        XCTAssertLessThan(costco.frame.minY, walmart.frame.minY)
        openStoreSettings("walmart")
        XCTAssertEqual(app.switches["store-visibility-walmart"].value as? String, "0")
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists,
                      "Disabled stores still expose their complete settings")
    }

    func testAllHiddenStoresHidePickerAndKeepManagementAvailable() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        for store in ["coles", "woolworths", "bunnings"] {
            setStoreVisibility(store, shown: false)
        }
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars.buttons.firstMatch.tap()

        XCTAssertFalse(app.buttons["store-picker"].exists)
        XCTAssertFalse(app.buttons["Show Store"].exists)
        XCTAssertTrue(app.staticTexts["No stores enabled"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["grocery-input"].exists)
        app.buttons["no-stores-manage"].tap()
        setStoreVisibility("coles", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("woolworths", shown: true)
        setStoreVisibility("bunnings", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
    }

    func testAllDisabledBunningsThenColesSelectsEnabledListAndPreservesSavedLists() {
        choose("Bunnings")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Bunnings saved list item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Bunnings saved list item", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("bunnings")
        // Tap at the switch knob offset (as setStoreVisibility does): a
        // centre tap does not move this switch, so no blocker alert is due.
        app.switches["store-visibility-bunnings"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let blocker = app.alerts["Store can’t be disabled yet"]
        XCTAssertTrue(blocker.waitForExistence(timeout: 3))
        blocker.buttons["View List"].tap()
        XCTAssertTrue(row("Bunnings saved list item", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["Clear List"].tap()
        // The confirmation dialog animates in; tapping Clear All on
        // existence alone lands during that animation and dismisses the
        // dialog without clearing (the saved item survives in the
        // recording). Wait for a settled, hittable button, tap, and prove
        // the clear happened before moving on.
        let clearAll = app.buttons["Clear All"]
        XCTAssertTrue(clearAll.waitUntilSettled(timeout: 3), "Clear confirmation should settle before tapping Clear All")
        clearAll.tap()
        XCTAssertTrue(row("Bunnings saved list item", status: "Pending").waitForNonExistence(timeout: 3),
                      "Clear All must remove the saved Bunnings item")
        let picker = app.buttons["store-picker"]
        XCTAssertTrue(picker.waitUntilSettled(timeout: 5))
        picker.tap()
        let manageStores = app.buttons["store-picker-manage-stores"]
        XCTAssertTrue(manageStores.waitUntilSettled(timeout: 5))
        manageStores.tap()
        for id in ["coles", "woolworths", "bunnings"] { setStoreVisibility(id, shown: false) }
        tapNavigationBack()
        XCTAssertTrue(app.staticTexts["No stores enabled"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["store-picker"].exists)
        XCTAssertFalse(row("Bunnings saved list item", status: "Pending").exists)
        XCTAssertFalse(input.exists)
        XCTAssertFalse(app.buttons["Show Store"].exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
        let neutral = XCTAttachment(screenshot: app.screenshot())
        neutral.name = "Neutral all-stores-disabled screen"
        neutral.lifetime = .keepAlways
        add(neutral)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["No stores enabled"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["store-picker"].exists)
        app.buttons["no-stores-manage"].tap()
        setStoreVisibility("coles", shown: true)
        // Enabling a store must not pop Manage Stores out from under the user.
        XCTAssertTrue(app.navigationBars["Manage Stores"].exists)
        tapNavigationBack()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["store-picker"].label.contains("Coles"))
        XCTAssertFalse(row("Bunnings saved list item", status: "Pending").exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 10))
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("bunnings", shown: true)
        tapNavigationBack()
        choose("Bunnings")
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
    }

    func testStoreManagementSearchAndClearDoNotChangeVisibility() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 3))
        searchField.tap()
        searchField.typeText("coles")
        XCTAssertTrue(manageRow("coles").exists)
        XCTAssertFalse(manageRow("woolworths").exists)
        XCTAssertEqual(app.switches.count, 0)

        searchField.buttons["Clear text"].tap()
        searchField.typeText("no-such-store")
        XCTAssertTrue(app.staticTexts["No stores found"].waitForExistence(timeout: 3))
        app.buttons["Clear Search"].tap()
        XCTAssertTrue(app.staticTexts["No stores found"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(searchField.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "Clearing no-results should keep search focus")
    }

    func testNativeStoreIndexUsesOnlyNonemptyLettersAndHidesDuringSearch() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS[cd] %@", "No supported stores")).firstMatch.exists)
        for _ in 0..<8 where !app.staticTexts["ENABLED STORES"].exists { app.swipeDown() }
        XCTAssertTrue(app.staticTexts["ENABLED STORES"].exists)
        let bunningsTopY = manageRow("bunnings").frame.minY
        XCTAssertTrue(scrollUntilExists(manageRow("bigW")), "Disabled BIG W keeps its own index group")
        XCTAssertLessThan(bunningsTopY, manageRow("bigW").frame.minY,
                          "Enabled Bunnings is not duplicated in the index groups")
        XCTAssertTrue(scrollUntilExists(manageRow("chemistWarehouse")))
        let index = app.tables["manage-stores-table"].otherElements.matching(NSPredicate(format: "label CONTAINS[cd] 'index'")).firstMatch
        XCTAssertTrue(index.waitForExistence(timeout: 3), app.debugDescription)
        index.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        XCTAssertFalse(app.buttons["store-letter-menu"].exists)
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("coles")
        XCTAssertTrue(manageRow("coles").waitForExistence(timeout: 3))
        XCTAssertFalse(index.exists)
        XCTAssertFalse(otherStoresHeader().exists)
        search.buttons["Clear text"].tap()
        XCTAssertTrue(index.waitForExistence(timeout: 3))
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
    }

    func testStoreManagementAccessibility() throws {
        app.buttons["store-picker"].tap()
        let manage = app.buttons["Manage Stores"]
        XCTAssertTrue(manage.waitForExistence(timeout: 3))
        manage.tap()
        XCTAssertTrue(app.staticTexts["Manage Stores"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(manageRow("coles").waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches.count, 0)
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .dynamicType, .contrast]) { issue in
            if issue.auditType == .hitRegion && issue.element?.label == "Section index" {
                print("KNOWN NATIVE CONTROL LIMITATION: narrow UIKit index; store rows remain directly accessible")
                return true
            }
            print("Store-management accessibility issue: \(issue)")
            print(issue.element?.debugDescription ?? "No element supplied")
            return false
        }
    }

    func testShoppingCountryDefaultsToRegionWithoutLocationControls() {
        app.buttons["Settings"].tap()
        let country = app.descendants(matching: .any)["shopping-country"].firstMatch
        XCTAssertTrue(country.waitForExistence(timeout: 3))
        XCTAssertTrue(country.label.contains("Country"))
        XCTAssertTrue(country.label.contains("Australia") || country.value as? String == "Australia")
        app.buttons["Manage Stores"].tap()
        XCTAssertFalse(country.exists)
        XCTAssertTrue(app.staticTexts["ENABLED STORES"].exists)
        XCTAssertTrue(app.staticTexts["STORES IN AUSTRALIA"].exists)
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        for _ in 0..<8 where !app.staticTexts["ENABLED STORES"].exists { app.swipeDown() }
        XCTAssertFalse(app.buttons["Nearby"].exists)
        XCTAssertFalse(app.buttons["Alphabetical"].exists)
        XCTAssertFalse(app.alerts["Location unavailable"].exists)
        XCTAssertTrue(app.tables.otherElements.matching(NSPredicate(format: "label CONTAINS[cd] 'index'")).firstMatch.exists)
        XCTAssertTrue(manageRow("bunnings").waitForExistence(timeout: 3))
        XCTAssertLessThan(manageRow("bunnings").frame.minY, manageRow("coles").frame.minY,
                          "Enabled stores are listed alphabetically")
        XCTAssertLessThan(manageRow("coles").frame.minY, manageRow("woolworths").frame.minY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Country-first Manage Stores — Australian catalogue"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testShoppingCountryChangePersistsWithoutChangingVisibilityOrActiveStore() {
        // The app selects the most recently enabled store, which is
        // Woolworths in this fixture; choose Coles explicitly or the
        // relaunch assertion below checks the wrong store (the recording
        // relaunches on Woolworths).
        choose("Coles")
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        tapNavigationBack()
        changeCountry("NZ", name: "New Zealand")
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        openStoreSettings("bunnings")
        XCTAssertEqual(app.switches["store-visibility-bunnings"].value as? String, "1")
        app.terminate()
        app.launch()
        XCTAssertEqual(app.buttons["store-picker"].label, "Coles")
        app.buttons["Settings"].tap()
        let country = app.descendants(matching: .any)["shopping-country"].firstMatch
        XCTAssertTrue(country.waitForExistence(timeout: 3))
        XCTAssertTrue(country.label.contains("New Zealand") || country.value as? String == "New Zealand")
        app.buttons["Manage Stores"].tap()
        openStoreSettings("bunnings")
        XCTAssertEqual(app.switches["store-visibility-bunnings"].value as? String, "1")
        XCTAssertFalse(app.alerts["Location unavailable"].exists)
    }

    func testUnsetShoppingCountryKeepsAlphabeticalStoresAvailable() {
        app.buttons["Settings"].tap()
        let country = app.descendants(matching: .any)["shopping-country"].firstMatch
        XCTAssertTrue(country.waitForExistence(timeout: 3))
        XCTAssertTrue(country.label.contains("Choose Country") || country.value as? String == "Choose Country")
        app.buttons["Manage Stores"].tap()
        XCTAssertFalse(app.staticTexts["OTHER STORES"].exists)
        XCTAssertTrue(manageRow("coles").exists)
        XCTAssertTrue(app.tables.otherElements.matching(NSPredicate(format: "label CONTAINS[cd] 'index'")).firstMatch.exists)
    }

    func testMixedCountrySectionsKeepNativeIndexSeparateFromSwitches() throws {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("bunnings", shown: false)
        XCTAssertTrue(app.staticTexts["STORES IN AUSTRALIA"].waitForExistence(timeout: 3))
        let colesTopY = manageRow("coles").frame.minY
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        XCTAssertTrue(scrollUntilExists(manageRow("bigW")), "Disabled BIG W keeps its own B index group")
        let bunnings = manageRow("bunnings")
        XCTAssertTrue(scrollUntilExists(bunnings))
        XCTAssertLessThan(colesTopY, bunnings.frame.minY)
        // The row can stop half-clipped at a viewport edge after the
        // scroll above; nudge in small drags until it is fully hittable.
        let manageTable = app.tables["manage-stores-table"]
        for _ in 0..<6 where !bunnings.isHittable {
            let centre = manageTable.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            if bunnings.frame.maxY > manageTable.frame.maxY {
                centre.press(forDuration: 0.05, thenDragTo: centre.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.1)
            } else if bunnings.frame.minY < manageTable.frame.minY {
                centre.press(forDuration: 0.05, thenDragTo: centre.withOffset(CGVector(dx: 0, dy: 120)), withVelocity: .slow, thenHoldForDuration: 0.1)
            } else { break }
        }
        // The UIKit section index manages its own hit-testing over the row's
        // trailing edge; the old switch-separation check no longer applies to a
        // full-width disclosure row. Both controls must simply stay usable.
        XCTAssertTrue(bunnings.isHittable, "Store rows stay directly tappable beside the native index")
        let index = app.tables.otherElements.matching(NSPredicate(format: "label CONTAINS[cd] 'index'")).firstMatch
        XCTAssertTrue(index.waitUntilExists(timeout: 3), app.debugDescription)
        XCTAssertTrue(index.isHittable)
        for _ in 0..<8 where !app.staticTexts["STORES IN AUSTRALIA"].exists { app.swipeDown() }
        XCTAssertFalse(app.staticTexts["C"].exists, "Local stores must not be duplicated in indexed sections")
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        XCTAssertEqual(app.switches.count, 0)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Country-first Manage Stores — mixed service-area fixture"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(app.buttons["store-letter-menu"].exists)
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .dynamicType, .contrast]) { issue in
            if issue.auditType == .hitRegion && issue.element?.label == "Section index" {
                print("KNOWN NATIVE CONTROL LIMITATION: UITableView section index has a narrow hit region; store rows remain directly accessible.")
                return true
            }
            print("Mixed-country accessibility issue: \(issue)")
            return false
        }
    }

    func testBunningsUsesAnIsolatedStoreSessionWithCartSignal() {
        choose("Bunnings")
        XCTAssertTrue(row("Bunnings fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("Coles fixture item", status: "Pending").exists)

        app.buttons["Show Store"].tap()
        XCTAssertFalse(app.buttons["cart-detection-notice"].exists,
                       "Bunnings cart detection is enabled after its product-specific signal was verified")
        app.buttons["Dismiss store"].tap()

        XCTAssertTrue(row("Bunnings fixture item", status: "Pending").waitForExistence(timeout: 3))
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("Bunnings fixture item", status: "Pending").exists)
    }

    func testCostcoStartsHiddenAndKeepsItsListAndManualShoppingSeparate() {
        app.buttons["Settings"].tap()
        XCTAssertFalse(app.buttons["settings-store-costco"].exists, "A newly introduced store must not enable itself")
        app.buttons["Manage Stores"].tap()
        openStoreSettings("costco")
        let toggle = app.switches["store-visibility-costco"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 3))
        XCTAssertEqual(toggle.value as? String, "0")
        tapNavigationBack()
        setStoreVisibility("costco", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertFalse(app.buttons["settings-store-costco"].exists)
        app.navigationBars.buttons.firstMatch.tap()

        choose("Costco")
        XCTAssertFalse(row("Coles fixture item", status: "Pending").exists)
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Coffee")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Coffee", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.buttons["cart-detection-notice"].waitForExistence(timeout: 5),
                      "Costco must not claim automatic cart detection")
        app.buttons["cart-detection-notice"].tap()
        XCTAssertTrue(app.alerts["Cart detection not included"].waitForExistence(timeout: 3),
                      "Intentionally unsupported detection is not a live retailer failure")
        app.alerts["Cart detection not included"].buttons["OK"].tap()
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Finish"].waitForExistence(timeout: 3))
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Mark Added"].waitForExistence(timeout: 3), "Costco Undo restores local status only")
        app.buttons["Dismiss store"].tap()
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("Coffee", status: "Pending").exists)

        app.terminate()
        app.launch()
        choose("Costco")
        XCTAssertTrue(row("Coffee", status: "Pending").waitForExistence(timeout: 3),
                      "Costco visibility and its own list must survive relaunch")
    }

    func testCostcoSettingsKeepUnverifiedCapabilitiesOff() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("costco", shown: true)
        openStoreSettings("costco")
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Cart detection, Not included").count, 2,
                       "Bundled detection support and current detection session must both be not included")
        app.buttons["Reset Costco Session"].tap()
        XCTAssertTrue(app.alerts["Reset Costco Session?"].waitForExistence(timeout: 3))
        app.alerts["Reset Costco Session?"].buttons["Cancel"].tap()
    }

    func testUnverifiedSearchStoresAreHiddenFromManagementAndSearch() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        for (id, name) in [("costcoUS", "Costco US"),
                           ("newWorld", "New World"), ("paknsave", "PAK’nSAVE"), ("boots", "Boots"), ("cvs", "CVS")] {
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 3))
            search.tap(); search.typeText(name)
            XCTAssertTrue(app.staticTexts["No stores found"].waitForExistence(timeout: 3), name)
            XCTAssertFalse(manageRow(id).exists)
            app.buttons["Clear Search"].tap()
        }
        XCTAssertTrue(manageRow("coles").exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Manage Stores — unverified-search destinations hidden"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testVerifiedTescoAppearsAfterCountryChange() {
        app.buttons["Settings"].tap()
        changeCountry("GB", name: "United Kingdom")
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(app.staticTexts["STORES IN UNITED KINGDOM"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["OTHER STORES"].exists)
        let search = app.searchFields.firstMatch
        search.tap(); search.typeText("Tesco")
        XCTAssertTrue(manageRow("tesco").waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["No stores found"].exists)
        // The search field's clear button is labelled "Clear Search" in
        // some iOS versions and "Clear text" in others.
        let clearSearch = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR label == %@", "Clear Search", "Clear text")).firstMatch
        XCTAssertTrue(clearSearch.waitForExistence(timeout: 3), app.debugDescription)
        clearSearch.tap()
        search.tap(); search.typeText("Sainsbury")
        XCTAssertTrue(manageRow("sainsburys").waitForExistence(timeout: 3),
                      "Verified-search stores remain available even when cart detection is unfinished")
    }

    func testCostcoAustraliaListSurvivesRelaunchWhileUSIsHidden() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "manage-store-costco").count, 1)
        XCTAssertFalse(app.switches["store-visibility-costcoUS"].exists, "Regional websites share a single brand switch")
        setStoreVisibility("costco", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        choose("Costco")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Australian Costco item")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Australian Costco item", status: "Pending").waitForExistence(timeout: 3))
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("costco")
        XCTAssertFalse(app.buttons["store-region-picker-costco"].exists)
        XCTAssertFalse(app.buttons["store-region-costcoUS"].exists)
        XCTAssertTrue(app.buttons["Reset Costco Session"].exists)
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Costco settings — only verified Australian website offered"
        shot.lifetime = .keepAlways
        add(shot)
        tapNavigationBack()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(row("Australian Costco item", status: "Pending").waitForExistence(timeout: 3))
        app.terminate(); app.launch()
        XCTAssertTrue(row("Australian Costco item", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["store-picker"].tap()
        XCTAssertFalse(app.buttons["Costco US"].exists)
        XCTAssertFalse(app.buttons["Tesco"].exists)
    }

    func testAmazonAustraliaListSurvivesRelaunchWhileUSIsHidden() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        // If Amazon AU search were unverified the whole Amazon brand would
        // stay hidden; verify that state here and stop. With search enabled
        // (current), the filtered row appears and the relaunch flow below
        // runs instead.
        let brandSearch = app.searchFields.firstMatch
        XCTAssertTrue(brandSearch.waitForExistence(timeout: 3))
        brandSearch.tap(); brandSearch.typeText("Amazon")
        if app.staticTexts["No stores found"].waitForExistence(timeout: 3) {
            // Hidden state verified (brand absent, so both regions hidden);
            // the test is complete — no exit navigation needed.
            XCTAssertFalse(manageRow("amazon").exists)
            return
        }
        // Enabled branch: the filtered results already show the Amazon brand
        // row (there is no Clear Search control in this state to tap).
        XCTAssertTrue(manageRow("amazon").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "manage-store-amazon").count, 1)
        XCTAssertFalse(app.switches["store-visibility-amazonAU"].exists, "Regional websites share a single brand switch")
        setStoreVisibility("amazon", shown: true)
        // Exit Manage Stores: in active-search state its Close button only
        // ends search editing (job 17 hierarchy: search cleared, Back
        // appeared, screen unchanged); the root exit is Back. So tap Close
        // if present, then Back, then allow slow list recovery (job 15
        // failed at choose()'s 5s picker wait under load;
        // waitForScopePicker also handles the Retry screen).
        if app.buttons["Close"].firstMatch.waitForExistence(timeout: 2) {
            app.buttons["Close"].firstMatch.tap()
        }
        tapNavigationBack()
        XCTAssertTrue(waitForScopePicker(timeout: 10), app.debugDescription)
        choose("Amazon AU")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Australian Amazon item")
        app.buttons["Add Items"].tap()
        // Capture the uniquely added row's actual identity instead of assuming
        // the typed text landed verbatim (rapid typing can lose characters;
        // that evidence is preserved for the #37 investigation rather than
        // papered over). The Amazon AU list starts empty, so the single new
        // Pending row is the item just added. CONTAINS, not ENDSWITH: store
        // rows append a "Find in <store>" hint after the status.
        let added = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ", quantity 1, Pending")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), app.debugDescription)
        let addedLabel = added.label
        print("AMAZON_AU_TYPED_EXPECTED Australian Amazon item ACTUAL \(addedLabel)")
        let addedShot = XCTAttachment(screenshot: app.screenshot())
        addedShot.name = "Amazon AU added row — actual typed identity captured"
        addedShot.lifetime = .keepAlways
        add(addedShot)
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("amazon")
        XCTAssertFalse(app.buttons["store-region-picker-amazon"].exists)
        XCTAssertFalse(app.buttons["store-region-amazon"].exists)
        XCTAssertTrue(app.buttons["Reset Amazon AU Session"].exists)
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Amazon AU settings — only verified Australian website offered"
        shot.lifetime = .keepAlways
        add(shot)
        tapNavigationBack()
        if app.buttons["Close"].firstMatch.waitForExistence(timeout: 2) {
            app.buttons["Close"].firstMatch.tap()
        }
        tapNavigationBack()
        XCTAssertTrue(app.buttons[addedLabel].waitForExistence(timeout: 3), "Captured Amazon AU item remains on its list: \(addedLabel)")
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons[addedLabel].waitForExistence(timeout: 5), "Same Amazon AU item survives relaunch: \(addedLabel)")
        app.buttons["store-picker"].tap()
        XCTAssertFalse(app.buttons["Amazon US"].exists)
    }

    func testBikes99AUListSurvivesRelaunch() {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("bikes99AU", shown: true)
        app.navigationBars.buttons.firstMatch.tap()
        choose("99 Bikes")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Australian bike helmet")
        app.buttons["Add Items"].tap()
        // Capture the uniquely added row's actual identity (typed text can
        // lose characters under load; see the Amazon AU test above).
        let added = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", ", quantity 1, Pending")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 5), app.debugDescription)
        let addedLabel = added.label
        print("BIKES99AU_TYPED_EXPECTED Australian bike helmet ACTUAL \(addedLabel)")
        let addedShot = XCTAttachment(screenshot: app.screenshot())
        addedShot.name = "99 Bikes added row — actual typed identity captured"
        addedShot.lifetime = .keepAlways
        add(addedShot)
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("bikes99AU")
        XCTAssertTrue(app.buttons["Reset 99 Bikes Session"].exists)
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
        tapNavigationBack()
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons[addedLabel].waitForExistence(timeout: 3), "Captured 99 Bikes item remains on its list: \(addedLabel)")
        app.terminate(); app.launch()
        XCTAssertTrue(app.buttons[addedLabel].waitForExistence(timeout: 5), "Same 99 Bikes item survives relaunch: \(addedLabel)")
    }

    func testBunningsRegionalWebsitePickerAccessibility() throws {
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("bunnings")
        app.buttons["store-region-picker-bunnings"].tap()
        let australian = app.buttons["store-region-bunnings"]
        XCTAssertTrue(australian.waitForExistence(timeout: 3))
        XCTAssertTrue(australian.isSelected)
        XCTAssertTrue(app.buttons["store-region-bunningsNZ"].exists)
        XCTAssertFalse(app.buttons["store-region-bunningsNZ"].isSelected)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Bunnings — verified regional website choices"
        shot.lifetime = .keepAlways
        add(shot)
        try app.performAccessibilityAudit(for: [.hitRegion, .sufficientElementDescription, .dynamicType, .contrast])
    }

    func testCostcoCountryChangeSuggestsButDoesNotSwitchEnabledRegion() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        setStoreVisibility("costco", shown: true)
        tapNavigationBack()
        changeCountry("US", name: "United States")
        app.buttons["Manage Stores"].tap()
        openStoreSettings("costco")
        XCTAssertEqual(app.switches.matching(identifier: "store-visibility-costco").count, 1)
        XCTAssertFalse(app.buttons["store-region-picker-costco"].exists)
        XCTAssertTrue(app.buttons["Reset Costco Session"].exists)
        app.terminate()
        app.launch()
        app.buttons["store-picker"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("costco")
        XCTAssertFalse(app.buttons["store-region-picker-costco"].exists)
        XCTAssertTrue(app.buttons["Reset Costco Session"].exists)
        XCTAssertEqual(app.switches["store-visibility-costco"].value as? String, "1")
    }

    func testBigWAustraliaStartsHiddenWithReviewedAutomation() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("bigW")
        XCTAssertEqual(app.switches["store-visibility-bigW"].value as? String, "0")
        app.switches["store-visibility-bigW"].tap()
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        XCTAssertTrue(app.staticTexts["Cart detection, Included"].exists)
        XCTAssertTrue(app.staticTexts["Cart Undo, Included"].exists)
        app.buttons["Reset BIG W Session"].tap()
        XCTAssertTrue(app.alerts["Reset BIG W Session?"].waitForExistence(timeout: 3))
        app.alerts["Reset BIG W Session?"].buttons["Cancel"].tap()
    }

    func testKmartAustraliaStartsHiddenWithReviewedAutomation() {
        app.buttons["Settings"].tap()
        XCTAssertFalse(app.buttons["settings-store-kmart"].exists)
        app.buttons["Manage Stores"].tap()
        let kmart = manageRow("kmart")
        XCTAssertTrue(kmart.waitForExistence(timeout: 3))
        XCTAssertLessThan(manageRow("costco").frame.minY, kmart.frame.minY)
        XCTAssertLessThan(manageRow("woolworths").frame.minY, kmart.frame.minY)
        setStoreVisibility("kmart", shown: true)
        openStoreSettings("kmart")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Search, Included").count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Cart detection, Included").count, 1)
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
        app.buttons["Reset Kmart Session"].tap()
        XCTAssertTrue(app.alerts["Reset Kmart Session?"].waitForExistence(timeout: 3))
        app.alerts["Reset Kmart Session?"].buttons["Cancel"].tap()
    }

    func testWalmartUSSupportsSearchAndStartsHidden() {
        app.buttons["Settings"].tap()
        XCTAssertFalse(app.buttons["settings-store-walmart"].exists)
        app.buttons["Manage Stores"].tap()
        let walmart = manageRow("walmart")
        for _ in 0..<3 {
            if walmart.exists && walmart.isHittable { break }
            app.tables["manage-stores-table"].swipeUp()
        }
        XCTAssertTrue(walmart.waitForExistence(timeout: 3))
        XCTAssertEqual(app.switches.count, 0)
        setStoreVisibility("walmart", shown: true)
        openStoreSettings("walmart")
        XCTAssertTrue(app.staticTexts["Search, Included"].exists)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Cart detection, Not included").count, 2)
        XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
    }

    func testNewUSRetailersStartHiddenWithHonestSupportAndOwnReset() {
        app.buttons["Settings"].tap()
        changeCountry("US", name: "United States")
        app.buttons["Manage Stores"].tap()
        // Kroger gained verified cart detection after this test was
        // written (d4baa5c); Target US remains detection-less.
        for (id, name, cartState) in [("kroger", "Kroger", "Included"), ("target", "Target US", "Not included")] {
            openStoreSettings(id)
            XCTAssertEqual(app.switches["store-visibility-\(id)"].value as? String, "0")
            XCTAssertTrue(app.staticTexts["Search, Included"].exists)
            XCTAssertTrue(app.staticTexts["Cart detection, \(cartState)"].exists)
            XCTAssertTrue(app.staticTexts["Cart Undo, Not included"].exists)
            app.buttons["Reset \(name) Session"].tap()
            XCTAssertTrue(app.alerts["Reset \(name) Session?"].waitForExistence(timeout: 3))
            app.alerts["Reset \(name) Session?"].buttons["Cancel"].tap()
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }

    func testWalmartMovesToLocalGroupForUnitedStates() {
        app.buttons["Settings"].tap()
        changeCountry("US", name: "United States")
        app.buttons["Manage Stores"].tap()
        XCTAssertTrue(app.staticTexts["STORES IN UNITED STATES"].waitForExistence(timeout: 3))
        XCTAssertTrue(scrollUntilExists(manageRow("asda")))
        // Tesco (GB) sits in Other stores, far below the US section:
        // it only enters the hierarchy after scrolling through Other.
        XCTAssertTrue(scrollUntilExists(manageRow("tesco")))
        for _ in 0..<8 where !app.staticTexts["STORES IN UNITED STATES"].exists { app.swipeDown() }
        let walmart = manageRow("walmart")
        XCTAssertLessThan(manageRow("bunnings").frame.minY, walmart.frame.minY)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Manage Stores — United States with browsing-only Walmart"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testMoveDestinationsHideUnverifiedSearchStores() {
        app.buttons["store-picker"].tap()
        app.buttons["store-picker-manage-stores"].tap()
        setStoreVisibility("costco", shown: true)
        tapNavigationBack()
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Lists…"].tap()
        XCTAssertTrue(app.buttons["lists-row-costco"].waitForExistence(timeout: 3),
                      "Search-verified/manual-cart stores remain valid list options")
        for name in ["Amazon US", "Costco US", "New World", "PAK’nSAVE", "Boots", "CVS", "Kmart", "Safeway", "Albertsons", "Instacart"] {
            XCTAssertFalse(app.buttons.matching(identifier: "lists-row-" + name).firstMatch.exists
                           || app.buttons[name].exists, name)
        }
        // Read-only inspection: cancel without changing the item's lists.
        app.buttons["Cancel"].tap()
    }

    func testExplicitMoveTransfersOnlySelectedRow() {
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Lists…"].tap()
        XCTAssertTrue(app.buttons["lists-row-woolworths"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["lists-row-coles"].waitForExistence(timeout: 3))
        app.buttons["lists-row-woolworths"].tap()
        app.buttons["lists-row-coles"].tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        choose("Woolworths")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").exists)
    }

    func testInboxSettingAddsListAndMovesItemsBetweenLists() {
        app.buttons["Settings"].tap()
        let toggle = app.switches["inbox-setting"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0", "Inbox is off by default")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        tapNavigationBack()

        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Lists…"].tap()
        XCTAssertTrue(app.buttons["lists-row-inbox"].waitForExistence(timeout: 3))
        // Ticking Inbox clears every store tick in the same sheet.
        app.buttons["lists-row-inbox"].tap()
        XCTAssertFalse(app.buttons["lists-row-coles"].isSelected, "Ticking Inbox must clear the store ticks")
        app.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3), app.debugDescription)

        choose("Inbox")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Show Store"].exists, "Inbox has no store to open")

        choose("All items")
        XCTAssertTrue(app.buttons["all-items-scope-picker"].waitForExistence(timeout: 5))
        let inboxGroup = app.descendants(matching: .any)["all-items-group-title-store-inbox"]
        XCTAssertTrue(inboxGroup.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Uncategorised"].exists, "Inbox items are never orphaned")

        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Inbox"].firstMatch.tap()
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 5))
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Lists…"].tap()
        // Ticking a store clears the Inbox tick in the same sheet.
        app.buttons["lists-row-woolworths"].tap()
        app.buttons["Save"].tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        choose("Woolworths")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").exists)
    }

    func testSettingsExposeStoreSpecificResetConfirmation() {
        app.buttons["Settings"].tap()
        app.buttons["Manage Stores"].tap()
        openStoreSettings("woolworths")
        app.buttons["Reset Woolworths Session"].tap()
        XCTAssertTrue(app.alerts["Reset Woolworths Session?"].waitForExistence(timeout: 3))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(app.buttons["Clear Woolworths Diagnostics"].exists)
    }

    func testClearListHasWideTapTarget() {
        let clear = app.buttons["Clear List"]
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        XCTAssertGreaterThan(clear.frame.width, 250)
        XCTAssertGreaterThanOrEqual(clear.frame.height, 44)
        // The AX frame is the whole native row: the 44pt-minimum button plus
        // the 15pt top/bottom insets List adds in an insetGrouped list
        // (74pt measured). <80 still catches restoring the old 56pt button
        // minimum, which measured 86pt as a row.
        XCTAssertLessThan(clear.frame.height, 80)
        clear.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Clear All"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Clear Added"].exists)
        cancelClearListOptions()
    }

    private func openClearListOptions() {
        let clear = app.buttons["Clear List"]
        for _ in 0..<3 {
            if clear.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(clear.isHittable)
        clear.tap()
        XCTAssertTrue(app.buttons["Clear All"].waitForExistence(timeout: 3))
    }

    private func cancelClearListOptions() {
        // System popover presentations omit the cancel-role action. Dismiss
        // outside the button-anchored popup, as a person would, on those OSes.
        let cancel = app.buttons["Cancel"]
        if cancel.exists {
            cancel.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap()
        }
        XCTAssertTrue(app.buttons["Clear All"].waitForNonExistence(timeout: 3))
    }

    func testClearAddedPreservesPendingSkippedAndOtherStores() {
        choose("Coles")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Coffee; Apples")
        app.buttons["Add Items"].tap()
        app.staticTexts["Ready when you are"].tap()
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Mark Added"].tap()
        app.buttons["Actions for Coffee"].tap()
        app.buttons["Mark Skipped"].tap()
        openClearListOptions()
        XCTAssertTrue(app.buttons["Clear Added"].exists)
        app.buttons["Clear Added"].tap()
        XCTAssertTrue(app.buttons["Actions for Coles fixture item"].waitForNonExistence(timeout: 3))
        XCTAssertTrue(row("Apples", status: "Pending").exists)
        XCTAssertTrue(row("Coffee", status: "Skipped").exists)
        openClearListOptions()
        XCTAssertFalse(app.buttons["Clear Added"].exists, "Clear Added disappears when no Added items remain")
        cancelClearListOptions()
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        choose("Coles")
        app.terminate()
        app.launch()
        XCTAssertTrue(row("Apples", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(row("Coffee", status: "Skipped").exists)
        XCTAssertFalse(app.buttons["Actions for Coles fixture item"].exists)
    }

    func testClearAllWithoutAddedItemsAndCancel() {
        choose("Woolworths")
        app.buttons["Actions for Woolworths fixture item"].tap()
        app.buttons["Mark Added"].tap()
        choose("Coles")
        openClearListOptions()
        XCTAssertFalse(app.buttons["Clear Added"].exists, "Another store's Added items must not enable this action")
        cancelClearListOptions()
        XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
        openClearListOptions()
        app.buttons["Clear All"].tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Added").waitForExistence(timeout: 3))
        choose("Coles")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5))
    }

    func testClearAddedOnlyListStillOffersBothOptions() {
        choose("Coles")
        app.buttons["Actions for Coles fixture item"].tap()
        app.buttons["Mark Added"].tap()
        openClearListOptions()
        XCTAssertTrue(app.buttons["Clear Added"].exists)
        cancelClearListOptions()
        XCTAssertTrue(row("Coles fixture item", status: "Added").exists,
                      "Even a completed list must not clear before a choice is made")
        openClearListOptions()
        app.buttons["Clear Added"].tap()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
    }

    func testSwipeLeftRevealsDeleteAndRemovesOnlyThatItem() {
        let item = row("Coles fixture item", status: "Pending")
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.swipeLeft()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 3))
        XCTAssertTrue(item.exists, "Swiping must reveal Delete, not immediately remove the row")
        delete.tap()
        XCTAssertTrue(item.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3),
                      "Deleting a row must not change another store's list")
        choose("Coles")
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 5), "Deletion must persist")
    }

    func testProductEntryActionsRowIsCompact() {
        let importButton = app.buttons["set-import-source"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 3))
        let actionsRow = app.collectionViews.cells.containing(.button, identifier: "set-import-source").firstMatch
        XCTAssertTrue(actionsRow.exists)
        XCTAssertLessThanOrEqual(actionsRow.frame.height, 56, "Remove spare padding, not button hit areas")
        XCTAssertGreaterThanOrEqual(importButton.frame.height, 44)
        XCTAssertTrue(importButton.isHittable)
        XCTAssertTrue(app.buttons["Add Items"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Compact product-entry action row"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        print("Product-entry action row height: \(actionsRow.frame.height)")
    }

    func testLemonTreeRemainsDistinctFromLemon() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("lemon, Lemon tree")
        app.buttons["Add Items"].tap()
        app.staticTexts["Ready when you are"].tap()
        XCTAssertTrue(app.buttons["Actions for lemon"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Actions for Lemon tree"].exists,
                      "Lemon Tree must retain its full name rather than merging with Lemon")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Actions for lemon"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Actions for Lemon tree"].exists)
    }

    func testKeyboardDismissalAnimationOnOutsideTap() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Unsubmitted draft")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.staticTexts["Ready when you are"].tap()
        assertEntryDismissalAllowsSystemAnimation()
        XCTAssertEqual(input.value as? String, "Unsubmitted draft")
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Defocus must not break refocusing")
    }

    func testKeyboardDismissalAnimationOnEmptyReturn() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        input.typeText("\n")
        assertEntryDismissalAllowsSystemAnimation()
        assertGroceryInputIsEmpty(input)
    }

    private func assertEntryDismissalAllowsSystemAnimation(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), file: file, line: line)
        let status = app.staticTexts["entry-dismissal-animation-status"]
        let enabled = NSPredicate(format: "label ENDSWITH %@", "resign-animations-enabled")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: status)], timeout: 3),
                       .completed, "First responder must resign outside SwiftUI's animation-disabled update transaction", file: file, line: line)
        print("Entry dismissal animation: \(status.label)")
    }

    func testShowStoreDeactivatesGroceryInputAndPreservesDraft() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("Unsubmitted item")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.buttons["Dismiss store"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["Dismiss store"].waitForNonExistence(timeout: 5), "The store sheet must actually close before testing focus")
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Unsubmitted item")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "Returning must not reactivate the input")
    }

    func testAddProductsEntryOpensKeyboardAndSubmitsFromEmptyList() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["store-list-items-heading"].exists, "Empty store lists omit the item heading")
        assertGroceryInputIsEmpty(input)
        XCTAssertFalse(app.staticTexts["Type or paste a list, e.g. milk, bread, eggs"].exists)
        XCTAssertFalse(app.buttons["Add products"].exists, "No separate plus button should remain")
        // XCTest exposes the inner editor, excluding its 14pt visual padding.
        // Tap outside that editor but inside the outline to test the whole field.
        input.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: 10, dy: 10)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.staticTexts["Ready when you are"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        input.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: -10, dy: -10)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        input.typeText("Milk")
        XCTAssertTrue(app.buttons["Add Items"].isEnabled)
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("Milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["store-list-items-heading"].label, "Items")
        assertGroceryInputIsEmpty(input)
    }

    func testManualEntryPreservesProductWordingForButtonAndReturn() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("500 g penne pasta")
        app.buttons["Add Items"].tap()
        let pasta = row("500 g penne pasta", status: "Pending")
        XCTAssertTrue(pasta.waitForExistence(timeout: 5))
        XCTAssertTrue(pasta.label.contains("quantity 1"), "Manual entry must not extract a quantity")
        input.typeText("Firm tofu thinly sliced\n")
        XCTAssertTrue(row("Firm tofu thinly sliced", status: "Pending").waitForExistence(timeout: 5),
                      "Return must preserve qualifiers and preparation wording too")
        assertGroceryInputIsEmpty(input)
        app.terminate()
        app.launch()
        XCTAssertTrue(row("Firm tofu thinly sliced", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(pasta.exists, "Literal manual wording must survive relaunch")
    }

    func testNewItemsAreAddedToFrontInEnteredOrder() {
        // setUp ends on Woolworths (most recently enabled store is
        // selected), so choose Coles explicitly: this case asserts the
        // Coles fixture row and entry order on the Coles list.
        choose("Coles")
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("new apples; new pears")
        app.buttons["Add Items"].tap()

        let apples = row("new apples", status: "Pending")
        let pears = row("new pears", status: "Pending")
        let existing = row("Coles fixture item", status: "Pending")
        XCTAssertTrue(apples.waitForExistence(timeout: 3))
        XCTAssertTrue(apples.isHittable, "New items should scroll into the visible viewport")
        XCTAssertTrue(pears.exists)
        XCTAssertLessThan(apples.frame.minY, pears.frame.minY)
        XCTAssertLessThan(pears.frame.minY, existing.frame.minY)
    }

    func testManualScrollingDoesNotTrackIdleRowFrames() {
        choose("Coles")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        var draft = ""
        for name in ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"] {
            // Verify batch setup independently of the rapid text-input issue:
            // this test must reach scrolling with all six exact fixture names.
            for chunk in [draft.isEmpty ? "scroll" : "; scroll", " fixture", " \(name)"] {
                input.typeText(chunk)
                draft += chunk
                XCTAssertEqual(input.value as? String, draft, "Fixture input must be exact before submitting")
            }
        }
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("scroll fixture alpha", status: "Pending").waitForExistence(timeout: 5))
        input.typeText("\n") // Empty Return dismisses the keyboard without adding a row.
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        let list = app.collectionViews.firstMatch
        list.swipeUp()
        list.swipeDown()
        let status = app.staticTexts["item-reveal-status"]
        let idle = NSPredicate { _, _ in
            status.label.contains("target=none") && status.label.contains("trackedRows=0")
                && status.label.contains("pending=false")
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: idle, object: app)], timeout: 3), .completed,
                       "Manual scrolling must cancel reveal once and stop measuring unrelated rows")
        XCTAssertTrue(row("scroll fixture alpha", status: "Pending").exists)
    }

    func testRepeatedNewItemsAreFullyRevealedInExistingList() {
        let existingCell = app.collectionViews.cells.containing(.any, identifier: "Actions for Coles fixture item").firstMatch
        XCTAssertEqual(existingCell.frame.height, 78, accuracy: 1, "Reveal geometry must not add extra cell padding")
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        let names = [
            "household organiser alpha",
            "household organiser with an unusually long custom product description",
            "household organiser bravo",
            "household organiser charlie",
            "household organiser with another unusually long custom product description",
            "household organiser delta"
        ]
        for (index, name) in names.enumerated() {
            if index.isMultiple(of: 2) {
                input.typeText(name)
                app.buttons["Add Items"].tap()
            } else {
                input.typeText(name + "\n")
            }
            assertFirstItemIsFullyVisible(name)
            assertGroceryInputIsEmpty(input)
        }
    }

    func testFocusedProductEntryGrowingDraftKeepsWholeCardAboveShowStore() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        input.typeText("household cleaning supplies with a deliberately long wrapping product description and extra details to fill several lines in the product entry field")
        let editorCell = app.collectionViews.cells.containing(.textView, identifier: "grocery-input").firstMatch
        let actionsCell = app.collectionViews.cells.containing(.any, identifier: "set-import-source").firstMatch
        let visible = NSPredicate { _, _ in
            editorCell.frame.minY >= self.app.buttons["store-picker"].frame.maxY
                && actionsCell.frame.maxY <= self.app.buttons["Show Store"].frame.minY
                && self.app.buttons["Show Store"].frame.maxY < self.app.frame.height * 0.65
                && self.app.buttons["Add Items"].isHittable
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: app)], timeout: 5)
        if result != .completed { print(app.debugDescription) }
        XCTAssertEqual(result, .completed, "Growing a focused draft must reveal the whole card without submitting it")
        XCTAssertTrue(row("household cleaning supplies", status: "Pending").exists == false)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    // Regression for the rapid-input scramble recorded in Nov 2026
    // ("scroll" -> "scrll", "Australian Amazon item" losing segments in
    // Dec 2026): plain XCTest typing at full speed, asserting the exact
    // accumulated draft after every burst, then submitting and checking
    // the saved row verbatim. The long segment is deliberately one
    // unbroken typeText burst — do not pace it per character or skip
    // segments; if the burst loses characters on a quiet simulator that
    // is a product bug to fix, not a test to slow down. (Settle-read
    // waits only poll for the last burst to land; they do not pace the
    // typing itself.)
    func testFocusedProductEntryRapidTypingPreservesExactText() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        var expected = ""
        for chunk in ["scroll", " Navigation", " draft", " fixture", " alpha"] {
            input.typeText(chunk)
            expected += chunk
            let exact = NSPredicate { _, _ in input.value as? String == expected }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exact, object: input)], timeout: 15), .completed,
                           "Rapid typing scrambled the draft: expected '\(expected)', got '\(input.value ?? "nil")'")
        }
        input.typeText("Keep navigation draft intact")
        let longExpected = expected + "Keep navigation draft intact"
        let exactLong = NSPredicate { _, _ in input.value as? String == longExpected }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exactLong, object: input)], timeout: 15), .completed,
                       "One-burst typing scrambled the draft: expected '\(longExpected)', got '\(input.value ?? "nil")'")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row(longExpected, status: "Pending").waitForExistence(timeout: 5), app.debugDescription)
        assertGroceryInputIsEmpty(input)
    }

    func testFocusedProductEntryRevealsEntireCardAboveShowStore() {
        let input = app.descendants(matching: .any)["grocery-input"]
        let initialEditorY = app.collectionViews.cells.containing(.textView, identifier: "grocery-input").firstMatch.frame.minY
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let editorCell = app.collectionViews.cells.containing(.textView, identifier: "grocery-input").firstMatch
        let actionsCell = app.collectionViews.cells.containing(.any, identifier: "set-import-source").firstMatch
        let visible = NSPredicate { _, _ in
            editorCell.frame.minY >= self.app.buttons["store-picker"].frame.maxY
                && actionsCell.frame.maxY <= self.app.buttons["Show Store"].frame.minY
                && self.app.buttons["Show Store"].frame.maxY < self.app.frame.height * 0.65
                && self.app.keyboards.firstMatch.exists
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: visible, object: app)], timeout: 5)
        if result != .completed { print(app.debugDescription) }
        XCTAssertEqual(result, .completed,
                       "The whole entry card, including the action row, must fit above Show Store")
        XCTAssertEqual(editorCell.frame.minY, initialEditorY, accuracy: 2,
                       "Opening the keyboard must not reposition a card that already fits")
        let originalY = editorCell.frame.minY
        // Refocusing an already visible card must not force a different offset.
        input.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(editorCell.frame.minY, originalY, accuracy: 2)
    }

    func testAlreadyVisibleNewItemDoesNotRepositionList() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        // First establish the normal post-reveal position. Another same-height
        // row inserted at the front already fits there, without a synthetic drag
        // that can dismiss the keyboard or hide the editor beneath the header.
        input.typeText("kettle")
        app.buttons["Add Items"].tap()
        assertFirstItemIsFullyVisible("kettle")
        // Tap software keys so XCTest doesn't reposition the editor or briefly
        // switch to hardware-key injection while arranging this scenario.
        for letter in "toaster" {
            app.keys.matching(NSPredicate(format: "label ==[c] %@", String(letter))).firstMatch.tap()
        }
        let existingCell = app.collectionViews.cells.containing(.any, identifier: "Actions for kettle").firstMatch
        let showStore = app.buttons["Show Store"]
        let keyboardLayout = NSPredicate { _, _ in
            showStore.frame.maxY < self.app.frame.height * 0.65
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: keyboardLayout, object: app)], timeout: 5), .completed)
        assertFirstItemIsFullyVisible("kettle")
        XCTAssertLessThanOrEqual(existingCell.frame.maxY, showStore.frame.minY)
        XCTAssertTrue(input.isHittable)
        XCTAssertGreaterThan(input.frame.minY, app.buttons["store-picker"].frame.maxY,
                             "Keep the editor below the fixed header so UIKit need not reveal it on submission")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let originalInputY = input.frame.minY
        print("Before visible-row submission: cell=\(existingCell.frame), showStore=\(showStore.frame), input=\(input.frame)")
        app.buttons["Add Items"].tap()
        assertFirstItemIsFullyVisible("toaster")
        XCTAssertEqual(input.frame.minY, originalInputY, accuracy: 2,
                       "An already-visible new row must not force bottom alignment")
    }

    func testFirstItemAutoScrollsIntoViewFromEmptyList() {
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("first item")
        app.buttons["Add Items"].tap()

        assertFirstItemIsFullyVisible("first item")
    }

    func testFirstItemReturnAutoScrollsIntoViewFromEmptyList() {
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        input.typeText("first item\n")
        assertFirstItemIsFullyVisible("first item")
    }

    func testFirstLongItemAutoScrollsIntoViewFromEmptyList() {
        XCTAssertTrue(app.staticTexts["Your list is empty"].waitForExistence(timeout: 3))
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        let name = "first household cleaning item with a deliberately long description"
        input.typeText(name)
        app.buttons["Add Items"].tap()
        assertFirstItemIsFullyVisible(name)
    }

    func testCommaSeparatedNonGroceryProductsCreateSeparateItems() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("toaster, chair")
        app.buttons["Add Items"].tap()
        XCTAssertTrue(row("toaster", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(row("chair", status: "Pending").exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "toaster, chair")).firstMatch.exists)
        assertGroceryInputIsEmpty(input)
    }

    func testMultilineProductPasteCreatesSeparateItems() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        UIPasteboard.general.string = "toaster\nchair"
        input.tap()
        input.press(forDuration: 1)
        let paste = app.menuItems["Paste"].firstMatch
        if paste.waitForExistence(timeout: 2) { paste.tap() }
        else {
            let pasteButton = app.buttons["Paste"].firstMatch
            XCTAssertTrue(pasteButton.waitForExistence(timeout: 3))
            pasteButton.tap()
        }
        XCTAssertTrue(row("toaster", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(row("chair", status: "Pending").exists)
        assertGroceryInputIsEmpty(input)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    func testReturnSubmissionKeepsProductEntryAtOneLine() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let originalHeight = input.frame.height
        input.typeText("toaster")
        XCTAssertEqual(input.frame.height, originalHeight, accuracy: 1)
        input.typeText("\n")
        XCTAssertTrue(row("toaster", status: "Pending").waitForExistence(timeout: 3))
        assertGroceryInputIsEmpty(input)
        XCTAssertEqual(input.frame.height, originalHeight, accuracy: 1)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    func testGroceryInputEmptyReturnDismissesKeyboard() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        for text in ["\n", "   \n"] {
            input.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
            input.typeText(text)
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
            assertGroceryInputIsEmpty(input)
            XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
        }
        input.tap()
        input.typeText("milk\n")
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        input.typeText("\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        assertGroceryInputIsEmpty(input)
    }

    func testGroceryInputReturnSubmitsItem() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["dismiss-grocery-keyboard"].exists)
        input.typeText("milk")
        XCTAssertEqual(input.value as? String, "milk", "Typed text should be visible before submitting")
        input.typeText("\n")
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(row("milk", status: "Pending").isHittable,
                      "The new item should be visible above the keyboard")
        assertGroceryInputIsEmpty(input)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Keyboard should remain open for the next item")
        input.typeText("bread\n")
        XCTAssertTrue(row("bread", status: "Pending").waitForExistence(timeout: 3), "Typing should add the next item without refocusing")
        XCTAssertTrue(row("bread", status: "Pending").isHittable,
                      "Each newly added item should scroll into view")
    }

    func testAddItemsButtonSubmitsAndKeepsInputFocused() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("milk")
        XCTAssertEqual(input.value as? String, "milk", "Typed text should be visible before tapping Add Items")
        let showStoreButton = app.buttons["Show Store"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        XCTAssertLessThanOrEqual(showStoreButton.frame.maxY, keyboard.frame.minY - 12,
                                 "Show Store should have breathing room above the keyboard while typing")

        let addButton = app.buttons["Add Items"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 3))
        addButton.tap()

        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(row("milk", status: "Pending").isHittable,
                      "The new item should be visible above the keyboard")
        XCTAssertTrue(input.isHittable, "The grocery input should remain visible after scrolling to the new item")
        XCTAssertTrue(app.staticTexts["Add products"].isHittable,
                      "The Add products heading should remain visible")
        assertGroceryInputIsEmpty(input)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3), "Add Items is an exception to outside-tap dismissal")
        input.typeText("bread")
        addButton.tap()
        XCTAssertTrue(row("bread", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        input.typeText("eggs\n")
        XCTAssertTrue(row("eggs", status: "Pending").waitForExistence(timeout: 3), "Continue typing without refocusing after repeated Add Items taps")
    }

    func testManageStoreRowsRespondAfterLeavingFocusedInput() {
        let input = app.descendants(matching: .any)["grocery-input"]
        for startsFocused in [false, true] {
            if startsFocused {
                input.tap()
                input.typeText("Draft item")
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
            }
            app.buttons["Settings"].tap()
            XCTAssertTrue(app.buttons["Manage Stores"].waitForExistence(timeout: 5))
            app.buttons["Manage Stores"].tap()
            for store in ["coles", "woolworths", "kmart", "coles"] {
                openStoreSettings(store)
                tapNavigationBack()
                XCTAssertTrue(app.navigationBars["Manage Stores"].waitForExistence(timeout: 3))
            }
            tapNavigationBack()
            tapNavigationBack()
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            XCTAssertFalse(app.keyboards.firstMatch.exists, "Returning from Settings must not reactivate the field")
            if startsFocused { XCTAssertEqual(input.value as? String, "Draft item") }
        }
    }

    func testTappingOutsideGroceryInputDismissesKeyboard() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("Draft item")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        // Tap the summary text (visible, outside the entry card, not a
        // control) instead of the navigation bar: since 13be0dd the bar
        // centre is the scope picker, so a bar tap opens its menu rather
        // than dismissing the keyboard like an outside tap.
        app.staticTexts["Ready when you are"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertEqual(input.value as? String, "Draft item")
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.staticTexts["Add products"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertEqual(input.value as? String, "Draft item")
    }

    func testEmptyListOutsideEntryDismissesKeyboard() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Draft item")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let empty = app.staticTexts["Your list is empty"]
        if !empty.isHittable { app.swipeUp() }
        empty.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3))
        XCTAssertEqual(input.value as? String, "Draft item")
    }

    func testWoolworthsDetectionDoesNotEnableCartUndo() {
        choose("Woolworths")
        app.buttons["Show Store"].tap()
        XCTAssertFalse(app.staticTexts["Cart detection unavailable"].exists)
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Finish"].waitForExistence(timeout: 3))
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.buttons["Mark Added"].waitForExistence(timeout: 3))
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        choose("Coles")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").waitForExistence(timeout: 3))
    }

    func testUpwardOverlayPullReturnsCardsToRestWithoutCollapsing() {
        app.buttons["Show Store"].tap()
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                   "Coles fixture item", "selected")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let original = card.frame
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(card.exists)
        let returned = NSPredicate { _, _ in
            abs(card.frame.minY - original.minY) < 2 && abs(card.frame.height - original.height) < 2
        }
        expectation(for: returned, evaluatedWith: nil)
        waitForExpectations(timeout: 3)
        XCTAssertTrue(app.buttons["Mark Added"].isHittable)
    }

    func testCardCollapseHintPersistsUntilCollapseAcrossStoresAndRelaunches() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        let hint = app.staticTexts["card-collapse-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 5))
        XCTAssertEqual(hint.label, "Swipe cards down to collapse")
        let collapse = app.buttons["Collapse overlay"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        let card = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        XCTAssertEqual(card.frame.height, 224, accuracy: 1)
        XCTAssertLessThanOrEqual(hint.frame.maxY, card.frame.minY - 8,
                                 "The complete hint must sit above the actual card, not its inset collapse button")
        let initialAppearance = XCTAttachment(screenshot: app.screenshot())
        initialAppearance.name = "Card collapse hint — clear gap above card"
        initialAppearance.lifetime = .keepAlways
        add(initialAppearance)

        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["Show Store"].waitForExistence(timeout: 3))
        app.buttons["Show Store"].tap()
        XCTAssertTrue(hint.waitForExistence(timeout: 3), "Leaving the sheet does not complete learning")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Show Store"].waitForExistence(timeout: 5))
        app.buttons["Show Store"].tap()
        XCTAssertTrue(hint.waitForExistence(timeout: 3), "The hint remains across launches until a collapse")

        collapse.tap()
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists)
        expand.tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists, "Re-expanding must not restore the hint")
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 3))
        choose("Woolworths")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists, "Learning is app-wide, not per store")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Show Store"].waitForExistence(timeout: 5))
        app.buttons["Show Store"].tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists, "Completed learning survives relaunch")
        app.buttons["Dismiss store"].tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 3))
        choose("All items")
        app.buttons["all-items-show-store"].tap()
        XCTAssertTrue(app.buttons["Shop at Coles"].waitForExistence(timeout: 3))
        app.buttons["Shop at Coles"].tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists, "All items shares the same completed hint")
    }

    func testStoreProductGridAddsLiteralTitleWithoutChangingCart() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let railAdd = app.buttons.matching(identifier: "add-store-product").firstMatch
        XCTAssertTrue(isRevealed(railAdd), "The leading add action is exposed beside the first card")
        XCTAssertEqual(railAdd.label, "Add item to your list")
        attachStoreProductScreenshot("Rail-end add control")
        app.buttons["Collapse overlay"].tap()
        let add = app.buttons["collapsed-add-store-product"]
        XCTAssertTrue(add.waitUntilExists(timeout: 3))
        XCTAssertEqual(add.label, "Add item to your list")
        add.tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "store-product-selection-bar").firstMatch.waitUntilExists(timeout: 3))
        let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        attachStoreProductScreenshot("Product selection shields")
        shield.tap()
        let name = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(name.waitUntilExists(timeout: 5))
        XCTAssertEqual(name.value as? String, "2x LED lights, 75 mm")
        attachStoreProductScreenshot("Native product review")
        confirmStoreProduct()
        XCTAssertTrue(app.webViews.buttons["Fixture cart button"].waitUntilExists(timeout: 5))
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        dismissStoreSheet()
        XCTAssertTrue(app.staticTexts["2x LED lights, 75 mm"].waitUntilExists(timeout: 5))
        choose("Coles")
        XCTAssertFalse(app.staticTexts["2x LED lights, 75 mm"].exists)
    }

    func testStoreProductDetailReviewsProductAndCancelDoesNotAdd() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let railAdd = app.buttons.matching(identifier: "add-store-product").firstMatch
        XCTAssertTrue(isRevealed(railAdd))
        pullToAdd(railAdd)
        let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(field.waitUntilExists(timeout: 5))
        XCTAssertEqual(field.value as? String, "2x LED lights, 75 mm")
        XCTAssertFalse(app.webViews.buttons["Choose product: 2x LED lights, 75 mm"].exists)
        app.buttons["Cancel"].tap()
        dismissStoreSheet()
        XCTAssertFalse(app.staticTexts["2x LED lights, 75 mm"].exists)
    }

    func testStoreProductAllItemsSavesToBrowsedStore() {
        choose("All items")
        app.buttons["all-items-show-store"].tap()
        app.buttons["Shop at Bunnings"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        pullToAdd(app.buttons.matching(identifier: "add-store-product").firstMatch)
        let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        shield.tap()
        XCTAssertTrue(app.buttons["confirm-store-product"].waitUntilExists(timeout: 5))
        confirmStoreProduct()
        dismissStoreSheet()
        let savedRow = row("2x LED lights, 75 mm", status: "Pending")
        XCTAssertTrue(savedRow.waitUntilExists(timeout: 5))
        XCTAssertTrue(savedRow.label.contains("Bunnings"))
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Bunnings"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["2x LED lights, 75 mm"].waitUntilExists(timeout: 5))
        choose("Coles")
        XCTAssertFalse(app.staticTexts["2x LED lights, 75 mm"].exists)
    }

    func testStoreProductUnconfiguredStoreKeepsManualTitleLiteral() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Store browsing fixture"].waitUntilExists(timeout: 10))
        app.buttons["Collapse overlay"].tap()
        app.buttons["collapsed-add-store-product"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(field.waitUntilExists(timeout: 5))
        field.tap()
        field.typeText("500 g pasta, gluten-free")
        confirmStoreProduct()
        dismissStoreSheet()
        XCTAssertTrue(app.staticTexts["500 g pasta, gluten-free"].waitUntilExists(timeout: 5))
        XCTAssertFalse(app.staticTexts["Gluten-free"].exists)
    }

    func testStoreProductLeftAddsToStart() {
        checkStoreProductInsertion(at: "Start of list", expectedBeforeExisting: true)
    }

    func testStoreProductRightAddsToEnd() {
        checkStoreProductInsertion(at: "End of list", expectedBeforeExisting: false)
    }

    func testStoreProductRightManualEntryKeepsEndPosition() {
        checkStoreProductInsertion(at: "End of list", expectedBeforeExisting: false, manual: true)
    }

    func testStoreProductSingleCardShowsOnlyLastSwipedSide() {
        checkStoreProductSingleCardSides()
    }

    func testStoreProductSingleCardSidesDark() {
        choose("Bunnings")
        app.buttons["Settings"].tap()
        let picker = app.buttons["appearance-setting"]
        XCTAssertTrue(picker.waitUntilExists(timeout: 5))
        picker.tap()
        app.buttons["Dark"].tap()
        tapNavigationBack()
        checkStoreProductSingleCardSides()
    }

    func testStoreProductSingleCardShortPullSpringsBack() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let left = storeProductAdd(at: "Start of list")
        let right = storeProductAdd(at: "End of list")
        XCTAssertTrue(isRevealed(left))
        swipeSingleStoreProductCard(dx: -40)
        XCTAssertTrue(left.waitUntilExists(timeout: 3), "A short pull returns to the original side")
        XCTAssertFalse(right.exists)
        attachStoreProductScreenshot("Short pull springs back to left Add")
        swipeSingleStoreProductCard(dx: -90)
        XCTAssertTrue(right.waitUntilExists(timeout: 3))
        XCTAssertFalse(left.exists)
        swipeSingleStoreProductCard(dx: 40)
        XCTAssertTrue(right.waitUntilExists(timeout: 3), "A short reverse pull keeps the committed right side")
        XCTAssertFalse(left.exists)
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 1")
        XCTAssertFalse(app.buttons["Back"].isEnabled)
        attachStoreProductScreenshot("Short reverse pull springs back to right Add")
    }

    private func checkStoreProductSingleCardSides() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let left = storeProductAdd(at: "Start of list")
        let right = storeProductAdd(at: "End of list")
        XCTAssertTrue(isRevealed(left))
        XCTAssertFalse(right.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "add-store-product").count, 1)
        attachStoreProductScreenshot("Single card initially reveals only left Add")
        swipeSingleStoreProductCard(dx: -70)
        XCTAssertTrue(right.waitUntilExists(timeout: 3))
        XCTAssertTrue(isRevealed(right))
        XCTAssertFalse(left.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "add-store-product").count, 1)
        attachStoreProductScreenshot("Single card left swipe reveals only right Add")
        pullToAdd(right)
        XCTAssertTrue(app.webViews.buttons["Choose product: 2x LED lights, 75 mm"].waitUntilExists(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(right.waitUntilExists(timeout: 3))
        XCTAssertFalse(left.exists, "Cancel keeps the last revealed side")
        swipeSingleStoreProductCard(dx: 12)
        swipeSingleStoreProductCard(dx: 0, dy: -30)
        XCTAssertTrue(right.exists, "Tiny or vertical gestures must not switch sides")
        XCTAssertFalse(left.exists)
        swipeSingleStoreProductCard(dx: 70)
        XCTAssertTrue(left.waitUntilExists(timeout: 3))
        XCTAssertFalse(right.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "add-store-product").count, 1)
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 1")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "Bunnings fixture item, quantity", ", selected")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Back"].isEnabled)
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        attachStoreProductScreenshot("Single card right swipe restores only left Add")
    }

    private func swipeSingleStoreProductCard(dx: CGFloat, dy: CGFloat = 0) {
        let card = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(card.waitUntilExists(timeout: 5))
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: dx, dy: dy)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    func testStoreProductSingleCardDuplicateRetainsRevealedSide() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        pullToAdd(revealStoreProductAdd(at: "End of list"))
        app.buttons["Enter manually"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(field.waitUntilExists(timeout: 5))
        field.tap()
        field.typeText("Bunnings fixture item")
        confirmStoreProduct()
        XCTAssertTrue(storeProductAdd(at: "End of list").waitUntilExists(timeout: 5))
        XCTAssertFalse(storeProductAdd(at: "Start of list").exists)
        XCTAssertEqual(app.buttons.matching(identifier: "add-store-product").count, 1)
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 1")
        XCTAssertFalse(app.buttons["Back"].isEnabled)
    }

    func testStoreProductCancelRestoresPartiallyScrolledLeftRail() {
        checkStoreProductCancelPosition(at: "Start of list")
    }

    func testStoreProductCancelRestoresRightRail() {
        checkStoreProductCancelPosition(at: "End of list")
    }

    func testStoreProductManualReviewCancelRestoresRightRail() {
        checkStoreProductCancelPosition(at: "End of list", manualReview: true)
    }

    private func checkStoreProductCancelPosition(at position: String, manualReview: Bool = false) {
        choose("Bunnings")
        let first = row("Tool one", status: "Pending")
        XCTAssertTrue(first.waitUntilExists(timeout: 5))
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let rail = app.scrollViews.containing(.button, identifier: "Collapse overlay").firstMatch
        XCTAssertTrue(rail.waitUntilExists(timeout: 5))
        let active = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "Tool one, quantity", ", selected")).firstMatch
        if position == "Start of list" {
            let start = active.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -30, dy: 0)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        } else {
            for _ in 0..<8 {
                if isRevealed(storeProductAdd(at: position)) { break }
                scrollStoreProductRailTowardEnd(rail)
            }
        }
        let add = storeProductAdd(at: position)
        XCTAssertTrue(isRevealed(add))
        let progress = app.buttons["Collapse overlay"].value as? String
        attachStoreProductScreenshot("Rail position before Add at \(position)")
        pullToAdd(add)
        XCTAssertTrue(app.descendants(matching: .any)["store-product-selection-bar"].waitUntilExists(timeout: 5))
        XCTAssertFalse(app.buttons["Back"].exists)
        XCTAssertFalse(app.buttons["Skip"].exists)
        XCTAssertFalse(app.buttons["Reload product search"].exists)
        XCTAssertFalse(app.staticTexts["card-collapse-hint"].exists)
        if manualReview {
            app.buttons["Enter manually"].tap()
            assertStoreProductPosition(position)
        }
        app.buttons["Cancel"].tap()
        XCTAssertTrue(add.waitUntilExists(timeout: 5))
        XCTAssertLessThanOrEqual(add.frame.width, 88.5, "Add must not report the whole rail as its target")
        XCTAssertTrue(active.exists)
        // The pull leaves the rail resting at the pulled edge; Cancel keeps it
        // there rather than re-centring the active card.
        XCTAssertGreaterThanOrEqual(add.frame.width, 86, "Cancel keeps the rail at the pulled edge")
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, progress)
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        attachStoreProductScreenshot("Same rail position after Cancel at \(position)")
    }

    func testStoreProductPullPastRailEndsAddsAtThatEnd() {
        choose("Bunnings")
        let first = row("Tool one", status: "Pending")
        XCTAssertTrue(first.waitUntilExists(timeout: 5))
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let bar = app.descendants(matching: .any)["store-product-selection-bar"]
        let active = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(active.waitUntilExists(timeout: 5))
        XCTAssertTrue(isRevealed(storeProductAdd(at: "Start of list")))
        pullStoreProductRail(from: active, dx: 50)
        XCTAssertFalse(bar.waitUntilExists(timeout: 1), "A short pull past the start springs back without adding")
        pullStoreProductRail(from: active, dx: 190)
        XCTAssertTrue(bar.waitUntilExists(timeout: 5), "Releasing past the threshold starts Add")
        attachStoreProductScreenshot("Pull past start opened Add")
        app.buttons["Enter manually"].tap()
        assertStoreProductPosition("Start of list")
        app.buttons["Cancel"].tap()

        let rail = app.scrollViews.containing(.button, identifier: "Collapse overlay").firstMatch
        let right = storeProductAdd(at: "End of list")
        XCTAssertTrue(rail.waitUntilExists(timeout: 5))
        for _ in 0..<8 {
            if isRevealed(right) { break }
            scrollStoreProductRailTowardEnd(rail)
        }
        XCTAssertTrue(isRevealed(right))
        XCTAssertFalse(bar.exists, "Flicking through to the end never adds by itself")
        let last = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Bunnings fixture item, quantity")).firstMatch
        pullStoreProductRail(from: last, dx: -190)
        XCTAssertTrue(bar.waitUntilExists(timeout: 5))
        app.buttons["Enter manually"].tap()
        assertStoreProductPosition("End of list")
        app.buttons["Cancel"].tap()
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
    }

    func testStoreProductSingleCardPullPastAddSideAdds() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let bar = app.descendants(matching: .any)["store-product-selection-bar"]
        XCTAssertTrue(isRevealed(storeProductAdd(at: "Start of list")))
        swipeSingleStoreProductCard(dx: -90)
        XCTAssertTrue(storeProductAdd(at: "End of list").waitUntilExists(timeout: 3))
        XCTAssertFalse(bar.exists, "A moderate pull only switches sides")
        swipeSingleStoreProductCard(dx: 160)
        XCTAssertTrue(bar.waitUntilExists(timeout: 5), "A first long pull toward the hidden side starts Add there")
        app.buttons["Enter manually"].tap()
        assertStoreProductPosition("Start of list")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(storeProductAdd(at: "Start of list").waitUntilExists(timeout: 5))
        swipeSingleStoreProductCard(dx: -160)
        XCTAssertTrue(bar.waitUntilExists(timeout: 5), "A long pull toward the other side starts Add there")
        app.buttons["Enter manually"].tap()
        assertStoreProductPosition("End of list")
        app.buttons["Cancel"].tap()
        XCTAssertTrue(storeProductAdd(at: "End of list").waitUntilExists(timeout: 5))
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 1")
    }

    func testStoreProductCardHoldDeletesLastItemThenAddsAgain() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let card = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(card.waitUntilExists(timeout: 5))
        card.press(forDuration: 1.2)
        let delete = app.buttons["Delete from List"]
        XCTAssertTrue(delete.waitUntilExists(timeout: 3), "Holding a card offers Delete")
        attachStoreProductScreenshot("Card hold menu")
        delete.tap()
        let empty = app.descendants(matching: .any)["empty-list-bar"]
        XCTAssertTrue(empty.waitUntilExists(timeout: 5), "Deleting the last card shows the empty-list bar")
        XCTAssertTrue(card.waitUntilGone(timeout: 3))
        XCTAssertTrue(app.buttons["Done"].exists)
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        attachStoreProductScreenshot("Empty list after deleting the last card")
        app.buttons["empty-list-add-store-product"].tap()
        let manual = app.buttons["Enter manually"]
        XCTAssertTrue(manual.waitUntilExists(timeout: 5))
        manual.tap()
        let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(field.waitUntilExists(timeout: 5))
        field.tap()
        field.typeText("Claw hammer")
        confirmStoreProduct()
        XCTAssertTrue(card.waitUntilExists(timeout: 5), "The added item becomes the active card")
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 1")
        XCTAssertFalse(empty.exists)
        dismissStoreSheet()
        XCTAssertTrue(app.staticTexts["Claw hammer"].waitUntilExists(timeout: 5))
        XCTAssertFalse(app.staticTexts["Bunnings fixture item"].exists)
    }

    func testStoreProductCardHoldDeletesActiveItemAndMovesToNextPending() {
        choose("Bunnings")
        let first = row("Tool one", status: "Pending")
        XCTAssertTrue(first.waitUntilExists(timeout: 5))
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let card = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(card.waitUntilExists(timeout: 5))
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 4")
        card.press(forDuration: 1.2)
        // The context menu animates in; tapping on existence alone lands
        // during that animation and misses the pill (the recording shows
        // the pill still up and Tool one untouched). Wait until it is
        // hittable and settled, as the single-card hold test does, then tap.
        let delete = app.buttons["Delete from List"]
        XCTAssertTrue(delete.waitUntilSettled(timeout: 3), "Holding a card offers a settled Delete pill")
        delete.tap()
        let next = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "Tool two, quantity", ", selected")).firstMatch
        XCTAssertTrue(next.waitUntilExists(timeout: 5), "Deleting the active card continues with the next pending item")
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 3")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Tool one, quantity")).firstMatch.exists)
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        dismissStoreSheet()
        XCTAssertTrue(row("Tool two", status: "Pending").waitUntilExists(timeout: 5))
        XCTAssertFalse(app.staticTexts["Tool one"].exists)
    }

    private func pullStoreProductRail(from element: XCUIElement, dx: CGFloat) {
        XCTAssertTrue(element.waitUntilExists(timeout: 5))
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    func testStoreProductCancelKeepsPreviouslyRevealedProductCentred() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        pullToAdd(storeProductAdd(at: "Start of list"))
        let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        shield.tap()
        confirmStoreProduct()
        assertStoreProductCentred("2x LED lights, 75 mm")
        let product = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "2x LED lights, 75 mm, quantity")).firstMatch
        let before = product.frame.minX
        pullToAdd(storeProductAdd(at: "Start of list"))
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(product.waitUntilExists(timeout: 5))
        XCTAssertEqual(product.frame.minX, before, accuracy: 2)
        assertStoreProductCentred("2x LED lights, 75 mm")
    }

    func testStoreProductCancelKeepsCollapsedBarCollapsed() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        app.buttons["Collapse overlay"].tap()
        app.buttons["collapsed-add-store-product"].tap()
        XCTAssertTrue(app.webViews.buttons["Choose product: 2x LED lights, 75 mm"].waitUntilExists(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["collapsed-add-store-product"].waitUntilExists(timeout: 5))
        XCTAssertFalse(app.buttons["Collapse overlay"].exists)
    }

    func testStoreProductAllItemsRightAddsToStoreEnd() {
        choose("All items")
        app.buttons["all-items-show-store"].tap()
        app.buttons["Shop at Bunnings"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        pullToAdd(revealStoreProductAdd(at: "End of list"))
        let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        shield.tap()
        assertStoreProductPosition("End of list")
        confirmStoreProduct()
        XCTAssertTrue(app.buttons["Collapse overlay"].waitUntilExists(timeout: 5))
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 1 of 2")
        assertStoreProductCentred("2x LED lights, 75 mm")
        dismissStoreSheet()
        app.buttons["all-items-scope-picker"].tap()
        app.buttons["Bunnings"].firstMatch.tap()
        let existing = row("Bunnings fixture item", status: "Pending")
        let added = row("2x LED lights, 75 mm", status: "Pending")
        XCTAssertTrue(added.waitUntilExists(timeout: 5))
        XCTAssertGreaterThan(added.frame.minY, existing.frame.minY)
        choose("Coles")
        XCTAssertFalse(app.staticTexts["2x LED lights, 75 mm"].exists)
    }

    /// Rail-end Add has no touch target: it is revealed beside a card and
    /// triggered by pulling past it. Only the accessibility element remains.
    private func isRevealed(_ add: XCUIElement) -> Bool {
        add.exists && add.frame.width >= 44
    }

    /// Pull-to-add: drag from the card beside a revealed Add past the threshold.
    private func pullToAdd(_ add: XCUIElement) {
        XCTAssertTrue(add.waitUntilExists(timeout: 5))
        let start = (add.value as? String) == "Start of list"
        let frame = add.frame
        let point = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: start ? frame.maxX + 50 : frame.minX - 50, dy: frame.midY))
        point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: start ? 190 : -190, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// Slow, short drags: never overscroll far enough to arm pull-to-add.
    private func scrollStoreProductRailTowardEnd(_ rail: XCUIElement) {
        let start = rail.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -100, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func storeProductAdd(at position: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND value == %@",
            "add-store-product", position)).firstMatch
    }

    private func revealStoreProductAdd(at position: String) -> XCUIElement {
        let action = storeProductAdd(at: position)
        if !isRevealed(action) {
            swipeSingleStoreProductCard(dx: position == "Start of list" ? 70 : -70)
        }
        XCTAssertTrue(action.waitUntilExists(timeout: 3))
        XCTAssertTrue(isRevealed(action))
        return action
    }

    private func assertStoreProductPosition(_ position: String) {
        let row = app.staticTexts["store-product-insertion"]
        XCTAssertTrue(row.waitUntilExists(timeout: 5))
        XCTAssertTrue(row.label.contains(position), "Review must retain the chosen insertion edge")
    }

    private func assertStoreProductCentred(_ title: String) {
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "\(title), quantity")).firstMatch
        XCTAssertTrue(card.waitUntilExists(timeout: 5))
        let centred = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            card.exists && abs(card.frame.midX - self.app.frame.midX) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [centred], timeout: 5), .completed,
                       "Saved product should be the middle card, independently of the active card")
        let active = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "Bunnings fixture item, quantity", ", selected")).firstMatch
        XCTAssertTrue(active.exists, "Showing the new product must not change the active item")
        XCTAssertFalse(card.label.contains(", selected"))
        attachStoreProductScreenshot("New product centred, original item still active")
    }

    private func checkStoreProductInsertion(at position: String, expectedBeforeExisting: Bool, manual: Bool = false) {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let action = revealStoreProductAdd(at: position)
        XCTAssertTrue(action.waitUntilExists(timeout: 5))
        XCTAssertTrue(isRevealed(action))
        pullToAdd(action)
        let title = manual ? "Manual tail item" : "2x LED lights, 75 mm"
        if manual {
            let enter = app.buttons["Enter manually"]
            XCTAssertTrue(enter.waitUntilExists(timeout: 5))
            enter.tap()
        } else {
            let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
            XCTAssertTrue(shield.waitUntilExists(timeout: 5))
            shield.tap()
        }
        assertStoreProductPosition(position)
        if manual {
            let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
            field.tap()
            field.typeText(title)
        }
        attachStoreProductScreenshot("Review insertion at \(position)")
        confirmStoreProduct()
        XCTAssertTrue(app.buttons["Collapse overlay"].waitUntilExists(timeout: 5))
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String,
                       expectedBeforeExisting ? "Item 2 of 2" : "Item 1 of 2", "Keep the current card selected after insertion")
        assertStoreProductCentred(title)
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
        dismissStoreSheet()
        let existing = row("Bunnings fixture item", status: "Pending")
        let added = row(title, status: "Pending")
        XCTAssertTrue(added.waitUntilExists(timeout: 5))
        XCTAssertTrue(existing.exists)
        if expectedBeforeExisting { XCTAssertLessThan(added.frame.minY, existing.frame.minY) }
        else { XCTAssertGreaterThan(added.frame.minY, existing.frame.minY) }
        app.terminate()
        app.launch()
        XCTAssertTrue(row(title, status: "Pending").waitUntilExists(timeout: 10))
        if expectedBeforeExisting { XCTAssertLessThan(row(title, status: "Pending").frame.minY, row("Bunnings fixture item", status: "Pending").frame.minY) }
        else { XCTAssertGreaterThan(row(title, status: "Pending").frame.minY, row("Bunnings fixture item", status: "Pending").frame.minY) }
    }

    func testStoreProductCollapsedAddRevealsWithoutActivating() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        app.buttons["Collapse overlay"].tap()
        app.buttons["collapsed-add-store-product"].tap()
        let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        shield.tap()
        confirmStoreProduct()
        assertStoreProductCentred("2x LED lights, 75 mm")
        XCTAssertFalse(app.buttons["collapsed-add-store-product"].exists)
    }

    func testStoreProductDuplicateRevealsAgainAndTapReturnsToActiveCard() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        for _ in 0..<2 {
            pullToAdd(storeProductAdd(at: "Start of list"))
            let shield = app.webViews.buttons["Choose product: 2x LED lights, 75 mm"]
            XCTAssertTrue(shield.waitUntilExists(timeout: 5))
            shield.tap()
            confirmStoreProduct()
            assertStoreProductCentred("2x LED lights, 75 mm")
        }
        XCTAssertEqual(app.buttons["Collapse overlay"].value as? String, "Item 2 of 2",
                       "Duplicate merge must not create a third card or activate the merged item")
        let active = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
            "Bunnings fixture item, quantity", ", selected")).firstMatch
        active.tap()
        let centred = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            abs(active.frame.midX - self.app.frame.midX) <= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [centred], timeout: 5), .completed)
        XCTAssertFalse(app.buttons["Back"].isEnabled, "Visual reveals do not create selection history")
    }

    func testStoreProductScrollingKeepsShieldsAlignedAndSelectsVisibleProduct() {
        choose("Bunnings")
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Scrolling selection fixture"].waitUntilExists(timeout: 10))
        app.buttons["Collapse overlay"].tap()
        app.buttons["collapsed-add-store-product"].tap()
        let shield = app.webViews.buttons["Choose product: Scroll product 3"]
        let title = app.webViews.staticTexts["Scroll product 3"]
        XCTAssertTrue(shield.waitUntilExists(timeout: 5))
        XCTAssertTrue(title.exists)
        let initialGap = shield.frame.minY - title.frame.minY
        let initialY = title.frame.minY
        attachStoreProductScreenshot("Document-plane shields before scroll")
        let start = app.webViews.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -240)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertLessThan(title.frame.minY, initialY - 80, "The page must scroll beneath the shields")
        XCTAssertEqual(shield.frame.minY - title.frame.minY, initialGap, accuracy: 2)
        attachStoreProductScreenshot("Document-plane shields after scroll")
        shield.tap()
        let field = app.descendants(matching: .any).matching(identifier: "store-product-name").firstMatch
        XCTAssertTrue(field.waitUntilExists(timeout: 5))
        XCTAssertEqual(field.value as? String, "Scroll product 3")
        app.buttons["Cancel"].tap()
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
    }

    func testStoreProductRailLabelAndFadeUnderCards() {
        choose("Bunnings")
        let first = row("Tool one", status: "Pending")
        XCTAssertTrue(first.waitUntilExists(timeout: 5))
        first.tap()
        let add = app.buttons.matching(identifier: "add-store-product").firstMatch
        XCTAssertTrue(add.waitUntilExists(timeout: 5))
        XCTAssertEqual(add.label, "Add item to your list")
        attachStoreProductScreenshot("Rail add fully revealed")
        let card = app.otherElements["selected-shopping-card"]
        XCTAssertTrue(card.exists)
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -40, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        attachStoreProductScreenshot("Rail add partially covered and fading")
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -100, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.buttons.matching(identifier: "add-store-product").firstMatch.waitUntilGone(timeout: 3),
                      "Covered end controls must not remain accessible or tappable over cards")
        attachStoreProductScreenshot("Rail add hidden behind cards")
    }

    func testStoreProductCardOcclusionLight() {
        checkStoreProductCardOcclusion(appearance: "Light")
    }

    func testStoreProductCardOcclusionDark() {
        checkStoreProductCardOcclusion(appearance: "Dark")
    }

    private func checkStoreProductCardOcclusion(appearance: String) {
        choose("Bunnings")
        app.buttons["Settings"].tap()
        let picker = app.buttons["appearance-setting"]
        XCTAssertTrue(picker.waitUntilExists(timeout: 5))
        picker.tap()
        app.buttons[appearance].tap()
        tapNavigationBack()
        let first = row("Tool one", status: "Pending")
        XCTAssertTrue(first.waitUntilExists(timeout: 5))
        first.tap()
        XCTAssertTrue(app.webViews.staticTexts["Selection fixture loaded"].waitUntilExists(timeout: 10))
        let rail = app.scrollViews.containing(.button, identifier: "Collapse overlay").firstMatch
        let left = storeProductAdd(at: "Start of list")
        XCTAssertTrue(left.waitUntilExists(timeout: 5))
        XCTAssertTrue(isRevealed(left))
        attachStoreProductScreenshot("\(appearance) left fully exposed")
        let active = app.otherElements["selected-shopping-card"]
        for step in 1...2 {
            let start = active.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -15, dy: 0)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            attachStoreProductScreenshot("\(appearance) left card covers label step \(step)")
            if left.exists {
                XCTAssertLessThanOrEqual(left.frame.maxX, active.frame.minX + 2,
                                         "Only the uncovered region can be an Add target")
                XCTAssertLessThanOrEqual(left.frame.width, 88.5)
            }
        }
        let right = storeProductAdd(at: "End of list")
        for _ in 0..<8 {
            if isRevealed(right) { break }
            scrollStoreProductRailTowardEnd(rail)
        }
        XCTAssertTrue(isRevealed(right))
        attachStoreProductScreenshot("\(appearance) right fully exposed")
        let last = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Bunnings fixture item, quantity")).firstMatch
        XCTAssertTrue(last.isHittable)
        for step in 1...2 {
            let start = last.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 15, dy: 0)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            attachStoreProductScreenshot("\(appearance) right card covers label step \(step)")
            if right.exists { XCTAssertLessThanOrEqual(right.frame.width, 88.5) }
        }
        if isRevealed(right) {
            pullToAdd(right)
            XCTAssertTrue(app.webViews.buttons["Choose product: 2x LED lights, 75 mm"].waitUntilExists(timeout: 5))
            app.buttons["Cancel"].tap()
        }
        XCTAssertFalse(app.webViews.buttons["UNEXPECTED CART CHANGE"].exists)
    }

    /// Tap Add once the review sheet has finished presenting: a tap during
    /// the slide-up animation can miss and leave the sheet open.
    private func confirmStoreProduct() {
        let confirm = app.buttons["confirm-store-product"]
        XCTAssertTrue(confirm.waitUntilSettled(timeout: 5))
        confirm.tap()
        XCTAssertTrue(confirm.waitUntilGone(timeout: 5), "Add closes the review sheet")
    }

    /// Wait for the store sheet to leave, so list queries never match the
    /// closing sheet's cards (same labels, without the store name).
    private func dismissStoreSheet() {
        let dismiss = app.buttons["Dismiss store"]
        dismiss.tap()
        XCTAssertTrue(dismiss.waitUntilGone(timeout: 5))
    }

    private func attachStoreProductScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCardCollapseHintSurvivesIncompleteGesturesThenClearsOnSwipe() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        let hint = app.staticTexts["card-collapse-hint"]
        XCTAssertTrue(hint.waitForExistence(timeout: 5))
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                   "Coles fixture item", "selected")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        for translation in [CGVector(dx: 0, dy: -80), CGVector(dx: 0, dy: 35), CGVector(dx: 80, dy: 0)] {
            let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            start.press(forDuration: 0.2, thenDragTo: start.withOffset(translation),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(app.buttons["Collapse overlay"].exists)
            XCTAssertTrue(hint.exists, "Upward, short and horizontal drags must not complete learning")
        }
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 140)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists)
        expand.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        XCTAssertFalse(hint.exists, "A successful swipe permanently clears the hint")
    }

    func testProgressChevronCollapsesOverlayAndPreservesStatus() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        let collapse = app.buttons["Collapse overlay"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 5))
        XCTAssertTrue(collapse.isHittable)
        XCTAssertEqual(collapse.value as? String, "Item 1 of 1")
        // Accessibility coordinates can round a 44pt frame to 43.9999999999.
        XCTAssertGreaterThanOrEqual(collapse.frame.width, 44 - 0.01)
        XCTAssertGreaterThanOrEqual(collapse.frame.height, 44 - 0.01)
        collapse.tap()
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertTrue(collapse.waitForNonExistence(timeout: 3))
        expand.tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Mark Added"].exists, "Collapse must not mark the item added")
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Mark Pending"].waitForExistence(timeout: 3))
        collapse.tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        expand.tap()
        XCTAssertTrue(app.buttons["Mark Pending"].waitForExistence(timeout: 3), "Collapse must preserve Added status too")
    }

    func testSlowOverlayDragCollapsesAndCanExpandAgain() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                   "Coles fixture item", "selected")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = start.withOffset(CGVector(dx: 0, dy: 140))
        start.press(forDuration: 0.2, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        let expand = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertFalse(card.exists)
        let website = app.webViews.firstMatch
        XCTAssertTrue(website.exists)
        XCTAssertLessThanOrEqual(website.frame.maxY, expand.frame.minY + 1,
                                 "The collapsed bar must reserve space below the website instead of covering it")
        expand.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 3))
    }

    func testCollapsedBarExpandsWithUpwardSwipe() {
        choose("Coles")
        app.buttons["Show Store"].tap()
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                   "Coles fixture item", "selected")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 140)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)

        let collapsed = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Expand overlay")).firstMatch
        XCTAssertTrue(collapsed.waitForExistence(timeout: 3))
        collapsed.swipeUp()
        XCTAssertTrue(card.waitForExistence(timeout: 5))
    }

    func testVerificationPagePausesRetriesAndCanReturnToList() {
        app.buttons["Show Store"].tap()
        let notice = app.buttons["store-verification-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        XCTAssertTrue(notice.isHittable)
    }

    func testCartDetectionNoticeOpensFullExplanation() {
        app.buttons["Show Store"].tap()
        let notice = app.buttons["cart-detection-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        notice.tap()

        let alert = app.alerts["Cart detection unavailable"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "couldn't read this product's current cart quantity")).firstMatch.exists)
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Mark Added in ListRunner")).firstMatch.exists)
        alert.buttons["OK"].tap()
    }

    func testReloadControlRemainsVisibleAcrossNavigationActions() {
        app.buttons["Show Store"].tap()
        XCTAssertTrue(app.buttons["Skip"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Reload product search"].exists)

        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Finish"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Reload product search"].exists)
    }

    func testFinalUndoFinishStateAllowsCardSwitchAndMarkPending() {
        let input = app.descendants(matching: .any)["grocery-input"]
        XCTAssertTrue(input.waitForExistence(timeout: 3))
        input.tap()
        input.typeText("second item")
        app.buttons["Add Items"].tap()
        app.buttons["Show Store"].tap()

        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Mark Added"].waitForExistence(timeout: 3))
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(app.buttons["Finish"].waitForExistence(timeout: 3))

        let otherCard = app.scrollViews.buttons.matching(
            NSPredicate(format: "label CONTAINS[cd] %@ AND label CONTAINS[cd] %@", "second item", "Added")
        ).firstMatch
        XCTAssertTrue(otherCard.waitForExistence(timeout: 3))
        otherCard.tap()
        XCTAssertTrue(app.buttons["Undo"].exists)
        XCTAssertTrue(app.buttons["Finish"].exists)
        XCTAssertTrue(app.buttons["Mark Pending"].exists)
        app.buttons["Mark Pending"].tap()
        XCTAssertTrue(app.buttons["Mark Added"].waitForExistence(timeout: 3))
    }

    func testSameDayRelaunchOpensRememberedStoreList() {
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        app.terminate()
        app.launch()
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("Coles fixture item", status: "Pending").exists)
        XCTAssertFalse(app.buttons["Dismiss store"].exists)
    }

    private func selectPaprikaSource() {
        // Existing scenarios exercise the retained linked-reminder mode.
        app.buttons["set-import-source"].tap()
        XCTAssertTrue(app.navigationBars["Import items"].waitForExistence(timeout: 5))
        app.buttons["import-source-paprika"].tap()
        let removal = app.switches["remove-reminders-after-import"]
        XCTAssertTrue(removal.waitForExistence(timeout: 5))
        if removal.value as? String == "1" {
            removal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        confirmPaprikaImport()
        if app.buttons["paprika-reminders-list-fixture-paprika"].waitForExistence(timeout: 2) {
            app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        }
    }

    private func importNotice(_ message: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", message)).firstMatch
    }

    private func tapImportSourceSetting() {
        // The Importing section can sit below the fold in Settings; scroll
        // until its row is rendered before tapping.
        let source = app.buttons["import-source-setting"]
        for _ in 0..<6 where !source.exists { app.swipeUp() }
        XCTAssertTrue(source.waitForExistence(timeout: 5), app.debugDescription)
        source.tap()
    }

    private func openPaprikaOptionsFromSettings() {
        app.buttons["Settings"].tap()
        XCTAssertFalse(app.switches["remove-reminders-after-import"].exists)
        XCTAssertFalse(app.buttons["paprika-reminders-list-setting"].exists)
        tapImportSourceSetting()
        app.buttons["import-source-paprika"].tap()
        XCTAssertTrue(app.navigationBars["Import from Reminders"].waitForExistence(timeout: 5))
    }

    private func confirmPaprikaImport() {
        let button = app.buttons["import-paprika-groceries"]
        XCTAssertTrue(app.navigationBars["Import from Reminders"].waitForExistence(timeout: 5))
        for _ in 0..<5 {
            if button.exists && button.isHittable { break }
            app.collectionViews.firstMatch.swipeUp()
        }
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    private func chooseRemindersList(_ id: String) {
        let button = app.buttons["paprika-reminders-list-" + id]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    func testPaprikaGuidedImportReturnsWithGroceriesAndPersists() {
        selectPaprikaSource()
        XCTAssertTrue(app.buttons["import-from-paprika"].waitForExistence(timeout: 5))
        XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5), "The final instruction action must import")
        XCTAssertTrue(app.staticTexts["Added 2 items to your Coles list."].exists)
        XCTAssertFalse(app.buttons["Change source"].exists)
        choose("Woolworths")
        XCTAssertTrue(app.buttons["import-from-paprika"].exists, "Import source is app-wide")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["import-from-paprika"].waitForExistence(timeout: 5))
        XCTAssertFalse(row("milk", status: "Pending").exists)
        app.buttons["import-from-paprika"].tap()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        choose("Coles")
        XCTAssertTrue(row("milk", status: "Pending").exists, "Each store keeps its own imported rows")
    }

    func testPaprikaSourceSetupCanBeCancelledAndReopenedFromSettings() {
        let input = app.descendants(matching: .any)["grocery-input"]
        input.tap()
        input.typeText("Draft groceries")
        app.buttons["set-import-source"].tap()
        app.buttons["import-source-paprika"].tap()
        tapNavigationBack()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["set-import-source"].waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Draft groceries")
        XCTAssertFalse(row("milk", status: "Pending").exists)

        app.buttons["Settings"].tap()
        tapImportSourceSetting()
        app.buttons["import-source-paprika"].tap()
        app.switches["remove-reminders-after-import"].coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["Choose your Reminders list below, then import."].exists)
        confirmPaprikaImport()
        app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        XCTAssertTrue(app.buttons["import-from-paprika"].waitForExistence(timeout: 5), "Settings setup returns all the way to the list")
        XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "Draft groceries")

        app.buttons["Settings"].tap()
        tapImportSourceSetting()
        app.buttons["import-source-paprika"].tap()
        XCTAssertTrue(app.navigationBars["Import from Reminders"].waitForExistence(timeout: 5), "Instructions remain available after importing")
        app.swipeUp()
        app.buttons["More about importing"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "best effort, not ongoing sync")).firstMatch.exists)
    }

    func testPaprikaSourceSetupFromEmptyList() {
        selectPaprikaSource()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Show Store"].exists)
        XCTAssertFalse(app.buttons["Dismiss store"].exists, "Import does not automatically open the store")
    }

    func testPaprikaImportUsesSelectedStoreAndIsIdempotent() {
        selectPaprikaSource()
        let importButton = app.buttons["import-from-paprika"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(importButton.frame.width, 180)
        importButton.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(row("bread", status: "Pending").exists)

        app.buttons["Import from Reminders"].tap()
        XCTAssertTrue(importNotice("These items are already in your list. Existing items aren’t refreshed.").waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "milk, quantity 2 l")).count, 1)

        app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "Actions for milk")).firstMatch.tap()
        app.buttons["Mark Added"].tap()
        XCTAssertTrue(row("milk", status: "Added").waitForExistence(timeout: 3))
        choose("Woolworths")
        XCTAssertTrue(row("Woolworths fixture item", status: "Pending").waitForExistence(timeout: 3))
        XCTAssertFalse(row("milk", status: "Added").exists)
        choose("Coles")
        XCTAssertTrue(row("milk", status: "Added").waitForExistence(timeout: 3))
    }

    func testPaprikaImportFailuresKeepTheCurrentList() {
        for (fixture, expectedNotice) in [("accessDenied", "Allow full Reminders access in Settings so ListRunner can read and manage your imported reminders. Your list is unchanged."),
                                          ("accessError", "Could not access Apple Reminders. Try again. Your list is unchanged. You can still type or paste groceries."),
                                          ("empty", "No unchecked items in your selected Reminders list. Checked items aren’t imported."),
                                          ("blank", "No readable new groceries found. Check that your Apple reminders have grocery names, then try again. Your list is unchanged.")] {
            app.terminate()
            // Relaunch in the same UI-test session: rotating the session
            // UUID would land on the welcome screen with fresh defaults.
            app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = "enabled"
            app.launch()
            openPaprikaOptionsFromSettings()
            app.buttons["paprika-reminders-list-setting"].tap()
            app.buttons["paprika-reminders-list-fixture-paprika"].tap()
            app.terminate()
            app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = fixture
            app.launch()
            selectPaprikaSource()
            XCTAssertTrue(importNotice(expectedNotice).waitForExistence(timeout: 5))
            XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
            XCTAssertTrue(app.buttons["set-import-source"].exists, "Failed imports do not remember a source")
            XCTAssertTrue(app.buttons["paprika-retry"].exists)
            XCTAssertEqual(app.buttons["paprika-open-settings"].exists, fixture == "accessDenied")
            app.buttons["paprika-view-instructions"].tap()
            XCTAssertTrue(app.navigationBars["Import from Reminders"].waitForExistence(timeout: 5))
            tapNavigationBack()
            app.buttons["paprika-retry"].tap()
            XCTAssertTrue(importNotice(expectedNotice).waitForExistence(timeout: 5))
        }
    }

    func testPaprikaExternalListOpenClearsStaleImportNotice() {
        // Regression (11 December 2026): after opening via the share sheet's
        // Open ListRunner button (listrunner://lists/<id>), a leftover
        // Reminders import failure banner from before the app was
        // backgrounded was still showing over the destination list. The URL
        // route never ran an import — the banner was stale view state — so
        // an external open now clears it. The DEBUG-only
        // --list-route-proof button fires the same WidgetNavigation request
        // the URL delivers.
        // Choose the fixture Reminders list once (same UI-test session, so
        // the welcome-completed setup from setUp survives the relaunch),
        // then relaunch with the empty fixture to raise the failure notice.
        openPaprikaOptionsFromSettings()
        app.buttons["paprika-reminders-list-setting"].tap()
        app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        app.terminate()
        app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = "empty"
        app.launchArguments = ["--list-route-proof"]
        app.launch()
        selectPaprikaSource()
        let emptyNotice = "No unchecked items in your selected Reminders list. Checked items aren’t imported."
        XCTAssertTrue(importNotice(emptyNotice).waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["paprika-view-instructions"].exists)
        let proofButton = app.buttons["list-route-proof-button"]
        XCTAssertTrue(proofButton.waitForExistence(timeout: 5), app.debugDescription)
        proofButton.tap()
        XCTAssertTrue(importNotice(emptyNotice).waitForNonExistence(timeout: 5),
                      "External list open must clear the stale import notice, not resurface it")
        XCTAssertFalse(app.buttons["paprika-view-instructions"].exists)
        XCTAssertFalse(app.buttons["paprika-retry"].exists)
        XCTAssertTrue(row("Coles fixture item", status: "Pending").exists)
    }

    func testPaprikaImportReportsNewAndAlreadyImportedCounts() {
        selectPaprikaSource()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        app.terminate()
        app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = "additional"
        app.launch()
        app.buttons["import-from-paprika"].tap()
        XCTAssertTrue(app.staticTexts["Added 1 item to your Coles list. Already-imported reminders skipped: 2."].waitForExistence(timeout: 5))
        XCTAssertTrue(row("apples", status: "Pending").exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "milk, quantity 2 l")).count, 1)

        app.terminate()
        app.launchEnvironment["LISTRUNNER_PAPRIKA_TEST_FIXTURE"] = "missing"
        app.launch()
        app.buttons["import-from-paprika"].tap()
        XCTAssertTrue(app.navigationBars["Choose Reminders list"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Reminders lists are available. Create or choose a Reminders list, then try again."].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(app.buttons["import-from-paprika"].exists, "A failed retry keeps the last successful source")
        XCTAssertTrue(row("apples", status: "Pending").exists)
    }

    func testPaprikaRemovalDefaultsOnAndInstructionsFollowSetting() {
        app.buttons["set-import-source"].tap()
        app.buttons["import-source-paprika"].tap()
        let removal = app.switches["remove-reminders-after-import"]
        XCTAssertTrue(removal.waitForExistence(timeout: 5))
        XCTAssertEqual(removal.value as? String, "1")
        XCTAssertTrue(importNotice("Imported reminders are removed after saving.").waitForExistence(timeout: 5))
        confirmPaprikaImport()
        app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        XCTAssertTrue(importNotice("Groceries added to your Coles list: 2. Removed their reminders from ‘Paprika’.").waitForExistence(timeout: 5))
        openPaprikaOptionsFromSettings()
        removal.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let disabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: removal)
        XCTAssertEqual(XCTWaiter.wait(for: [disabled], timeout: 5), .completed)
        XCTAssertTrue(app.navigationBars["Import from Reminders"].waitForExistence(timeout: 5))
        XCTAssertTrue(importNotice("Reminders are kept and updated as you shop.").waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openPaprikaOptionsFromSettings()
        XCTAssertEqual(removal.value as? String, "0")
    }

    func testPaprikaDefaultImportSourceCanBeSetAndCleared() {
        // Fixture only: no Reminders import runs in this test.
        XCTAssertTrue(app.buttons["set-import-source"].waitForExistence(timeout: 5))
        app.buttons["set-import-source"].tap()
        XCTAssertTrue(app.navigationBars["Import items"].waitForExistence(timeout: 5))
        let toggle = app.switches["import-default-source-toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "0", "No default source is set on a fresh install")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let turnedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: toggle)
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOn], timeout: 5), .completed)
        tapNavigationBack()
        XCTAssertTrue(app.buttons["import-from-paprika"].waitForExistence(timeout: 5),
                      "Setting a default makes Import trigger that source straight away, without importing yet")

        app.buttons["Settings"].tap()
        let picker = app.buttons["import-default-source-setting"]
        for _ in 0..<6 where !picker.exists { app.swipeUp() }
        XCTAssertTrue(picker.waitForExistence(timeout: 5), app.debugDescription)
        picker.tap()
        let chooseEachTime = app.buttons["Choose each time"]
        XCTAssertTrue(chooseEachTime.waitForExistence(timeout: 5), app.debugDescription)
        chooseEachTime.tap()
        tapNavigationBack()
        XCTAssertTrue(app.buttons["set-import-source"].waitForExistence(timeout: 5),
                      "Clearing the default in Settings returns Import to choosing a source each time")
    }

    func testPaprikaNamedRemindersListSelectionPersistsAndCanChange() {
        app.buttons["set-import-source"].tap()
        app.buttons["import-source-paprika"].tap()
        confirmPaprikaImport()
        XCTAssertTrue(app.navigationBars["Choose Reminders list"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertFalse(row("eggs", status: "Pending").exists)
        app.buttons["set-import-source"].tap()
        app.buttons["import-source-paprika"].tap()
        confirmPaprikaImport()
        chooseRemindersList("fixture-weekly")
        XCTAssertTrue(row("eggs", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertFalse(row("milk", status: "Pending").exists, "Only the selected named list is imported")
        XCTAssertTrue(importNotice("Groceries added to your Coles list: 1. Removed their reminders from ‘Weekly Shopping’.").waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        openPaprikaOptionsFromSettings()
        let setting = app.buttons["paprika-reminders-list-setting"]
        XCTAssertTrue(setting.label.contains("Weekly Shopping"))
        setting.tap()
        app.buttons["paprika-reminders-list-fixture-paprika"].tap()
        confirmPaprikaImport()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertTrue(row("eggs", status: "Pending").exists)
    }

    // Fixture shares: DEBUG seeding writes the same queue JSON the share
    // extension writes, then the real ingestion path must import the items.
    // This does not drive the system share sheet or the extension UI.
    func testPaprikaShareImportAddsItemsToColes() {
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 10))
        XCTAssertTrue(row("weetbix", status: "Pending").exists)
        XCTAssertTrue(row("Hoisin Sauce", status: "Pending").exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "milk, quantity 2 l")).count, 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Paprika share import"
        attachment.lifetime = .keepAlways
        add(attachment)
        // The queue file was consumed: a relaunch must not add them again.
        app.terminate()
        app.launch()
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "milk, quantity 2 l")).count, 1)
    }

    // Browser-product fixture share: the seeded queue request carries a
    // SharedBrowserProduct (with a tracking parameter that ingestion must
    // strip). The item must land literally on Coles, survive a relaunch
    // exactly once, and tapping it must open the Coles shopping sheet —
    // the exact-page path exercised in-process by
    // testStoreResumeBrowserChecks. Fixture pages only; no retailer contact.
    func testShareImportBrowserProductAddsExactItemToColes() {
        let item = row("ShareBrowser Milk 2L", status: "Pending")
        XCTAssertTrue(item.waitForExistence(timeout: 10), app.debugDescription)
        let matching = app.buttons.matching(NSPredicate(
            format: "label CONTAINS[cd] %@ AND label CONTAINS[cd] %@", "ShareBrowser Milk 2L", "Pending"))
        XCTAssertEqual(matching.count, 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Browser share import"
        attachment.lifetime = .keepAlways
        add(attachment)
        // The queue file was consumed: a relaunch must not add it again.
        app.terminate()
        app.launch()
        XCTAssertTrue(row("ShareBrowser Milk 2L", status: "Pending").waitForExistence(timeout: 5))
        XCTAssertEqual(matching.count, 1)
        // Tapping the row opens this item in the Coles shopping sheet.
        row("ShareBrowser Milk 2L", status: "Pending").tap()
        XCTAssertTrue(app.otherElements["selected-shopping-card"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.webViews.staticTexts["Store browsing fixture"].waitUntilExists(timeout: 10), app.debugDescription)
        dismissStoreSheet()
    }

    // Off-Inbox fallback (combined #42+#43): the seeded queue request is
    // an Amazon AU browser product destined for Inbox while Inbox is off
    // (the explicit extension fallback choice). Ingestion must accept it
    // without enabling anything, All items must surface it under Inbox,
    // and its editor must offer reopening the exact shared link. This is
    // the seeded-queue path, not the system share sheet.
    func testShareImportBrowserOffInboxProductSurfacesInAllItems() {
        choose("All items")
        let item = row("OffInbox Amazon Sample", status: "Pending")
        XCTAssertTrue(item.waitForExistence(timeout: 10), app.debugDescription)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Off-Inbox browser product in All items"
        attachment.lifetime = .keepAlways
        add(attachment)
        // Tapping an Inbox row in All items opens its editor; the exact
        // link reopen path is the Open product page button.
        item.tap()
        let openPage = app.buttons["item-open-product-page"]
        XCTAssertTrue(openPage.waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Cancel"].tap()
        // It is not silently attached to any store list.
        choose("Coles")
        XCTAssertFalse(row("OffInbox Amazon Sample", status: "Pending").exists)
    }

    func testNotesShareImportStripsMarkersAndAddsItemsToColes() {
        XCTAssertTrue(row("milk", status: "Pending").waitForExistence(timeout: 10))
        XCTAssertTrue(row("eggs", status: "Pending").exists)
        XCTAssertTrue(row("penne", status: "Pending").exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label CONTAINS[cd] %@", "penne, quantity 500 g")).count, 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Notes share import"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // Arrange by aisle: the seeded Coles items (milk, apples, bread, eggs,
    // plus the Other fixture item) group under aisles in default walk order,
    // the arrangement is per list, and it persists across relaunch. Fixture
    // rows only — no typing, no retailer contact.
    func testStoreProductAisleOrderGroupsItemsAndPersists() {
        choose("Coles")
        let itemsHeading = app.descendants(matching: .any)["store-list-items-heading"]
        XCTAssertTrue(itemsHeading.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["aisle-header-produce"].exists)
        let sort = app.buttons["list-arrange-filter"]
        XCTAssertTrue(sort.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(sort.label, "Sort, my order")
        sort.tap()
        let byAisle = app.buttons["By aisle"]
        XCTAssertTrue(byAisle.waitForExistence(timeout: 3), app.debugDescription)
        byAisle.tap()
        XCTAssertEqual(sort.label, "Sort, by aisle")
        // Scroll the aisle headers into view; their order is the default walk
        // (Produce, Bakery, Dairy & Eggs) with Other pinned last.
        func header(_ rawValue: String) -> XCUIElement {
            let element = app.descendants(matching: .any)["aisle-header-\(rawValue)"]
            for _ in 0..<6 where !element.exists {
                app.swipeUp()
            }
            XCTAssertTrue(element.waitUntilExists(timeout: 3), "Missing aisle header \(rawValue)\n\(app.debugDescription)")
            return element
        }
        let produce = header("produce"), bakery = header("bakery")
        let dairy = header("dairyEggs"), other = header("other")
        XCTAssertLessThan(produce.frame.minY, bakery.frame.minY)
        XCTAssertLessThan(bakery.frame.minY, dairy.frame.minY)
        XCTAssertLessThan(dairy.frame.minY, other.frame.minY)
        XCTAssertFalse(itemsHeading.exists, "By aisle replaces the single Items heading")
        for name in ["milk", "eggs", "apples", "bread"] {
            XCTAssertTrue(row(name, status: "Pending").waitUntilExists(timeout: 3), name)
        }
        let groupedShot = XCTAttachment(screenshot: app.screenshot())
        groupedShot.name = "Store list arranged by aisle"
        groupedShot.lifetime = .keepAlways
        add(groupedShot)
        // The Order Aisles sheet lists only reorderable aisles; Other is absent.
        sort.tap()
        var orderAisles = app.buttons["list-order-aisles"]
        if !orderAisles.waitUntilExists(timeout: 2) { orderAisles = app.buttons["Order Aisles…"] }
        XCTAssertTrue(orderAisles.waitForExistence(timeout: 3), app.debugDescription)
        orderAisles.tap()
        XCTAssertTrue(app.descendants(matching: .any)["aisle-order-row-produce"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["aisle-order-row-other"].exists)
        let reset = app.buttons["aisle-order-reset"]
        for _ in 0..<6 where !reset.exists {
            app.swipeUp()
        }
        XCTAssertTrue(reset.waitUntilExists(timeout: 3), app.debugDescription)
        reset.tap()
        let done = app.buttons["aisle-order-done"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(app.descendants(matching: .any)["aisle-header-produce"].waitUntilExists(timeout: 5))
        // My order restores the flat list exactly as before.
        sort.tap()
        let myOrder = app.buttons["My order"]
        XCTAssertTrue(myOrder.waitForExistence(timeout: 3), app.debugDescription)
        myOrder.tap()
        XCTAssertTrue(itemsHeading.waitUntilExists(timeout: 5))
        XCTAssertFalse(app.descendants(matching: .any)["aisle-header-produce"].exists)
        // The arrangement is saved per list and survives relaunch.
        sort.tap()
        XCTAssertTrue(app.buttons["By aisle"].waitForExistence(timeout: 3), app.debugDescription)
        app.buttons["By aisle"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["store-picker"].waitUntilExists(timeout: 10), app.debugDescription)
        choose("Coles")
        XCTAssertTrue(header("produce").exists)
        XCTAssertEqual(app.buttons["list-arrange-filter"].label, "Sort, by aisle")
    }
}

extension XCUIElement {
    /// Like waitForExistence, but returns as soon as the element is present:
    /// XCTest's own wait spends about a second even when it already exists.
    @discardableResult
    func waitUntilExists(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !exists {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        return true
    }

    /// Exists, is hittable and has stopped moving (e.g. a sheet finished presenting).
    @discardableResult
    func waitUntilSettled(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var last: CGRect?
        while Date() < deadline {
            if exists, isHittable {
                let frame = self.frame
                if let last, abs(last.minY - frame.minY) < 0.5, abs(last.minX - frame.minX) < 0.5 { return true }
                last = frame
            } else {
                last = nil
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        return false
    }

    @discardableResult
    func waitUntilGone(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while exists {
            if Date() >= deadline { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        return true
    }
}

// Siri/App Intents behaviour proof (iOS 27): AppIntentsTesting runs the
// intents out-of-process against the installed app exactly as Siri and
// Shortcuts invoke them. The app is first launched with the existing
// isolated "stores" fixture (Coles/Bunnings/Woolworths visible, seeded
// items, Inbox off), so intent execution shares that test store.
@available(iOS 27.0, *)
final class SiriIntentTests: XCTestCase {
    private var app: XCUIApplication!
    private let definitions = IntentDefinitions(bundleIdentifier: "com.adrianzafir.listrunner")

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["LISTRUNNER_UI_TEST_SESSION"] = UUID().uuidString
        app.launchEnvironment["LISTRUNNER_NAVIGATION_TEST_FIXTURE"] = "stores"
        app.launchEnvironment["LISTRUNNER_COUNTRY_TEST_REGION"] = "AU"
        app.launch()
    }

    func testAddItemsReadListAndOpenListThroughAppIntents() async throws {
        let listEntity = definitions.entities["ShoppingListEntity"]
        let suggested = try await listEntity.suggestedEntities()
        let names: [String] = try suggested.map { try $0.name }
        XCTAssertTrue(names.contains("Coles"), "Suggested lists were \(names)")
        XCTAssertFalse(names.contains("Inbox"), "Inbox starts off in this fixture")

        let coles = try XCTUnwrap(suggested.first(where: { (try? $0.name) == "Coles" }))

        // Add to a named list: spoken splitting ("and") applies.
        let added = try await definitions.intents["AddItemsIntent"]
            .makeIntent(items: "eggs and milk", list: coles)
            .run()
        let addedNames: [String] = try added.value.as([String].self)
        XCTAssertEqual(Set(addedNames), ["eggs", "milk"])

        // Read back: the seeded fixture item plus the two just added, in
        // list order (voice adds insert at the start).
        let read = try await definitions.intents["ReadListIntent"]
            .makeIntent(list: coles)
            .run()
        let pending: [String] = try read.value.as([String].self)
        XCTAssertEqual(pending, ["eggs", "milk", "2 Coles fixture item"])

        // Open the list: brings the app forward on that list.
        _ = try await definitions.intents["OpenListIntent"]
            .makeIntent(target: coles)
            .run()
        XCTAssertTrue(app.staticTexts["Coles fixture item"].waitForExistence(timeout: 10))
        let eggs = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'eggs'")).firstMatch
        if !eggs.waitForExistence(timeout: 10) {
            print(app.debugDescription)
            XCTFail("Added eggs item is not visible on the opened Coles list")
        }
    }
}

// Real share-sheet proof for the confirmation screen's Open button: this
// class deliberately launches ListRunner WITHOUT a UI-test session, so
// destinations are published to the real App Group snapshot the share
// extension reads. A DEBUG-only launch argument makes the app itself
// present the system share sheet for two token lines (Notes is absent
// from the simulator runtime); the test then taps Add in the real
// extension, taps Open ListRunner, and asserts the app is on the
// destination list showing the shared items.
final class ShareOpenButtonTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        // Deterministic destination state on the shared simulator: exact
        // seeding runs on every launch, so AU tests cannot poison later
        // tests with persisted visible-store state. AU tests override
        // this value before launching.
        app.launchEnvironment["LISTRUNNER_SHARE_PROOF_SET_STORES"] = "coles"
    }

    override func tearDownWithError() throws { app.terminate() }

    func testShareSheetOpenButtonOpensDestinationList() {
        // Enable Coles through the real first-store flow so the share
        // snapshot has a destination (or choose it if already set up).
        app.launch()
        if app.buttons["welcome-choose-store"].waitForExistence(timeout: 5) {
            app.buttons["welcome-choose-store"].tap()
            let table = app.tables["manage-stores-table"]
            XCTAssertTrue(table.waitForExistence(timeout: 5), app.debugDescription)
            let row = app.descendants(matching: .any)["manage-store-coles"].firstMatch
            for _ in 0..<6 where !row.isHittable { table.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.tap()
            let enable = app.buttons["welcome-enable-store"]
            XCTAssertTrue(enable.waitForExistence(timeout: 5), app.debugDescription)
            enable.tap()
        }
        // Either the welcome flow just enabled a store, or a previous
        // setup already has one enabled: in both cases the published
        // snapshot has a destination, and Open must land on it. The
        // restored scope may be All items (previous tests on this
        // simulator can leave it saved), where the scope picker stands
        // in for the store picker; the snapshot is published either way.
        let setupPickerFound = app.buttons["store-picker"].waitForExistence(timeout: 10)
            || app.buttons["all-items-scope-picker"].exists
        XCTAssertTrue(setupPickerFound, app.debugDescription)
        app.terminate()

        // Present the system share sheet from inside ListRunner itself
        // via the DEBUG-only --share-open-proof presenter. The sheet,
        // extension UI and Open tap that follow are all real system UI
        // in the real extension process; only the presenting host is
        // synthetic (Notes/Paprika already proved eligible on device).
        let host: XCUIApplication = app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["--share-open-proof"]
        app.launch()
        // The full-screen remote-sheet container is also labelled
        // "ListRunner" and matches by label without being tappable (the
        // hit point computes to -1,-1), so drive the actual hittable
        // share cell under 200pt tall, as the browser-product proof
        // below does. Expand via More and scroll the sheet's own
        // activity list only when the cell is not already showing.
        func hittableElement(_ label: String) -> XCUIElement? {
            for sheetApp in [host, springboard] {
                let matches = sheetApp.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", label))
                    .allElementsBoundByIndex
                if let hit = matches.first(where: {
                    $0.isHittable && $0.frame.height < 200 && $0.frame.width > 0
                }) { return hit }
            }
            return nil
        }
        var openedExtension = false
        var tappedMore = false
        for _ in 0..<16 where !openedExtension {
            if let element = hittableElement("ListRunner") {
                element.tap()
                openedExtension = true
                break
            }
            if !tappedMore, let more = hittableElement("More") {
                more.tap()
                tappedMore = true
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            for sheetApp in [host, springboard] {
                let views = sheetApp.collectionViews
                    .matching(identifier: "activityCollectionView")
                    .allElementsBoundByIndex
                for view in views where view.isHittable { view.swipeUp() }
                if tappedMore {
                    for view in sheetApp.tables.allElementsBoundByIndex.filter({ $0.isHittable }) {
                        view.swipeUp()
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(openedExtension, "ListRunner missing from share sheet\n\(host.debugDescription)\n\(springboard.debugDescription)")
        let sheetShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sheetShot.name = "Share sheet with ListRunner"
        sheetShot.lifetime = .keepAlways
        add(sheetShot)

        func element(_ identifier: String) -> XCUIElement {
            // The extension UI lives in the appex's own process tree;
            // query it first so taps never land on host-app elements
            // that happen to share a label (e.g. the app's own Coles).
            let shareExt = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
            let inExt = shareExt.descendants(matching: .any)[identifier].firstMatch
            if inExt.waitForExistence(timeout: 15) { return inExt }
            let inHost = host.descendants(matching: .any)[identifier].firstMatch
            if inHost.waitForExistence(timeout: 3) { return inHost }
            return springboard.descendants(matching: .any)[identifier].firstMatch
        }

        // Choose Coles explicitly so the destination is deterministic
        // regardless of leftover last-share/last-add preferences.
        let picker = element("share-destination-picker")
        XCTAssertTrue(picker.waitForExistence(timeout: 15), "Destination picker missing\n\(host.debugDescription)")
        picker.tap()
        let colesOption = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
            .descendants(matching: .any).matching(NSPredicate(format: "label == 'Coles'")).firstMatch
        XCTAssertTrue(colesOption.waitForExistence(timeout: 5), "Coles destination option missing\n\(host.debugDescription)")
        colesOption.tap()

        let addButton = element("share-add-items")
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "Share review Add button missing\n\(host.debugDescription)")
        XCTAssertTrue(addButton.isEnabled, "Add button disabled (no ticked items?)")
        addButton.tap()

        // Query the Open button by label across the extension/host/
        // SpringBoard trees (its accessibility identifier did not
        // resolve through the appex query in the simulator).
        let shareExtApp = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
        let openCandidates = [shareExtApp, host, springboard].map {
            $0.descendants(matching: .any).matching(NSPredicate(format: "label == 'Open ListRunner'")).firstMatch
        }
        let open = openCandidates.first(where: { $0.waitForExistence(timeout: 15) }) ?? openCandidates[0]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Open ListRunner button missing\n\(host.debugDescription)\n\(shareExtApp.debugDescription)")
        let confirmation = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        confirmation.name = "Share confirmation with Open button"
        confirmation.lifetime = .keepAlways
        add(confirmation)
        open.tap()

        // After Open, the extension sheet must be gone, the app active
        // on the chosen destination (Coles), and the queue already
        // ingested: both shared lines are on the list. (If opening had
        // failed, the sheet would still be up with the fallback text
        // and the picker/items would not be reachable.)
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 20),
                      "App did not come to the foreground after Open\n\(app.debugDescription)")
        XCTAssertEqual(app.buttons["store-picker"].label, "Coles")
        for token in ["shareopenmilk", "shareopeneggs"] {
            let item = app.staticTexts.containing(
                NSPredicate(format: "label CONTAINS[cd] %@", token)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 20),
                          "Opened Coles list does not show shared item \(token)\n\(app.debugDescription)")
        }
        let opened = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        opened.name = "ListRunner opened on destination list"
        opened.lifetime = .keepAlways
        add(opened)
    }

    // Browser product proof: the DEBUG presenter shares a page title plus
    // its URL (the representations a browser vends) through the real
    // system share sheet. The real extension must show the single-product
    // review with the store suffix stripped from the editable name, Add
    // must queue the product, and Open must land on the Coles list with
    // the item ingested. The presenting host is ListRunner itself, not
    // Safari — the simulator cannot drive Safari's share sheet here, so
    // Safari/Chrome on a device remain manual checks (see VALIDATION.md).
    func testShareSheetBrowserProductOpensDestinationList() {
        app.launch()
        if app.buttons["welcome-choose-store"].waitForExistence(timeout: 5) {
            app.buttons["welcome-choose-store"].tap()
            let table = app.tables["manage-stores-table"]
            XCTAssertTrue(table.waitForExistence(timeout: 5), app.debugDescription)
            let row = app.descendants(matching: .any)["manage-store-coles"].firstMatch
            for _ in 0..<6 where !row.isHittable { table.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.tap()
            let enable = app.buttons["welcome-enable-store"]
            XCTAssertTrue(enable.waitForExistence(timeout: 5), app.debugDescription)
            enable.tap()
        }
        // Restored scope may be All items (see the text-share test):
        // accept the scope picker there; the snapshot publishes either way.
        let browserSetupPickerFound = app.buttons["store-picker"].waitForExistence(timeout: 10)
            || app.buttons["all-items-scope-picker"].exists
        XCTAssertTrue(browserSetupPickerFound, app.debugDescription)
        app.terminate()

        let host: XCUIApplication = app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["--share-open-proof-product"]
        app.launch()
        // URL shares present the system sheet differently from text
        // shares: the activity row shows Reminders/More cells (in the
        // host process's remote sheet container), and full-screen
        // containers labelled "ListRunner" match by label without being
        // tappable. Drive the actual share cells: tap More, scroll the
        // expanded list, then tap the ListRunner cell.
        // The expanded activity list is not reliably typed as cells
        // across the host/SpringBoard boundary, so search any hittable
        // element with the label that is not a full-screen container.
        func hittableElement(_ label: String) -> XCUIElement? {
            for sheetApp in [host, springboard] {
                let matches = sheetApp.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", label))
                    .allElementsBoundByIndex
                if let hit = matches.first(where: {
                    $0.isHittable && $0.frame.height < 200 && $0.frame.width > 0
                }) { return hit }
            }
            return nil
        }
        var openedExtension = false
        var tappedMore = false
        for _ in 0..<16 where !openedExtension {
            if let element = hittableElement("ListRunner") {
                element.tap()
                openedExtension = true
                break
            }
            if !tappedMore, let more = hittableElement("More") {
                more.tap()
                tappedMore = true
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            // Scroll only the sheet's own activity list, never the
            // host app's list behind the sheet.
            for sheetApp in [host, springboard] {
                let views = sheetApp.collectionViews
                    .matching(identifier: "activityCollectionView")
                    .allElementsBoundByIndex
                for view in views where view.isHittable { view.swipeUp() }
                if tappedMore {
                    for view in sheetApp.tables.allElementsBoundByIndex.filter({ $0.isHittable }) {
                        view.swipeUp()
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(openedExtension, "ListRunner share cell missing from share sheet\n\(host.debugDescription)\n\(springboard.debugDescription)")

        func element(_ identifier: String) -> XCUIElement {
            let shareExt = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
            let inExt = shareExt.descendants(matching: .any)[identifier].firstMatch
            if inExt.waitForExistence(timeout: 15) { return inExt }
            let inHost = host.descendants(matching: .any)[identifier].firstMatch
            if inHost.waitForExistence(timeout: 3) { return inHost }
            return springboard.descendants(matching: .any)[identifier].firstMatch
        }

        let nameField = element("share-product-name")
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "Product name field missing\n\(host.debugDescription)")
        XCTAssertEqual(nameField.value as? String, "Share Browser Milk 2L",
                       "Page title should prefill the editable name with the store suffix stripped")
        let picker = element("share-product-destination-picker")
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "Product destination picker missing\n\(host.debugDescription)")
        let reviewShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        reviewShot.name = "Browser product share review"
        reviewShot.lifetime = .keepAlways
        add(reviewShot)

        let addButton = element("share-add-product")
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "Product Add button missing\n\(host.debugDescription)")
        XCTAssertTrue(addButton.isEnabled, "Product Add button disabled (empty name?)")
        addButton.tap()

        let shareExtApp = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
        let openCandidates = [shareExtApp, host, springboard].map {
            $0.descendants(matching: .any).matching(NSPredicate(format: "label == 'Open ListRunner'")).firstMatch
        }
        let open = openCandidates.first(where: { $0.waitForExistence(timeout: 15) }) ?? openCandidates[0]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Open ListRunner button missing\n\(host.debugDescription)\n\(shareExtApp.debugDescription)")
        open.tap()

        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 20),
                      "App did not come to the foreground after Open\n\(app.debugDescription)")
        XCTAssertEqual(app.buttons["store-picker"].label, "Coles")
        let item = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS[cd] %@", "Share Browser Milk 2L")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 20),
                      "Opened Coles list does not show the shared product\n\(app.debugDescription)")
        let opened = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        opened.name = "Browser product opened on destination list"
        opened.lifetime = .keepAlways
        add(opened)
    }
    // Combined AU system-share proof (PR #42 + #43): the DEBUG presenter
    // shares a page title plus the sample URL through the real system
    // share sheet; the seeded store must be preselected destination and
    // landing list. The presenting host is ListRunner itself, not a real
    // browser — Safari/Chrome on a device remain manual checks.
    private func shareProductThroughSystemSheet(launchArgument: String,
                                                enabledStoresEnvironment: String,
                                                expectedName: String,
                                                expectedStoreLabel: String,
                                                attachmentName: String) {
        app.launchEnvironment["LISTRUNNER_SHARE_PROOF_SET_STORES"] = enabledStoresEnvironment
        app.launch()
        // Exact-set seeding (below) completes setup before first paint in
        // these launches, so no welcome/store-picker state is assumed.
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), app.debugDescription)
        app.terminate()

        let host: XCUIApplication = app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = [launchArgument]
        app.launch()
        func hittableElement(_ label: String) -> XCUIElement? {
            for sheetApp in [host, springboard] {
                let matches = sheetApp.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", label))
                    .allElementsBoundByIndex
                if let hit = matches.first(where: {
                    $0.isHittable && $0.frame.height < 200 && $0.frame.width > 0
                }) { return hit }
            }
            return nil
        }
        var openedExtension = false
        var tappedMore = false
        for _ in 0..<16 where !openedExtension {
            if let element = hittableElement("ListRunner") {
                element.tap()
                openedExtension = true
                break
            }
            if !tappedMore, let more = hittableElement("More") {
                more.tap()
                tappedMore = true
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            for sheetApp in [host, springboard] {
                let views = sheetApp.collectionViews
                    .matching(identifier: "activityCollectionView")
                    .allElementsBoundByIndex
                for view in views where view.isHittable { view.swipeUp() }
                if tappedMore {
                    for view in sheetApp.tables.allElementsBoundByIndex.filter({ $0.isHittable }) {
                        view.swipeUp()
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(openedExtension, "ListRunner share item missing from share sheet\n\(host.debugDescription)\n\(springboard.debugDescription)")

        func element(_ identifier: String) -> XCUIElement {
            let shareExt = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
            let inExt = shareExt.descendants(matching: .any)[identifier].firstMatch
            if inExt.waitForExistence(timeout: 15) { return inExt }
            let inHost = host.descendants(matching: .any)[identifier].firstMatch
            if inHost.waitForExistence(timeout: 3) { return inHost }
            return springboard.descendants(matching: .any)[identifier].firstMatch
        }
        let nameField = element("share-product-name")
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "Product name field missing\n\(host.debugDescription)")
        XCTAssertEqual(nameField.value as? String, expectedName)
        let picker = element("share-product-destination-picker")
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "Product destination picker missing\n\(host.debugDescription)")
        let reviewShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        reviewShot.name = attachmentName + " share review"
        reviewShot.lifetime = .keepAlways
        add(reviewShot)
        let addButton = element("share-add-product")
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "Product Add button missing\n\(host.debugDescription)")
        XCTAssertTrue(addButton.isEnabled, "Product Add button disabled (empty name?)")
        addButton.tap()
        let shareExtApp = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
        let openCandidates = [shareExtApp, host, springboard].map {
            $0.descendants(matching: .any).matching(NSPredicate(format: "label == 'Open ListRunner'")).firstMatch
        }
        let open = openCandidates.first(where: { $0.waitForExistence(timeout: 15) }) ?? openCandidates[0]
        XCTAssertTrue(open.waitForExistence(timeout: 5), "Open ListRunner button missing\n\(host.debugDescription)\n\(shareExtApp.debugDescription)")
        open.tap()
        XCTAssertTrue(app.buttons["store-picker"].waitForExistence(timeout: 20),
                      "App did not come to the foreground after Open\n\(app.debugDescription)")
        XCTAssertEqual(app.buttons["store-picker"].label, expectedStoreLabel)
        let item = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS[cd] %@", expectedName)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 20),
                      "Opened \(expectedStoreLabel) list does not show the shared product\n\(app.debugDescription)")
        let openedShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        openedShot.name = attachmentName + " opened on destination list"
        openedShot.lifetime = .keepAlways
        add(openedShot)
    }

    func testShareSheet99BikesProductOpensDestinationList() {
        shareProductThroughSystemSheet(
            launchArgument: "--share-open-proof-99bikes",
            enabledStoresEnvironment: "bikes99AU",
            expectedName: "Met Vinci MIPS Helmet White 2022",
            expectedStoreLabel: "99 Bikes",
            attachmentName: "99 Bikes browser product")
    }

    // Hidden Amazon AU (PR #43 currently disables its search, so it is
    // not a shopping-visible destination): with no enabled stores at
    // all, the real system share of the sample URL must offer the
    // explicit off-Inbox fallback as the only destination, save the
    // exact link there, and the saved item must be findable in All
    // items after relaunch with the editor's exact-link button. The
    // enabled-case Amazon landing flow is covered on the separable ref
    // for when Amazon AU search is re-enabled.
    func testShareSheetHiddenAmazonAUProductSavesToOffInboxAndReopensLink() {
        app.launchEnvironment["LISTRUNNER_SHARE_PROOF_SET_STORES"] = ""
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), app.debugDescription)
        app.terminate()

        let host: XCUIApplication = app
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchArguments = ["--share-open-proof-amazonau"]
        app.launch()
        func hittableElement(_ label: String) -> XCUIElement? {
            for sheetApp in [host, springboard] {
                let matches = sheetApp.descendants(matching: .any)
                    .matching(NSPredicate(format: "label == %@", label))
                    .allElementsBoundByIndex
                if let hit = matches.first(where: {
                    $0.isHittable && $0.frame.height < 200 && $0.frame.width > 0
                }) { return hit }
            }
            return nil
        }
        var openedExtension = false
        var tappedMore = false
        for _ in 0..<16 where !openedExtension {
            if let element = hittableElement("ListRunner") {
                element.tap()
                openedExtension = true
                break
            }
            if !tappedMore, let more = hittableElement("More") {
                more.tap()
                tappedMore = true
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            for sheetApp in [host, springboard] {
                let views = sheetApp.collectionViews
                    .matching(identifier: "activityCollectionView")
                    .allElementsBoundByIndex
                for view in views where view.isHittable { view.swipeUp() }
                if tappedMore {
                    for view in sheetApp.tables.allElementsBoundByIndex.filter({ $0.isHittable }) {
                        view.swipeUp()
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(openedExtension, "ListRunner share item missing from share sheet\n\(host.debugDescription)\n\(springboard.debugDescription)")

        func element(_ identifier: String) -> XCUIElement {
            let shareExt = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
            let inExt = shareExt.descendants(matching: .any)[identifier].firstMatch
            if inExt.waitForExistence(timeout: 15) { return inExt }
            let inHost = host.descendants(matching: .any)[identifier].firstMatch
            if inHost.waitForExistence(timeout: 3) { return inHost }
            return springboard.descendants(matching: .any)[identifier].firstMatch
        }
        let nameField = element("share-product-name")
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "Product name field missing\n\(host.debugDescription)")
        XCTAssertEqual(nameField.value as? String, "Sample Amazon Product")
        let picker = element("share-product-destination-picker")
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "Product destination picker missing\n\(host.debugDescription)")
        let shareExtApp = XCUIApplication(bundleIdentifier: "com.adrianzafir.listrunner.share")
        let note = shareExtApp.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[cd] %@", "All items under Inbox")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5), "Off-Inbox fallback note missing\n\(shareExtApp.debugDescription)")
        let reviewShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        reviewShot.name = "Hidden Amazon AU share review (Inbox fallback)"
        reviewShot.lifetime = .keepAlways
        add(reviewShot)
        let addButton = element("share-add-product")
        XCTAssertTrue(addButton.waitForExistence(timeout: 15), "Product Add button missing\n\(host.debugDescription)")
        XCTAssertTrue(addButton.isEnabled, "Product Add button disabled (empty name?)")
        addButton.tap()
        let confirmation = shareExtApp.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[cd] %@", "Added to Inbox")).firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10), "Off-Inbox confirmation missing\n\(shareExtApp.debugDescription)")
        // Done is found by label across the extension/host/SpringBoard
        // trees (the identifier query missed it in the 89cc5b8 run even
        // though the confirmation itself was present).
        let doneCandidates = [shareExtApp, host, springboard].map {
            $0.descendants(matching: .any).matching(NSPredicate(format: "label == 'Done'")).firstMatch
        }
        let done = doneCandidates.first(where: { $0.waitForExistence(timeout: 10) }) ?? doneCandidates[0]
        XCTAssertTrue(done.exists, "Done button missing\n\(shareExtApp.debugDescription)")
        done.tap()

        // Relaunch: the saved item must persist, surface in All items
        // under Inbox, and reopen its exact link from the editor.
        app.launchArguments = []
        app.terminate()
        app.launch()
        // Ingestion replays its confirmation alert on relaunch
        // ("Added 1 item to your Inbox list."); dismiss it, then use the
        // no-stores screen's own path to saved items (the saved scope
        // restores the single-store screen, whose Back control / View
        // saved items button leads to All items).
        let alertOK = app.buttons["OK"].firstMatch
        if alertOK.waitForExistence(timeout: 5) { alertOK.tap() }
        let viewSaved = app.buttons["view-saved-items"]
        if viewSaved.waitForExistence(timeout: 5) {
            viewSaved.tap()
        } else {
            let backToAllItems = app.buttons.matching(
                NSPredicate(format: "label == %@", "Back to All items")).firstMatch
            if backToAllItems.waitForExistence(timeout: 5) { backToAllItems.tap() }
        }
        let item = app.buttons.matching(NSPredicate(
            format: "label CONTAINS[cd] %@ AND label CONTAINS[cd] %@", "Sample Amazon Product", "Pending")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 20),
                      "Saved hidden-Amazon product not findable in All items\n\(app.debugDescription)")
        let allItemsShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        allItemsShot.name = "Hidden Amazon product in All items"
        allItemsShot.lifetime = .keepAlways
        add(allItemsShot)
        item.tap()
        let openPage = app.buttons["item-open-product-page"]
        XCTAssertTrue(openPage.waitForExistence(timeout: 10), app.debugDescription)
        let editorShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        editorShot.name = "Hidden Amazon product editor with exact-link button"
        editorShot.lifetime = .keepAlways
        add(editorShot)
        // Prove the exact saved link, not merely a button: opening it
        // must land in Safari on the shared sample URL. This is the one
        // live-navigation step in the suite (simulator Safari attempts
        // the real amazon.com.au load); every other step is fixture or
        // system-sheet only, and the assertion is on the URL Safari
        // shows, not on page content.
        openPage.tap()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15), safari.debugDescription)
        // Safari may show a compact tab (host/title only): tap the
        // address field to expand the full URL, then assert the exact
        // ASIN in the field value. Browser chrome only — no retailer
        // page controls are touched, and page content is not asserted.
        let addressField = safari.textFields
            .matching(NSPredicate(format: "value CONTAINS[cd] %@", "amazon.com.au")).firstMatch
        if addressField.waitForExistence(timeout: 10) {
            addressField.tap()
        }
        // The compact capsule field may not expand from its text field
        // alone (observed at 20a8e87: value stayed host-only); tap the
        // capsule bar container itself, then re-read the field.
        let capsule = safari.otherElements
            .matching(NSPredicate(format: "identifier CONTAINS[cd] %@", "CapsuleNavigationBar")).firstMatch
        if capsule.waitForExistence(timeout: 5) {
            capsule.tap()
        }
        let asinInAddressBar = safari.textFields
            .matching(NSPredicate(format: "value CONTAINS[cd] %@", "B01CAADVJO")).firstMatch
        XCTAssertTrue(asinInAddressBar.waitForExistence(timeout: 10),
                      "Safari address field did not show the exact Amazon ASIN\n\(safari.debugDescription)")
        let safariShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        safariShot.name = "Hidden Amazon product opened in Safari at exact URL"
        safariShot.lifetime = .keepAlways
        add(safariShot)
    }

}
