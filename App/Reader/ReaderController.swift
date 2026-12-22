import UIKit
import WebKit
import SafariServices

/// A web view that adds Folio's own items to the text-selection menu.
final class FolioWebView: WKWebView {
    var menuProvider: (() -> [UIMenuElement])?

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard let items = menuProvider?(), !items.isEmpty else { return }
        let menu = UIMenu(title: "", options: .displayInline, children: items)
        builder.insertSibling(menu, beforeMenu: .lookup)
    }
}

/// One chapter, laid out as pages.
final class ChapterPane: NSObject, WKNavigationDelegate, WKScriptMessageHandler, UIScrollViewDelegate {
    let view: FolioWebView
    private let relay: WeakScriptHandler
    private(set) var chapter = -1
    private(set) var screens = 1
    private(set) var isReady = false
    private var loadToken = 0
    private var readyWaiters: [() -> Void] = []
    weak var owner: ReaderController?

    init(owner: ReaderController) {
        self.owner = owner
        let relay = WeakScriptHandler()
        self.relay = relay
        view = FolioWebView(frame: .zero, configuration: BookWeb.makeConfiguration(handler: relay))
        super.init()
        relay.target = self
        setUp()
    }

    private func setUp() {
        let w = view
        w.isOpaque = false
        w.backgroundColor = .clear
        w.scrollView.backgroundColor = .clear
        w.scrollView.isPagingEnabled = true
        w.scrollView.showsHorizontalScrollIndicator = false
        w.scrollView.showsVerticalScrollIndicator = false
        w.scrollView.alwaysBounceVertical = false
        w.scrollView.bounces = true
        w.scrollView.alwaysBounceHorizontal = true
        w.scrollView.isDirectionalLockEnabled = true
        w.scrollView.contentInsetAdjustmentBehavior = .never
        w.scrollView.decelerationRate = .fast
        w.scrollView.delegate = self
        w.navigationDelegate = self
        w.allowsLinkPreview = false
        w.allowsBackForwardNavigationGestures = false
        w.isInspectable = false
        w.alpha = 0
        w.menuProvider = { [weak self] in self?.owner?.selectionMenu() ?? [] }
        if ProcessInfo.processInfo.arguments.contains("-FolioUITest") {
            w.scrollView.panGestureRecognizer.addTarget(self, action: #selector(panLog(_:)))
        }
    }

    @objc private func panLog(_ g: UIPanGestureRecognizer) {
        let names: [UIGestureRecognizer.State: String] = [.began: "began", .ended: "ended", .cancelled: "cancelled", .failed: "failed"]
        if let n = names[g.state] { owner?.log("pane\(chapter) pan \(n)") }
    }

    var pageWidth: CGFloat { max(1, view.bounds.width) }
    /// How much the book's own styling had to be overridden to page properly (0 none, 2 most), and whether text still runs off the page.
    var fixLevel = 0
    var overflows = false
    /// "yes" if long words in this chapter can break with a hyphen, "no" if not, "none" if there's no long paragraph.
    var hyphenation = ""
    /// The furthest the page can scroll, from Folio's own count (the web view's idea can lag behind).
    var maxOffset: CGFloat { CGFloat(max(0, screens - 1)) * pageWidth }
    var currentScreen: Int { Int((view.scrollView.contentOffset.x / pageWidth).rounded()) }
    /// The page the finger started on, and a short record of the last drag (read by the UI tests).
    private(set) var dragStartScreen = 0
    private(set) var lastDrag = ""
    /// True when the web view hasn't yet widened its scroll area to the whole chapter.
    var scrollAreaLags: Bool { view.scrollView.contentSize.width + 1 < maxOffset + pageWidth }

    func load(bookID: String, chapter: Int, href: String) {
        self.chapter = chapter
        isReady = false
        screens = 1
        loadToken += 1
        view.alpha = 0
        guard let url = BookWeb.url(bookID: bookID, href: href) else { return }
        view.load(URLRequest(url: url))
    }

    func whenReady(_ f: @escaping () -> Void) {
        if isReady { f() } else { readyWaiters.append(f) }
    }

    func js(_ body: String, _ args: [String: Any] = [:]) async -> Any? {
        do {
            return try await view.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: BookWeb.world)
        } catch {
            return nil
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let token = loadToken
        Task { @MainActor in
            await self.layout(token: token)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishFailed() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finishFailed() }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Only our own pages load here; links are handled by Folio.
        if action.navigationType == .linkActivated { decisionHandler(.cancel); return }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // The system reclaimed memory; reload this chapter quietly.
        if let owner, chapter >= 0 { owner.reload(pane: self) }
    }

    /// Lets anyone still waiting for this pane go (it's being thrown away).
    func dismissWaiters() { finishFailed() }

    private func finishFailed() {
        isReady = true
        screens = 1
        let waiters = readyWaiters; readyWaiters = []
        waiters.forEach { $0() }
    }

    @MainActor
    func layout(token: Int? = nil) async {
        guard let owner else { return }
        let payload = owner.stylePayload()
        let result = await js("return await window.folio.setup(s);", ["s": payload]) as? [String: Any]
        if let token, token != loadToken { return }
        screens = max(1, (result?["screens"] as? Int) ?? Int((result?["screens"] as? Double) ?? 1))
        fixLevel = (result?["fix"] as? Int) ?? 0
        overflows = (result?["overflow"] as? Bool) ?? false
        hyphenation = result?["hyphens"] as? String ?? ""
        let wasReady = isReady
        isReady = true
        if !wasReady {
            let waiters = readyWaiters; readyWaiters = []
            waiters.forEach { $0() }
        }
    }

    @MainActor
    func relayout() async -> Int {
        guard let owner else { return screens }
        let result = await js("return await window.folio.relayout(s);", ["s": owner.stylePayload()]) as? [String: Any]
        screens = max(1, (result?["screens"] as? Int) ?? screens)
        fixLevel = (result?["fix"] as? Int) ?? fixLevel
        overflows = (result?["overflow"] as? Bool) ?? false
        return screens
    }

    func show(screen: Int, animated: Bool) {
        let s = max(0, min(screen, screens - 1))
        let x = CGFloat(s) * pageWidth
        view.scrollView.setContentOffset(CGPoint(x: x, y: 0), animated: animated)
    }

    // MARK: Messages from the page

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "reflow" {
            let n = (body["screens"] as? Int) ?? Int((body["screens"] as? Double) ?? 0)
            if isReady, n > screens { screens = n; owner?.paneGrew(self) }
            return
        }
        owner?.handle(type: type, body: body, from: self)
    }

