import UIKit
import WebKit
import SafariServices

/// 主界面：WKWebView 承载 https://pokecatch-online.app（布局限制在安全区内，不压状态栏）
///
/// 设计要点：
/// - 使用 WKWebsiteDataStore.default()，本地 localStorage / IndexedDB 会持久保存（不登录也能留住存档）
/// - 同站点链接留在 App 内，站外链接用应用内 Safari 打开
/// - 断网 / 加载失败时显示重试页
/// - 摇一摇手机可重新加载页面
final class WebViewController: UIViewController {

    // MARK: - 可调整的配置

    /// 游戏入口地址
    private let homeURL = URL(string: "https://pokecatch-online.app/")!

    /// 允许在 App 内直接打开的域名（后缀匹配，子域名也算；其余 http/https 链接交给应用内 Safari）
    /// - pokecatch-online.app：游戏本体
    /// - supabase.co：游戏后端（Discord 登录完成后 /auth/v1/callback 回调走这里）
    /// - discord.com / discordapp.com / discord.gg：Discord 登录页与资源（Discord 不禁止 WKWebView，登录态可以留在 App 内）
    /// - hcaptcha.com / recaptcha.net：登录时可能出现的人机验证
    /// 注意：故意不包含 accounts.google.com —— Google 政策禁止 WKWebView 内登录，Google 登录仍交给应用内 Safari
    private let inAppHostSuffixes: [String] = [
        "pokecatch-online.app",
        "supabase.co",
        "discord.com",
        "discordapp.com",
        "discord.gg",
        "hcaptcha.com",
        "recaptcha.net",
    ]

    /// 判断某个 host 是否属于允许在 App 内加载的域名
    private func isInAppHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return inAppHostSuffixes.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// 主题色 #12141C（与网页 background_color 一致）
    private let themeColor = UIColor(red: 0x12 / 255.0, green: 0x14 / 255.0, blue: 0x1C / 255.0, alpha: 1)

    /// 强调色（橙色）
    private let accentColor = UIColor(red: 0.96, green: 0.45, blue: 0.16, alpha: 1)

    // MARK: - 子视图

    private var webView: WKWebView!
    private let progressBar = UIProgressView(progressViewStyle: .bar)
    private let spinner = UIActivityIndicatorView(style: .large)
    private var errorView: UIView?

    private var progressObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?

