import UIKit
import WebKit

let startURL = URL(string: "https://alekryker.github.io/pospos/")!

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    func application(_ app: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let w = UIWindow(frame: UIScreen.main.bounds)
        w.rootViewController = WebController()
        w.makeKeyAndVisible()
        window = w
        return true
    }
}

/// เปิดหน้า POS เต็มจอ และเติมส่วนที่ WKWebView ไม่มีให้: กล่องข้อความ พิมพ์ ดาวน์โหลด หน้าต่างใหม่
final class WebController: UIViewController {
    private var web: WKWebView!
    private var observers: [NSKeyValueObservation] = []
    private var retry: UIView?
    private var printers: Set<PrintJob> = []
    private var downloads: [ObjectIdentifier: URL] = [:]

    // window.print() ใช้ใน WKWebView ไม่ได้ จึงส่ง HTML ของเฟรมนั้นมาให้แอปพิมพ์ผ่าน AirPrint
    private static let printShim = """
    window.print = function () {
      const d = document.documentElement.cloneNode(true);
      d.querySelectorAll('script').forEach(s => s.remove());
      window.webkit.messageHandlers.print.postMessage('<!doctype html>' + d.outerHTML);
    };
    """

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : UIColor(red: 0.96, green: 0.96, blue: 0.95, alpha: 1) }

        let cfg = WKWebViewConfiguration()
        cfg.limitsNavigationsToAppBoundDomains = true
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []   // เสียงเตือนออเดอร์
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        cfg.userContentController.add(WeakHandler(self), name: "print")
        cfg.userContentController.addUserScript(WKUserScript(source: Self.printShim, injectionTime: .atDocumentStart, forMainFrameOnly: false))

        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.uiDelegate = self
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.isOpaque = false
        web.backgroundColor = .clear
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        // แถบบนสุดให้สีตามธีมของหน้าเว็บ (สว่าง/มืด)
        observers.append(web.observe(\.underPageBackgroundColor) { [weak self] w, _ in
            guard let self, let c = w.underPageBackgroundColor else { return }
            self.view.backgroundColor = c
            var white: CGFloat = 1
            c.getWhite(&white, alpha: nil)
            self.darkPage = white < 0.5
        })
        #if DEBUG
        if ProcessInfo.processInfo.environment["SELFTEST"] != nil { selfTest(); return }
        #endif
        load()
    }

    private var darkPage = false { didSet { setNeedsStatusBarAppearanceUpdate() } }
    override var preferredStatusBarStyle: UIStatusBarStyle { darkPage ? .lightContent : .darkContent }

    private func load() {
        retry?.removeFromSuperview(); retry = nil
        web.load(URLRequest(url: startURL))
    }

    private func showRetry(_ text: String) {
        guard retry == nil else { return }
        let label = UILabel()
        label.text = "เปิดระบบไม่ได้\n\(text)"
        label.numberOfLines = 0
        label.textAlignment = .center
        let button = UIButton(type: .system)
        button.setTitle("ลองใหม่", for: .normal)
        button.titleLabel?.font = .boldSystemFont(ofSize: 18)
        button.addAction(UIAction { [weak self] _ in self?.load() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [label, button])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32)
        ])
        retry = stack
    }

    /// ตัวที่อยู่บนสุด (หน้าต่างพิมพ์ QR เปิดซ้อนอยู่ได้)
    private var top: UIViewController {
        var c: UIViewController = self
        while let p = c.presentedViewController, !p.isBeingDismissed { c = p }
        return c
    }

    private func dialog(_ message: String, cancel: Bool, field: String? = nil, done: @escaping (Bool, String?) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        if let field { a.addTextField { $0.text = field } }
        if cancel { a.addAction(UIAlertAction(title: "ยกเลิก", style: .cancel) { _ in done(false, nil) }) }
        a.addAction(UIAlertAction(title: "ตกลง", style: .default) { [weak a] _ in done(true, a?.textFields?.first?.text) })
        top.present(a, animated: true)
    }

    #if DEBUG
    /// ใช้บน Simulator ใน GitHub Actions: เปิดโหมดทดลองแล้วเขียนผลลง Documents/selftest.json
    private func selfTest() {
        web.load(URLRequest(url: URL(string: startURL.absoluteString + "?demo=1")!))
        let js = """
        const wait = ms => new Promise(r => setTimeout(r, ms)), out = {};
        out.sw = !!(await Promise.race([navigator.serviceWorker ? navigator.serviceWorker.ready : null, wait(15000)]));
        out.gate = !!document.querySelector('#gbox [data-pick]');
        document.querySelector('#gbox [data-pick]').click(); await wait(300);
        for (const k of '1234') document.querySelector(`#gbox [data-k="${k}"]`).click();
        await wait(1200);
        out.loggedIn = document.getElementById('gate').classList.contains('hidden');
        out.icons = getComputedStyle(document.querySelector('.sideItem i'), ':before').content;
        out.font = document.fonts.check('16px Anuphan');
        localStorage.setItem('t', '1'); out.storage = localStorage.getItem('t') === '1';
        out.gps = await Promise.race([wait(8000).then(() => 'waiting for permission prompt'), new Promise(r => navigator.geolocation.getCurrentPosition(p => r([p.coords.latitude, p.coords.longitude, p.coords.accuracy]), e => r('error ' + e.code + ' ' + e.message), { timeout: 20000, enableHighAccuracy: true, maximumAge: 0 }))]);
        const f = document.createElement('iframe'); document.body.appendChild(f);
        f.contentDocument.open(); f.contentDocument.write('<b>x</b>'); f.contentDocument.close();
        out.framePrint = String(f.contentWindow.print).includes('messageHandlers');
        const w = window.open('', '_blank'); out.popup = !!w;
        if (w) { w.document.write('<h1>QR TEST</h1>'); w.document.close(); out.popupText = w.document.body.innerText;
          out.popupPrint = String(w.print).includes('messageHandlers'); if (MODE === 'print') w.print(); else w.close(); }
        return JSON.stringify(out);
        """
        let mode = ProcessInfo.processInfo.environment["SELFTEST"] ?? ""
        let run = "window.__r = ''; (async () => { const MODE = '\(mode)'; \(js) })().then(r => window.__r = r, e => window.__r = 'FAIL ' + e); 0"
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [self] in
            web.evaluateJavaScript(run)
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [self] t in
                web.evaluateJavaScript("window.__r") { v, _ in
                    guard let text = v as? String, !text.isEmpty else { return }
                    t.invalidate()
                    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    try? text.write(to: dir.appendingPathComponent("selftest.json"), atomically: true, encoding: .utf8)
                }
            }
        }
    }
    #endif
}