    // MARK: Swiping

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Keep it flat: no vertical movement.
        if scrollView.contentOffset.y != 0 { scrollView.contentOffset.y = 0 }
        owner?.paneDidScroll(self)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        dragStartScreen = currentScreen
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        lastDrag = String(format: "start %d off %.0f v %.2f area %.0f max %.0f target %.0f", dragStartScreen, scrollView.contentOffset.x, velocity.x, scrollView.contentSize.width, maxOffset, targetContentOffset.pointee.x)
        owner?.paneWillEndDragging(self, velocity: velocity.x)
        owner?.dragEnded(self)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { owner?.paneSettled(self) }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { owner?.paneSettled(self) }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { owner?.paneSettled(self) }
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { nil }
}

enum PaneTarget {
    case start, end
    case screen(Int)
    case progression(Double)
    case anchor(String, fallback: Double)
    case fragment(String)
    case find(String, Int)
}

/// The reading surface: pages, swipes, taps, and smooth moves between chapters.
final class ReaderController: UIViewController {
    let model: ReaderModel
    private var panes: [ChapterPane] = []
    private var current: ChapterPane!
    private let container = UIView()
    private let headerLabel = UILabel()
    private let footerLeft = UILabel()
    private let footerRight = UILabel()
    private let warmthView = UIView()
    private let dimView = UIView()
    private var transitioning = false
    private var lastSize: CGSize = .zero
    private var opened = false
    private var paginator: Paginator?
    private var idleTimer: Timer?
    private var settleWork: DispatchWorkItem?
    private var debugLabel: UILabel?
    private var sceneStyleWatch: UITraitChangeRegistration?

    var onTapMiddle: (() -> Void)?