    // MARK: - 生命周期

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = themeColor
        configureWebView()
        layoutViews()
        loadHome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
    }

    // MARK: - 创建 WebView

    private func configureWebView() {
        let config = WKWebViewConfiguration()
        // 默认数据存储是持久的：不清缓存、不删 App，本地存档就不会丢
        config.websiteDataStore = .default()
        // 允许游戏内联播放音视频，且无需用户手势即可自动播放声音
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        // 允许 JS 直接打开窗口（由下方 WKUIDelegate 决定在 App 内打开还是交给 Safari）
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.backgroundColor = themeColor
        webView.backgroundColor = themeColor
        webView.isOpaque = false
        // 支持从屏幕左边缘右滑返回上一页
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = false
        if #available(iOS 16.4, *) {
            // 可用 Mac 的 Safari「开发」菜单检查此 WebView（仅调试用，不影响运行）
            webView.isInspectable = true
        }
        self.webView = webView

        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                self?.updateProgress(webView.estimatedProgress)
            }
        }
        loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async {
                if webView.isLoading {
                    self?.spinner.startAnimating()
                } else {
                    self?.spinner.stopAnimating()
                }
            }
        }
    }

    private func layoutViews() {
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.progressTintColor = accentColor
        progressBar.trackTintColor = .clear
        progressBar.alpha = 0
        view.addSubview(progressBar)

        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = .white
        spinner.hidesWhenStopped = true
        view.addSubview(spinner)

        NSLayoutConstraint.activate([
            // 约束到安全区：网页内容从状态栏下方开始、到 Home 指示条上方结束，
            // 避免顶部的设置齿轮、金币等按钮被 iPhone 状态栏盖住点不到
            webView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),

            progressBar.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
            progressBar.topAnchor.constraint(equalTo: webView.topAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    // MARK: - 加载

    private func loadHome() {
        removeErrorView()
        webView.load(URLRequest(url: homeURL))
    }

    private func updateProgress(_ value: Double) {
        let progress = Float(value)
        progressBar.setProgress(progress, animated: true)
        if progress >= 1 || progress <= 0 {
            UIView.animate(withDuration: 0.25) { self.progressBar.alpha = 0 }
        } else {
            progressBar.alpha = 1
        }
    }

    // MARK: - 加载失败页

    private func showErrorView(message: String) {
        removeErrorView()

        let container = UIView()
        container.backgroundColor = themeColor
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = UILabel()
        titleLabel.text = "无法连接到 Poke'Catch"
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textAlignment = .center

        let detailLabel = UILabel()
        detailLabel.text = message.isEmpty ? "请检查网络连接后重试。" : message
        detailLabel.textColor = UIColor(white: 1, alpha: 0.7)
        detailLabel.font = .systemFont(ofSize: 14)
        detailLabel.numberOfLines = 0
        detailLabel.textAlignment = .center

        let retryButton = UIButton(type: .system)
        retryButton.setTitle("重试", for: .normal)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        retryButton.backgroundColor = accentColor
        retryButton.layer.cornerRadius = 12
        retryButton.contentEdgeInsets = UIEdgeInsets(top: 12, left: 28, bottom: 12, right: 28)
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel, retryButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(stack)
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 36),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -36),
        ])

        errorView = container
        spinner.stopAnimating()
    }

    private func removeErrorView() {
        errorView?.removeFromSuperview()
        errorView = nil
    }

    private func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        // 用户主动取消 / 策略取消的导航不算错误
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }

        spinner.stopAnimating()
        progressBar.alpha = 0
        showErrorView(message: nsError.localizedDescription)
    }

    @objc private func retryTapped() {
        loadHome()
    }

    // MARK: - 摇一摇刷新

    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        guard motion == .motionShake else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    // MARK: - 站外链接

    private func openExternally(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            let safari = SFSafariViewController(url: url)
            safari.preferredControlTintColor = accentColor
            safari.modalPresentationStyle = .pageSheet
            present(safari, animated: true)
        } else {
            // mailto:、tel:、discord: 等交给系统处理
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""

        // iframe、blob:、about:blank 等子框架导航直接放行，不做拦截
        guard navigationAction.targetFrame?.isMainFrame == true else {
            decisionHandler(.allow)
            return
        }

        if scheme == "http" || scheme == "https" {
            let host = url.host?.lowercased() ?? ""
            if isInAppHost(host) {
                decisionHandler(.allow)
            } else {
                // 站外链接（如赞助页、Google 登录等）用应用内 Safari 打开，不离开游戏
                decisionHandler(.cancel)
                openExternally(url)
            }
        } else if UIApplication.shared.canOpenURL(url) {
            // 主框架上的 mailto:、tel:、discord: 等交给系统处理
            decisionHandler(.cancel)
            openExternally(url)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        removeErrorView()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        removeErrorView()
        spinner.stopAnimating()
        progressBar.alpha = 0
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // 系统回收了网页进程（内存不足等），直接重新加载
        webView.reload()
    }
}

// MARK: - WKUIDelegate

extension WebViewController: WKUIDelegate {

    /// 处理 target="_blank" 或 window.open 的新窗口请求
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            let scheme = url.scheme?.lowercased() ?? ""
            let host = url.host?.lowercased() ?? ""
            if (scheme == "http" || scheme == "https") && isInAppHost(host) {
                webView.load(navigationAction.request)
            } else {
                openExternally(url)
            }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = defaultText
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text ?? "")
        })
        present(alert, animated: true)
    }
}