extension WebController: WKNavigationDelegate {
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if a.shouldPerformDownload { decisionHandler(.download); return }
        // ลิงก์ไปเว็บอื่นเปิดใน Safari แอปอยู่ที่หน้า POS เสมอ
        if let url = a.request.url, a.targetFrame?.isMainFrame != false,
           ["http", "https"].contains(url.scheme), url.host != startURL.host {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) {
        let ns = e as NSError
        if w === web, ns.code != NSURLErrorCancelled, ns.domain == NSURLErrorDomain { showRetry(e.localizedDescription) }
    }

    /// iOS ปิดหน้าเว็บที่อยู่เบื้องหลังนานๆ เพื่อคืนหน่วยความจำ ให้โหลดกลับเอง ไม่ค้างจอขาว
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { w.reload() }

    func webView(_ w: WKWebView, navigationAction: WKNavigationAction, didBecome d: WKDownload) { d.delegate = self }
    func webView(_ w: WKWebView, navigationResponse: WKNavigationResponse, didBecome d: WKDownload) { d.delegate = self }
}

extension WebController: WKUIDelegate {
    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        dialog(m, cancel: false) { _, _ in completionHandler() }
    }
    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        dialog(m, cancel: true) { ok, _ in completionHandler(ok) }
    }
    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt m: String, defaultText: String?, initiatedByFrame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        dialog(m, cancel: true, field: defaultText ?? "") { ok, t in completionHandler(ok ? t : nil) }
    }

    func webView(_ w: WKWebView, createWebViewWith cfg: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = a.request.url, ["http", "https"].contains(url.scheme), url.host != startURL.host {
            UIApplication.shared.open(url)
            return nil
        }
        let popup = PopupController(configuration: cfg)
        popup.web.uiDelegate = self
        popup.web.navigationDelegate = self
        top.present(UINavigationController(rootViewController: popup), animated: true)
        return popup.web
    }

    func webViewDidClose(_ w: WKWebView) {
        if w !== web { dismiss(animated: true) }
    }
}