    init(model: ReaderModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        model.controller = self
    }

    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        container.clipsToBounds = true
        view.addSubview(container)
        for _ in 0..<3 {
            let pane = ChapterPane(owner: self)
            panes.append(pane)
            container.addSubview(pane.view)
        }
        current = panes[0]
        for l in [headerLabel, footerLeft, footerRight] {
            l.font = .systemFont(ofSize: 11.5, weight: .medium)
            l.adjustsFontForContentSizeCategory = false
            l.isUserInteractionEnabled = false
            view.addSubview(l)
        }
        headerLabel.accessibilityIdentifier = "folio.chapter"
        footerLeft.accessibilityIdentifier = "folio.page"
        footerRight.accessibilityIdentifier = "folio.left"
        headerLabel.textAlignment = .center
        headerLabel.lineBreakMode = .byTruncatingTail
        footerRight.textAlignment = .right
        footerLeft.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        warmthView.isUserInteractionEnabled = false
        warmthView.backgroundColor = UIColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1)
        warmthView.layer.compositingFilter = "multiplyBlendMode"
        dimView.isUserInteractionEnabled = false
        dimView.backgroundColor = .black
        view.addSubview(warmthView)
        view.addSubview(dimView)
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.flushState()
                Library.shared.saveNow()
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-FolioUITest") {
            let d = UILabel(frame: CGRect(x: 0, y: 0, width: 4, height: 4))
            d.text = "-"
            d.alpha = 0.02
            d.isUserInteractionEnabled = false
            d.accessibilityIdentifier = "folio.debug"
            d.accessibilityLabel = "no drag yet"
            view.addSubview(d)
            debugLabel = d
        }
        applyTheme()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // The status bar hiding changes the top inset (on iPad especially); lay out again so page counts match.
        if opened, !model.layoutKey.isEmpty, model.layoutKey != currentLayoutKey { relayoutAll() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The pages live in a band between the chapter name and the page number, so text can never run under either.
        container.frame = textArea
        for p in panes where p.view.frame.size != container.bounds.size { p.view.frame.size = container.bounds.size }
        warmthView.frame = view.bounds
        dimView.frame = view.bounds
        let safe = view.safeAreaInsets
        let side = horizontalMargin
        headerLabel.frame = CGRect(x: side, y: max(safe.top - 8, 14), width: view.bounds.width - side * 2, height: 16)
        let footerY = view.bounds.height - max(safe.bottom, 12) - 20
        footerLeft.frame = CGRect(x: side, y: footerY, width: view.bounds.width / 2 - side, height: 16)
        footerRight.frame = CGRect(x: view.bounds.width / 2, y: footerY, width: view.bounds.width / 2 - side, height: 16)
        if view.bounds.size != lastSize, view.bounds.width > 0 {
            let first = lastSize == .zero
            lastSize = view.bounds.size
            positionPanes()
            if first { openBook() } else { relayoutAll() }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if debugLabel != nil, let window = view.window, !(window.gestureRecognizers ?? []).contains(where: { $0.name == "folio.watch" }) {
            // UI tests: note every touch anywhere in the window, and what it landed on.
            let watcher = UIPanGestureRecognizer(target: self, action: #selector(touchSeen(_:)))
            watcher.name = "folio.watch"
            watcher.cancelsTouchesInView = false
            watcher.delaysTouchesBegan = false
            watcher.delaysTouchesEnded = false
            watcher.delegate = self
            window.addGestureRecognizer(watcher)
        }
        if sceneStyleWatch == nil, let scene = view.window?.windowScene {
            // Follow the phone's Dark Mode. The scene reports the system's choice, unaffected by the look this screen forces.
            model.isDark = scene.traitCollection.userInterfaceStyle == .dark
            sceneStyleWatch = scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (scene: UIWindowScene, _: UITraitCollection) in
                self?.model.isDark = scene.traitCollection.userInterfaceStyle == .dark
            }
        }
        becomeFirstResponder()
        resetIdleTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if let window = view.window {
            for g in window.gestureRecognizers ?? [] where g.name == "folio.watch" { window.removeGestureRecognizer(g) }
        }
        idleTimer?.invalidate()
        UIApplication.shared.isIdleTimerDisabled = false
        paginator?.cancel()
        model.endActivity()
        Library.shared.saveNow()
    }

    // MARK: - Layout numbers

    /// Where the text goes: below the chapter name, above the page number.
    var textArea: CGRect {
        let safe = view.safeAreaInsets
        let top = max(safe.top - 8, 14) + 16 + 8
        let bottom = max(safe.bottom, 12) + 20 + 10
        return CGRect(x: 0, y: top, width: view.bounds.width, height: max(100, view.bounds.height - top - bottom))
    }

    var horizontalMargin: CGFloat {
        let base: CGFloat = traitCollection.horizontalSizeClass == .regular ? 32 : 22
        var m = base * model.settings.margin
        // Keep lines to a comfortable length (about 70 letters) on big screens.
        let longest = CGFloat(model.settings.fontSize) * CGFloat(44 - 6 * model.settings.margin)
        let cols = CGFloat(columns)
        let width = view.bounds.width
        if width > 0 { m = max(m, (width - cols * longest) / (2 * cols)) }
        return m.rounded()
    }

    var columns: Int {
        model.settings.twoPagesOnWideScreens && view.bounds.width >= 900 && view.bounds.width > view.bounds.height ? 2 : 1
    }

    func stylePayload() -> [String: Any] {
        let s = model.settings
        let t = model.theme
        let font = ReaderFont.named(s.fontID)
        return [
            "margin": Double(horizontalMargin),
            "top": 4.0,
            "bottom": 0.0,
            "columns": columns,
            "size": s.fontSize,
            "line": s.lineSpacing,
            "justify": s.justify,
            "hyphenate": s.hyphenate,
            "bold": s.boldText,
            "publisher": s.publisherStyles || font.id == "publisher",
            "font": (s.publisherStyles || font.id == "publisher") ? "" : font.css,
            "bg": t.hexBackground, "fg": t.hexText, "link": t.hexLink, "secondary": t.secondary.hexString,
            "dark": t.isDark,
            "selection": t.isDark ? "rgba(214,160,100,0.35)" : "rgba(196,140,60,0.28)",
            "hlYellow": t.isDark ? "rgba(214,180,80,0.32)" : "rgba(250,214,90,0.55)",
            "hlGreen": t.isDark ? "rgba(120,190,120,0.30)" : "rgba(150,215,140,0.55)",
            "hlBlue": t.isDark ? "rgba(110,160,230,0.30)" : "rgba(150,190,245,0.55)",
            "hlPink": t.isDark ? "rgba(230,120,160,0.30)" : "rgba(245,165,195,0.55)",
            "find": t.isDark ? "rgba(214,160,100,0.55)" : "rgba(250,200,90,0.75)",
            "lang": model.publication.language
        ]
    }

    var currentLayoutKey: String {
        model.settings.layoutKey(width: view.bounds.width, height: view.bounds.height) + "|\(columns)|\(Int(textArea.height))"
    }

    private func positionPanes() {
        let b = container.bounds
        for p in panes {
            if p === current { p.view.frame = b }
            else if p.chapter > current.chapter && current.chapter >= 0 { p.view.frame = b.offsetBy(dx: b.width + 40, dy: 0) }
            else { p.view.frame = b.offsetBy(dx: -(b.width + 40), dy: 0) }
        }
    }

    // MARK: - Opening

    private func openBook() {
        guard !opened else { return }
        opened = true
        model.columns = columns
        model.layoutChanged(key: currentLayoutKey)
        BookSchemeHandler.shared.setLenient(model.publication.lenientFiles, for: model.bookID)
        let state = model.state
        var chapter = state.locator.chapter
        if model.publication.spine[safe: chapter] == nil { chapter = model.readingOrder.first ?? 0 }
        if state.updatedAt == .distantPast {
            // First time: skip a cover-only first page (the library already shows the cover).
            let start = model.readingOrder.prefix(3).first { (model.publication.spine[safe: $0]?.words ?? 0) >= 20 }
            chapter = start ?? model.readingOrder.first ?? 0
        }
        var target: PaneTarget = state.locator.anchor.map { .anchor($0, fallback: state.locator.progression) } ?? .progression(state.locator.progression)
        if state.updatedAt == .distantPast, let start = model.publication.start, let i = model.publication.spineIndex(forHref: start) {
            // First time: open where the publisher says the book begins.
            chapter = i
            let parts = start.components(separatedBy: "#")
            target = parts.count > 1 && !parts[1].isEmpty ? .fragment(parts[1]) : .start
        }
        load(chapter: chapter, into: current, target: target) { [weak self] in
            guard let self else { return }
            self.reveal(self.current, animated: true)
            self.preloadNeighbours()
            self.startPagination()
        }
    }

    func open(locator: Locator) {
        goTo(chapter: locator.chapter, target: locator.anchor.map { .anchor($0, fallback: locator.progression) } ?? .progression(locator.progression))
    }

    private func load(chapter: Int, into pane: ChapterPane, target: PaneTarget, then: @escaping () -> Void) {
        guard let item = model.publication.spine[safe: chapter] else { return }
        pane.load(bookID: model.bookID, chapter: chapter, href: item.href)
        pane.whenReady { [weak self, weak pane] in
            guard let self, let pane else { return }
            Task { @MainActor in
                await self.position(pane, target)
                await self.applyHighlights(pane)
                then()
            }
        }
    }

    @MainActor
    private func position(_ pane: ChapterPane, _ target: PaneTarget) async {
        var screen = 0
        switch target {
        case .start: screen = 0
        case .end: screen = pane.screens - 1
        case .screen(let s): screen = s
        case .progression(let p): screen = Int((p * Double(max(0, pane.screens - 1))).rounded())
        case .anchor(let a, let fallback):
            if let s = await pane.js("return window.folio.screenForAnchor(a);", ["a": a]) as? Int { screen = s }
            else { screen = Int((fallback * Double(max(0, pane.screens - 1))).rounded()) }
        case .fragment(let id):
            screen = (await pane.js("return window.folio.screenForId(id);", ["id": id]) as? Int) ?? 0
        case .find(let q, let n):
            screen = (await pane.js("return window.folio.find(q, n);", ["q": q, "n": n]) as? Int) ?? 0
        }
        pane.show(screen: screen, animated: false)
    }

    private func reveal(_ pane: ChapterPane, animated: Bool) {
        UIView.animate(withDuration: animated ? 0.22 : 0) { pane.view.alpha = 1 }
        settled()
    }

    // MARK: - Neighbours

    private func neighbour(of chapter: Int, _ step: Int) -> Int? {
        let order = model.readingOrder
        if let i = order.firstIndex(of: chapter) {
            let j = i + step
            return order.indices.contains(j) ? order[j] : nil
        }
        // In a side chapter (not in the main reading order): move to the nearest main one.
        return step > 0 ? order.first { $0 > chapter } : order.last { $0 < chapter }
    }

    private func pane(for chapter: Int) -> ChapterPane? { panes.first { $0.chapter == chapter } }

    private func preloadNeighbours() {
        let c = current.chapter
        let wanted = [neighbour(of: c, 1), neighbour(of: c, -1)].compactMap { $0 }
        var free = panes.filter { $0 !== current && !wanted.contains($0.chapter) }
        for (k, ch) in wanted.enumerated() where pane(for: ch) == nil {
            guard !free.isEmpty else { break }
            let p = free.removeFirst()
            let forward = k == 0 && ch == neighbour(of: c, 1)
            p.view.alpha = 0
            load(chapter: ch, into: p, target: forward ? .start : .end) { [weak self, weak p] in
                guard let self, let p else { return }
                p.view.alpha = 1
                self.positionPanes()
            }
        }
        positionPanes()
    }

    func reload(pane: ChapterPane) {
        model.flushState()
        let target: PaneTarget = pane === current ? (model.state.locator.anchor.map { .anchor($0, fallback: model.state.locator.progression) } ?? .screen(model.screen)) : .start
        load(chapter: pane.chapter, into: pane, target: target) { [weak self, weak pane] in
            guard let pane else { return }
            pane.view.alpha = 1
            self?.positionPanes()
        }
    }

    // MARK: - Turning pages

    func nextPage() { turn(1) }
    func previousPage() { turn(-1) }

    func turn(_ step: Int) {
        guard !transitioning, current.isReady else { return }
        resetIdleTimer()
        dismissSelection()
        let screen = current.currentScreen
        let target = screen + step
        if target >= 0 && target < current.screens {
            switch model.settings.pageTurn {
            case .slide:
                current.show(screen: target, animated: true)
            case .curl:
                pageFlip(forward: step > 0) { self.current.show(screen: target, animated: false) }
                settled()
            case .fade:
                crossfade { self.current.show(screen: target, animated: false) }
                settled()
            case .instant:
                current.show(screen: target, animated: false)
                settled()
            }
        } else {
            moveChapter(step)
        }
        if model.chromeVisible { model.chromeVisible = false }
    }

    /// A book-like page turn: the old page swings away on its spine, shading as it goes, over the new one.
    private func pageFlip(forward: Bool, _ change: () -> Void) {
        guard let snap = current.view.snapshotView(afterScreenUpdates: false) else { change(); return }
        let b = current.view.frame
        let sheet = UIView(frame: b)
        sheet.backgroundColor = model.theme.background
        sheet.isUserInteractionEnabled = false
        snap.frame = sheet.bounds
        sheet.addSubview(snap)
        let shade = UIView(frame: sheet.bounds)
        let g = CAGradientLayer()
        g.frame = shade.bounds
        g.startPoint = CGPoint(x: forward ? 0 : 1, y: 0.5)
        g.endPoint = CGPoint(x: forward ? 1 : 0, y: 0.5)
        g.colors = [UIColor.black.withAlphaComponent(0.05).cgColor, UIColor.black.withAlphaComponent(0.4).cgColor]
        shade.layer.addSublayer(g)
        shade.alpha = 0
        sheet.addSubview(shade)
        let under = UIView(frame: b)
        under.backgroundColor = .black
        under.alpha = 0.16
        under.isUserInteractionEnabled = false
        sheet.layer.shadowColor = UIColor.black.cgColor
        sheet.layer.shadowOpacity = 0.25
        sheet.layer.shadowRadius = 10
        container.addSubview(under)
        container.addSubview(sheet)
        change()
        container.bringSubviewToFront(under)
        container.bringSubviewToFront(sheet)
        sheet.layer.anchorPoint = CGPoint(x: forward ? 0 : 1, y: 0.5)
        sheet.layer.position = CGPoint(x: forward ? b.minX : b.maxX, y: b.midY)
        var p = CATransform3DIdentity
        p.m34 = -1.0 / 1100
        sheet.transform3D = p
        UIView.animate(withDuration: 0.45, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            sheet.transform3D = CATransform3DRotate(p, forward ? -.pi / 2 : .pi / 2, 0, 1, 0)
            shade.alpha = 1
            under.alpha = 0
        } completion: { _ in
            sheet.removeFromSuperview()
            under.removeFromSuperview()
        }
    }

    /// Swipes for the page-turn style, where pages don't slide under the finger.
    private lazy var swipeForward: UISwipeGestureRecognizer = {
        let g = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
        g.direction = .left
        return g
    }()
    private lazy var swipeBack: UISwipeGestureRecognizer = {
        let g = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
        g.direction = .right
        return g
    }()

    @objc private func swiped(_ g: UISwipeGestureRecognizer) {
        log("swipe \(g.direction == .left ? "forward" : "back")")
        turn(g.direction == .left ? 1 : -1)
    }

    /// Slide lets the page follow your finger; the other styles turn a whole page per swipe.
    private func applyTurnStyle() {
        let flip = model.settings.pageTurn == .curl
        if swipeForward.view == nil {
            container.addGestureRecognizer(swipeForward)
            container.addGestureRecognizer(swipeBack)
        }
        swipeForward.isEnabled = flip
        swipeBack.isEnabled = flip
        for p in panes { p.view.scrollView.isScrollEnabled = !flip }
    }

    private func crossfade(_ change: () -> Void) {
        guard let snap = current.view.snapshotView(afterScreenUpdates: false) else { change(); return }
        snap.frame = current.view.frame
        container.addSubview(snap)
        change()
        UIView.animate(withDuration: 0.2, delay: 0.02, options: .curveEaseOut, animations: { snap.alpha = 0 }, completion: { _ in snap.removeFromSuperview() })
    }

    private func moveChapter(_ step: Int) {
        guard let next = neighbour(of: current.chapter, step) else {
            bounceEdge(step)
            return
        }
        let target: PaneTarget = step > 0 ? .start : .end
        if let ready = pane(for: next), ready.isReady {
            Task { @MainActor in
                if step > 0 { ready.show(screen: 0, animated: false) } else { ready.show(screen: ready.screens - 1, animated: false) }
                self.swap(to: ready, direction: step)
            }
        } else {
            let p = pane(for: next) ?? panes.first { $0 !== current }!
            transitioning = true
            load(chapter: next, into: p, target: target) { [weak self, weak p] in
                guard let self, let p else { return }
                self.transitioning = false
                p.view.alpha = 1
                self.swap(to: p, direction: step)
            }
        }
    }

    private func swap(to pane: ChapterPane, direction: Int) {
        let old = current!
        let b = container.bounds
        transitioning = true
        pane.view.alpha = 1
        container.bringSubviewToFront(pane.view)
        let style = model.settings.pageTurn
        if style == .curl {
            pageFlip(forward: direction > 0) {
                pane.view.frame = b
                self.finishSwap(to: pane)
            }
        } else if style == .slide {
            pane.view.frame = b.offsetBy(dx: direction > 0 ? b.width : -b.width, dy: 0)
            container.bringSubviewToFront(pane.view)
            UIView.animate(withDuration: 0.32, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0.4, options: [.allowUserInteraction]) {
                pane.view.frame = b
                old.view.frame = b.offsetBy(dx: direction > 0 ? -b.width : b.width, dy: 0)
            } completion: { _ in self.finishSwap(to: pane) }
        } else {
            pane.view.frame = b
            if style == .fade {
                pane.view.alpha = 0
                UIView.animate(withDuration: 0.22) { pane.view.alpha = 1 } completion: { _ in self.finishSwap(to: pane) }
            } else {
                finishSwap(to: pane)
            }
        }
    }

    private func finishSwap(to pane: ChapterPane) {
        current = pane
        transitioning = false
        positionPanes()
        settled()
        preloadNeighbours()
    }

    private func bounceEdge(_ step: Int) {
        let b = container.bounds
        UIView.animate(withDuration: 0.12, animations: {
            self.current.view.frame = b.offsetBy(dx: step > 0 ? -18 : 18, dy: 0)
        }, completion: { _ in
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.7, initialSpringVelocity: 0) { self.current.view.frame = b }
        })
        if step > 0 && model.progress > 0.9 {
            Library.shared.setFinished(model.bookID, true)
        }
    }

    func goTo(chapter: Int, target: PaneTarget, rememberBack: Bool = false) {
        guard model.publication.spine[safe: chapter] != nil else { return }
        if rememberBack {
            model.flushState()
            model.backLocation = model.state.locator
        }
        if chapter == current.chapter, current.isReady {
            Task { @MainActor in
                await self.position(self.current, target)
                self.settled()
            }
            return
        }
        let p = pane(for: chapter) ?? panes.first { $0 !== current }!
        if p.chapter == chapter && p.isReady {
            Task { @MainActor in
                await self.position(p, target)
                self.jump(to: p)
            }
        } else {
            load(chapter: chapter, into: p, target: target) { [weak self, weak p] in
                guard let self, let p else { return }
                self.jump(to: p)
            }
        }
    }

    private func jump(to pane: ChapterPane) {
        pane.view.frame = container.bounds
        pane.view.alpha = 0
        container.bringSubviewToFront(pane.view)
        UIView.animate(withDuration: 0.18) { pane.view.alpha = 1 } completion: { _ in
            self.current = pane
            self.positionPanes()
            self.settled()
            self.preloadNeighbours()
        }
    }


    func goBack() {
        guard let back = model.backLocation else { return }
        model.backLocation = nil
        open(locator: back)
    }

    // MARK: - Swipe handling at chapter edges

    func paneDidScroll(_ pane: ChapterPane) {
        guard pane === current, !transitioning else { return }
        let sv = pane.view.scrollView
        let maxX = pane.maxOffset
        let b = container.bounds
        let over = sv.contentOffset.x - maxX
        let under = sv.contentOffset.x
        if sv.isDragging {
            if over > 0, let n = neighbour(of: pane.chapter, 1), let p = self.pane(for: n), p.isReady {
                p.view.frame = b.offsetBy(dx: b.width + 40 - over * 1.6, dy: 0)
            } else if under < 0, let n = neighbour(of: pane.chapter, -1), let p = self.pane(for: n), p.isReady {
                p.view.frame = b.offsetBy(dx: -(b.width + 40) - under * 1.6, dy: 0)
            }
        }
    }

    func paneWillEndDragging(_ pane: ChapterPane, velocity: CGFloat) {
        guard pane === current, !transitioning else { return }
        // Safety net: if the scroll view never reports that it stopped, still show where it landed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak pane] in
            if let self, let pane {
                let sv = pane.view.scrollView
                self.log(String(format: "0.9s off %.0f dec %d model %d", sv.contentOffset.x, sv.isDecelerating ? 1 : 0, self.model.screen))
            }
            guard let self, let pane, pane === self.current, !pane.view.scrollView.isDragging,
                  !pane.view.scrollView.isDecelerating, pane.currentScreen != self.model.screen || pane.chapter != self.model.chapter else { return }
            self.log("late settle \(pane.currentScreen)")
            self.settled()
        }
        let sv = pane.view.scrollView
        let maxX = pane.maxOffset
        if sv.contentOffset.x > maxX + 24 || (sv.contentOffset.x >= maxX - 1 && velocity > 0.35 && pane.currentScreen >= pane.screens - 1) {
            moveChapter(1)
        } else if sv.contentOffset.x < -24 || (sv.contentOffset.x <= 1 && velocity < -0.35 && pane.currentScreen == 0) {
            moveChapter(-1)
        } else {
            UIView.animate(withDuration: 0.25) { self.positionPanes() }
            // WebKit can be slow to widen its scroll area after a chapter is laid out; when it lags,
            // the scroll view would spring back, so turn the page ourselves.
            // Also when a quick swipe didn't move the page at all: right after a chapter grows, WebKit can
            // swallow the drag while it resizes, and the swipe would otherwise do nothing.
            let moved = sv.contentOffset.x - CGFloat(pane.dragStartScreen) * pane.pageWidth
            let swallowed = abs(moved) < 2 && abs(velocity) > 0.5
            if pane.scrollAreaLags || swallowed {
                let dir = velocity > 0.25 || moved > pane.pageWidth * 0.3 ? 1 : (velocity < -0.25 || moved < -pane.pageWidth * 0.3 ? -1 : 0)
                let target = pane.dragStartScreen + dir
                if dir != 0, target >= 0, target < pane.screens {
                    DispatchQueue.main.async {
                        pane.view.setNeedsLayout()
                        pane.show(screen: target, animated: true)
                    }
                }
            }
        }
    }

    /// A chapter got longer after it was laid out: correct the page count.
    func paneGrew(_ pane: ChapterPane) {
        log("pane\(pane.chapter) grew to \(pane.screens)")
        paginated(chapter: pane.chapter, screens: pane.screens, key: currentLayoutKey)
        if pane === current { updateLabelsQuick() }
    }

    /// UI-test readout of the last drag and recent touches.
    private var touchLog: [String] = []
    func log(_ line: String) {
        guard let debugLabel else { return }
        touchLog.append(line)
        if touchLog.count > 8 { touchLog.removeFirst() }
        debugLabel.accessibilityLabel = touchLog.joined(separator: " | ")
    }

    func dragEnded(_ pane: ChapterPane) {
        log(pane.lastDrag + (pane.scrollAreaLags ? " LAG" : "") + (pane === current ? "" : " NOT CURRENT"))
    }

    @objc private func touchSeen(_ g: UIPanGestureRecognizer) {
        if g.state == .began {
            let hit = g.view?.hitTest(g.location(in: g.view), with: nil)
            log("touch on \(hit.map { String(describing: type(of: $0)) } ?? "nothing") cur=\(current?.chapter ?? -1) ready=\(current?.isReady ?? false) trans=\(transitioning) fr=\(current.map { "\(Int($0.view.frame.minX))" } ?? "-") a=\(current.map { "\($0.view.alpha)" } ?? "-")")
        }
    }

    func paneSettled(_ pane: ChapterPane) {
        guard pane === current else { return }
        log(String(format: "stopped off %.0f", pane.view.scrollView.contentOffset.x))
        settled()
    }

    /// Records the new position once the page has stopped moving.
    private func settled() {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let pane = self.current, pane.isReady else { return }
            let screen = pane.currentScreen
            Task { @MainActor in
                let anchor = await pane.js("return window.folio.currentAnchor();") as? String
                // The page may have moved again while we asked (a quick second swipe): never record a stale page.
                guard pane === self.current, pane.currentScreen == screen else { return }
                self.model.pageSettled(chapter: pane.chapter, screen: screen, screens: pane.screens, anchor: anchor)
                self.updateLabels()
            }
        }
        settleWork = work
        updateLabelsQuick()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
        resetIdleTimer()
    }

    private func updateLabelsQuick() {
        guard let pane = current, pane.isReady else { return }
        model.chapter = pane.chapter
        model.screen = pane.currentScreen
        model.screens = pane.screens
        updateLabels()
    }

    func updateLabels() {
        let m = model
        // No running header on a chapter's opening page, which already shows its title.
        headerLabel.text = m.chapterTitle
        headerLabel.textColor = m.screen == 0 ? .clear : m.theme.secondary
        let left = m.pagesLeftInChapter
        footerLeft.text = "\(m.currentPage) of \(m.totalPages)"
        let mins = m.minutesLeftInChapter
        footerRight.text = m.screens <= 1 ? "" : left == 0 ? "Last page in chapter" : (mins < 1 ? "\(left) page\(left == 1 ? "" : "s") left in chapter" : "\(Pace.format(minutes: mins)) left in chapter")
    }

    // MARK: - Settings and size changes

    func settingsChanged(layoutChanged: Bool, restyle: Bool) {
        applyTheme()
        if layoutChanged { relayoutAll() } else if restyle { restyleAll() }
    }

    func applyTheme() {
        let t = model.theme
        view.backgroundColor = t.background
        container.backgroundColor = t.background
        for l in [headerLabel, footerLeft, footerRight] { l.textColor = t.secondary }
        let w = model.settings.warmth
        warmthView.alpha = CGFloat(w) * (t.isDark ? 0.42 : 0.3)
        warmthView.isHidden = w <= 0.01
        dimView.alpha = CGFloat(model.settings.dim) * 0.65
        dimView.isHidden = model.settings.dim <= 0.01
        overrideUserInterfaceStyle = t.isDark ? .dark : .light
        applyTurnStyle()
        if opened { updateLabels() }
    }

    private func restyleAll() {
        log("restyle")
        for p in panes where p.isReady {
            Task { @MainActor in _ = await p.relayout() }
        }
    }

    private func relayoutAll() {
        guard opened, let pane = current, pane.isReady else { return }
        log("relayout \(model.layoutKey == currentLayoutKey ? "same" : "new") key")
        model.columns = columns
        model.layoutChanged(key: currentLayoutKey)
        Task { @MainActor in
            let anchor = await pane.js("return window.folio.currentAnchor();") as? String
            _ = await pane.relayout()
            pane.view.frame = self.container.bounds
            if let anchor { await self.position(pane, .anchor(anchor, fallback: 0)) }
            self.settled()
            for p in self.panes where p !== pane && p.isReady {
                _ = await p.relayout()
                await self.position(p, p.chapter > pane.chapter ? .start : .end)
            }
            self.positionPanes()
            self.startPagination()
        }
    }

    private func startPagination() {
        paginator?.cancel()
        if model.layoutKey != currentLayoutKey { model.layoutChanged(key: currentLayoutKey) }
        guard !model.paginationDone else { updateLabels(); return }
        let p = Paginator(controller: self, key: currentLayoutKey)
        paginator = p
        p.start()
    }

    func paginated(chapter: Int, screens: Int, key: String) {
        model.paginated(chapter: chapter, screens: screens, key: key)
        updateLabels()
    }

    // MARK: - Messages from pages

    func handle(type: String, body: [String: Any], from pane: ChapterPane) {
        switch type {
        case "tap":
            guard pane === current else { return }
            let x = body["x"] as? Double ?? 0.5
            if model.hasSelection { dismissSelection(); return }
            if x < 0.28 { previousPage() }
            else if x > 0.72 { nextPage() }
            else { model.chromeVisible.toggle(); resetIdleTimer() }
        case "link":
            handleLink(body, from: pane)
        case "selection":
            model.hasSelection = body["active"] as? Bool ?? false
        default: break
        }
    }

    private func handleLink(_ body: [String: Any], from pane: ChapterPane) {
        guard let href = body["href"] as? String, !href.isEmpty else { return }
        if body["external"] as? Bool == true, let url = URL(string: href) {
            present(SFSafariViewController(url: url), animated: true)
            return
        }
        let base = model.publication.spine[safe: pane.chapter]?.href ?? ""
        let resolved = href.hasPrefix("#") ? base + href : BookPath.resolve(href, relativeTo: base)
        let parts = resolved.components(separatedBy: "#")
        let fragment = parts.count > 1 ? parts[1] : nil
        let looksLikeNote = body["looksLikeNote"] as? Bool ?? false
        if let note = body["note"] as? String, !note.isEmpty {
            model.footnote = .init(text: note, href: resolved)
            return
        }
        if looksLikeNote, let fragment, let text = Footnotes.text(bookID: model.bookID, path: parts[0], id: fragment) {
            model.footnote = .init(text: text, href: resolved)
            return
        }
        guard let chapter = model.publication.spineIndex(forHref: parts[0]) else { return }
        goTo(chapter: chapter, target: fragment.map { .fragment($0) } ?? .start, rememberBack: true)
    }

    func followFootnote(_ href: String) {
        let parts = href.components(separatedBy: "#")
        guard let chapter = model.publication.spineIndex(forHref: parts[0]) else { return }
        goTo(chapter: chapter, target: parts.count > 1 ? .fragment(parts[1]) : .start, rememberBack: true)
    }

    // MARK: - Selection

    func selectionMenu() -> [UIMenuElement] {
        [
            UIAction(title: "Highlight", image: UIImage(systemName: "highlighter")) { [weak self] _ in self?.highlightSelection() },
            UIAction(title: "Ask About This", image: UIImage(systemName: "sparkles")) { [weak self] _ in self?.askAboutSelection() },
            UIAction(title: "Find in Book", image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in self?.searchSelection() }
        ]
    }

    private func selection() async -> [String: Any]? {
        await current.js("return window.folio.selection();") as? [String: Any]
    }

    private func highlightSelection() {
        Task { @MainActor in
            guard let s = await selection(), let start = s["start"] as? String, let end = s["end"] as? String,
                  let text = s["text"] as? String else { return }
            let h = Highlight(chapter: current.chapter, start: start, end: end, text: text)
            Library.shared.updateState(model.bookID, newPlace: false) { $0.highlights.append(h) }
            _ = await current.js("window.folio.clearSelection();")
            await applyHighlights(current)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func askAboutSelection() {
        Task { @MainActor in
            guard let s = await selection(), let text = (s["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            _ = await current.js("window.folio.clearSelection();")
            model.askContext = AskContext(term: text, before: s["before"] as? String ?? "", after: s["after"] as? String ?? "", mode: .lookup)
            model.showAsk = true
        }
    }

    private func searchSelection() {
        Task { @MainActor in
            guard let s = await selection(), let text = s["text"] as? String else { return }
            _ = await current.js("window.folio.clearSelection();")
            SearchState.shared.query = text
            model.showSearch = true
        }
    }

    func dismissSelection() {
        guard model.hasSelection else { return }
        Task { @MainActor in _ = await current.js("window.folio.clearSelection();") }
        model.hasSelection = false
    }

    func applyHighlights(_ pane: ChapterPane) async {
        let list = model.state.highlights.filter { $0.chapter == pane.chapter && !$0.deleted }
            .map { ["id": $0.id, "start": $0.start, "end": $0.end, "colour": $0.colour] }
        _ = await pane.js("return window.folio.highlights(l);", ["l": list])
    }

    func refreshHighlights() {
        for p in panes where p.isReady { Task { @MainActor in await applyHighlights(p) } }
    }

    // MARK: - Keyboard (iPad)

    override var keyCommands: [UIKeyCommand]? {
        let next = [UIKeyCommand.inputRightArrow, UIKeyCommand.inputDownArrow, " ", UIKeyCommand.inputPageDown].map {
            UIKeyCommand(input: $0, modifierFlags: [], action: #selector(keyNext))
        }
        let prev = [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputUpArrow, UIKeyCommand.inputPageUp].map {
            UIKeyCommand(input: $0, modifierFlags: [], action: #selector(keyPrev))
        }
        next.forEach { $0.wantsPriorityOverSystemBehavior = true }
        prev.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return next + prev
    }

    @objc private func keyNext() { nextPage() }
    @objc private func keyPrev() { previousPage() }

    // MARK: - Screen stays on while reading

    private func resetIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = true
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: false) { _ in
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    // MARK: - Used by the paginator and the assistant

    var currentPaneOverflows: Bool { current.overflows }
    var currentPaneHyphenation: String { current.hyphenation }
    var allPanes: [ChapterPane] { panes }
    var currentPane: ChapterPane { current }

    func textOnCurrentScreen() async -> String {
        (await current.js("return window.folio.textOfScreen(k);", ["k": current.currentScreen]) as? String) ?? ""
    }
}

enum Footnotes {
    /// Reads a note's text from another chapter file without opening it.
    static func text(bookID: String, path: String, id: String) -> String? {
        let url = Store.contentDir(bookID).appendingPathComponent(path)
        let html = EPUBUnpacker.readText(url)
        guard let r = html.range(of: "id=\"\(id)\"") ?? html.range(of: "id='\(id)'") ?? html.range(of: "name=\"\(id)\"") else { return nil }
        // Back up to the start of the surrounding paragraph, list item or aside.
        let before = html[..<r.lowerBound]
        var start = before.startIndex
        for tag in ["<aside", "<li", "<p", "<div", "<dd"] {
            if let s = before.range(of: tag, options: [.backwards, .caseInsensitive]), s.lowerBound >= start { start = s.lowerBound }
        }
        let rest = html[start...]
        var end = rest.endIndex
        for tag in ["</aside>", "</li>", "</p>", "</div>", "</dd>"] {
            if let e = rest.range(of: tag, options: .caseInsensitive), e.upperBound < end { end = e.upperBound }
        }
        let text = HTMLText.plainText(fromHTML: String(rest[..<end])).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(3000))
    }
}

extension ReaderController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