/// หน้าต่างใหม่จาก window.open / target=_blank
final class PopupController: UIViewController {
    let web: WKWebView
    init(configuration: WKWebViewConfiguration) {
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "ปิด", primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() { view = web }
}

extension WebController: WKDownloadDelegate {
    func download(_ d: WKDownload, decideDestinationUsing r: URLResponse, suggestedFilename name: String, completionHandler: @escaping (URL?) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        downloads[ObjectIdentifier(d)] = url
        completionHandler(url)
    }
    func downloadDidFinish(_ d: WKDownload) {
        guard let url = downloads.removeValue(forKey: ObjectIdentifier(d)) else { return }
        let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        let host = top
        share.popoverPresentationController?.sourceView = host.view
        share.popoverPresentationController?.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
        share.popoverPresentationController?.permittedArrowDirections = []
        host.present(share, animated: true)
    }
    func download(_ d: WKDownload, didFailWithError e: Error, resumeData: Data?) {
        downloads[ObjectIdentifier(d)] = nil
        dialog("บันทึกไฟล์ไม่สำเร็จ\n\(e.localizedDescription)", cancel: false) { _, _ in }
    }
}

extension WebController: WKScriptMessageHandler {
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard m.name == "print", let html = m.body as? String else { return }
        let job = PrintJob(host: top.view) { [weak self] job in self?.printers.remove(job) }
        printers.insert(job)
        job.start(html)
    }
}

/// WKUserContentController ถือ handler ไว้แบบ strong ใช้ตัวคั่นกันหน่วยความจำรั่ว
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { target?.userContentController(c, didReceive: m) }
}

/// โหลด HTML ในเว็บวิวที่มองไม่เห็น รอรูปและฟอนต์ครบ แล้วเปิดหน้าต่าง AirPrint
final class PrintJob: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private let done: (PrintJob) -> Void
    init(host: UIView, done: @escaping (PrintJob) -> Void) {
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 595, height: 842))
        self.done = done
        super.init()
        web.isHidden = true
        web.navigationDelegate = self
        host.addSubview(web)
    }
    func start(_ html: String) { web.loadHTMLString(html, baseURL: startURL) }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        waitFonts(12) { [self] in
            let p = UIPrintInteractionController.shared
            let info = UIPrintInfo(dictionary: nil)
            info.jobName = "SLAY POS"
            info.outputType = .general
            p.printInfo = info
            p.printFormatter = w.viewPrintFormatter()
            let end: UIPrintInteractionController.CompletionHandler = { [self] _, _, _ in finish() }
            let shown: Bool
            if UIDevice.current.userInterfaceIdiom == .pad, let host = w.superview {
                shown = p.present(from: CGRect(x: host.bounds.midX, y: host.bounds.midY, width: 1, height: 1), in: host, animated: true, completionHandler: end)
            } else {
                shown = p.present(animated: true, completionHandler: end)
            }
            if !shown { finish() }
        }
    }
    // ใช้ evaluateJavaScript เท่านั้น: callAsyncJavaScript ดึง libswiftWebKit ที่ iOS บางรุ่นไม่มี แอปจะเปิดไม่ขึ้น
    private func waitFonts(_ left: Int, then go: @escaping () -> Void) {
        web.evaluateJavaScript("document.fonts.status") { [self] v, _ in
            if left == 0 || v as? String == "loaded" { go(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [self] in waitFonts(left - 1, then: go) }
        }
    }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { finish() }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { finish() }
    private func finish() { web.removeFromSuperview(); done(self) }
}
