import UIKit
import WebKit
import SafariServices
import UniformTypeIdentifiers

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

    // MARK: - 沉浸模式（隐藏顶部状态栏）

    private static let immersiveDefaultsKey = "immersiveModeEnabled"

    /// 默认开启沉浸模式（隐藏状态栏）；可在摇一摇菜单里切换
    private var isImmersiveMode: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.immersiveDefaultsKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.immersiveDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.immersiveDefaultsKey)
            setNeedsStatusBarAppearanceUpdate()
            // 状态栏显隐会改变安全区，重新布局让网页内容跟着上下移动
            UIView.animate(withDuration: 0.2) { self.view.layoutIfNeeded() }
        }
    }

    override var prefersStatusBarHidden: Bool { isImmersiveMode }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = themeColor
        // 屏幕常亮：玩的时候不自动锁屏（锁屏会导致网页挂机中断）
        UIApplication.shared.isIdleTimerDisabled = true
        configureWebView()
        layoutViews()
        setupDpsBadge()
        loadHome()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        clampDpsBadge()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
        becomeFirstResponder()
        startAutoSnapshotTimer()
        startGuardWatch()
    }

    /// 每 3 分钟自动存一份存档快照，掉线重连 / 网页重载把它顶回旧进度时还能捞回来
    private func startAutoSnapshotTimer() {
        guard autoSnapshotTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.errorView == nil, self.webView.url != nil else { return }
            self.takeSnapshot(auto: true)
        }
        autoSnapshotTimer = timer
    }

    deinit {
        autoSnapshotTimer?.invalidate()
        guardTimer?.invalidate()
    }

    /// 重载页面前先悄悄存一份，避免刷新把云同步/存档状态冲掉
    private func backupThenReload() {
        takeSnapshot(auto: true) { [weak self] in
            guard let self = self else { return }
            if self.webView.url == nil {
                self.loadHome()
            } else {
                self.webView.reload()
            }
        }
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
        // 实时 DPS 悬浮窗：注入只读统计脚本（只数战斗飘字里的伤害数字，不改游戏任何数据）
        config.userContentController.add(WeakScriptMessageHandler(self), name: "dpsMeter")
        config.userContentController.addUserScript(
            WKUserScript(source: Self.dpsMeterScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        // 存档守卫：抢先挂钩 localStorage，游戏云同步想清档/用旧档覆盖时先把原档留一份在壳里
        config.userContentController.addUserScript(
            WKUserScript(source: Self.saveGuardScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.backgroundColor = themeColor
        webView.backgroundColor = themeColor
        webView.isOpaque = false
        // 防误触：关闭「屏幕左边缘右滑返回上一页」手势（战斗中容易滑一下退出去）
        webView.allowsBackForwardNavigationGestures = false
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
        takeSnapshot(auto: true) { [weak self] in
            self?.loadHome()
        }
    }

    // MARK: - 摇一摇快捷菜单（刷新 / 存档快照）

    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        guard motion == .motionShake else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        showShakeMenu()
    }

    private func showShakeMenu() {
        guard presentedViewController == nil else { return }

        let sheet = UIAlertController(title: nil, message: "摇一摇快捷菜单", preferredStyle: .actionSheet)

        sheet.addAction(UIAlertAction(title: "保存存档快照", style: .default) { [weak self] _ in
            self?.takeSnapshot()
        })

        let snapshots = loadSnapshots()
        let restore = UIAlertAction(
            title: snapshots.isEmpty ? "恢复存档快照（暂无快照）" : "恢复存档快照（\(snapshots.count) 个）",
            style: .default
        ) { [weak self] _ in
            self?.showRestorePicker()
        }
        restore.isEnabled = !snapshots.isEmpty
        sheet.addAction(restore)

        sheet.addAction(UIAlertAction(title: "用壳内备份恢复（存档守卫）", style: .default) { [weak self] _ in
            self?.restoreGuardBackup()
        })

        sheet.addAction(UIAlertAction(title: "从游戏损坏备份恢复", style: .default) { [weak self] _ in
            self?.restoreUnreadableBackup()
        })

        sheet.addAction(UIAlertAction(title: "导入存档（从文件）…", style: .default) { [weak self] _ in
            self?.importSaveFromFile()
        })

        sheet.addAction(UIAlertAction(title: "导出存档到文件…", style: .default) { [weak self] _ in
            self?.exportSaveToFile()
        })

        sheet.addAction(UIAlertAction(title: isImmersiveMode ? "显示状态栏（关闭沉浸模式）" : "隐藏状态栏（开启沉浸模式）", style: .default) { [weak self] _ in
            guard let self = self else { return }
            self.isImmersiveMode.toggle()
            self.showToast(self.isImmersiveMode ? "已开启沉浸模式：已隐藏状态栏" : "已关闭沉浸模式：已显示状态栏")
        })

        sheet.addAction(UIAlertAction(title: "刷新页面（会先自动备份存档）", style: .default) { [weak self] _ in
            self?.backupThenReload()
        })

        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }


    /// 存档守卫脚本（注入在最前面）：
    /// 游戏云同步在重连/换设备时会把本地 `gachamon-save-v1` 删掉或覆盖成旧档（这就是「第六章变回第一章」的根源），
    /// 这里劫持 Storage.prototype 的 setItem / removeItem，在清档或降级覆盖之前把原档存进 `pcShellBak`（保留章节最高的几份）。
    /// 只做本机备份，不改游戏数据本身。
    private static let saveGuardScript = #"""
    (function(){
      if (window.__pcSaveGuard) return;
      window.__pcSaveGuard = 1;
      var KEY = 'gachamon-save-v1', BAK = 'pcShellBak', MAX = 8;
      function parse(v){
        try{
          var o = JSON.parse(v);
          var a = o && o.adv;
          if(!a) return null;
          var c = typeof a.chapter === 'number' ? a.chapter : -1;
          var u = typeof a.unlocked === 'number' ? a.unlocked : c;
          if(c < 0) return null;
          return {c: c, u: u};
        }catch(e){ return null; }
      }
      var P = Storage.prototype;
      var origSet = P.setItem, origGet = P.getItem, origRemove = P.removeItem;
      function list(){
        try{ var l = JSON.parse(origGet.call(localStorage, BAK) || '[]'); return l && l.length ? l : []; }catch(e){ return []; }
      }
      function keep(v, why){
        try{
          if(typeof v !== 'string' || v.length < 200) return;
          var p = parse(v);
          if(!p) return;
          var l = list().filter(function(it){ return it && it.v !== v; });
          if(l.length && l[0].c === p.c && l[0].u === p.u && Date.now() - (l[0].t || 0) < 120000) return;
          l.unshift({t: Date.now(), c: p.c, u: p.u, why: why || '', v: v});
          l.sort(function(a, b){ return ((b.u - a.u) || (b.c - a.c) || (b.t - a.t)); });
          if(l.length > MAX) l = l.slice(0, MAX);
          origSet.call(localStorage, BAK, JSON.stringify(l));
        }catch(e){}
      }
      P.setItem = function(k, v){
        try{
          if(k === KEY && typeof v === 'string'){
            var old = origGet.call(this, k);
            var po = parse(old), pn = parse(v);
            if(old && old !== v && po && pn && (po.u > pn.u || po.c > pn.c)) keep(old, 'overwrite');
          }
        }catch(e){}
        return origSet.call(this, k, v);
      };
      P.removeItem = function(k){
        try{
          if(k === KEY){
            var old = origGet.call(this, k);
            if(old) keep(old, 'remove');
          }
        }catch(e){}
        return origRemove.call(this, k);
      };
      function grab(){
        try{
          var v = origGet.call(localStorage, KEY);
          if(v) keep(v, 'auto');
        }catch(e){}
      }
      function best(){
        var l = list();
        for(var i = 0; i < l.length; i++){ if(l[i] && typeof l[i].v === 'string') return l[i]; }
        return null;
      }
      window.__pcSaveGuardInfo = function(){
        try{
          var p = parse(origGet.call(localStorage, KEY));
          var b = best();
          return JSON.stringify({
            cur: p ? {c: p.c, u: p.u} : null,
            best: b ? {c: b.c, u: b.u, t: b.t, why: b.why || ''} : null,
            n: list().length
          });
        }catch(e){ return ''; }
      };
      window.__pcSaveGuardRestore = function(){
        var b = best();
        if(!b) return 'none';
        try{
          var cur = origGet.call(localStorage, KEY);
          if(cur) keep(cur, 'before-restore');
          origSet.call(localStorage, KEY, b.v);
          return 'ok';
        }catch(e){ return 'err'; }
      };
      grab();
      document.addEventListener('visibilitychange', function(){ if(document.hidden) grab(); });
      setInterval(grab, 60000);
    })();
    """#

    // MARK: - 存档回退提示

    private var hasShownGuardAlert = false
    private var guardTimer: Timer?
    private var lastSeenChapter = -1

    private func startGuardWatch() {
        guard guardTimer == nil else { return }
        guardTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.pollGuard(autoRecoverCheck: true)
        }
    }

    /// 读存档守卫的当前状态；inPage 为真时，章节比上一轮更早就当场弹窗（不用等重载）
    private func pollGuard(autoRecoverCheck: Bool) {
        let js = "window.__pcSaveGuardInfo?window.__pcSaveGuardInfo():''"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self, let json = result as? String, !json.isEmpty,
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            let cur = (obj["cur"] as? [String: Any])?["c"] as? NSNumber
            let curChapter = cur?.intValue ?? -1
            if curChapter >= 0 {
                if self.lastSeenChapter >= 0, curChapter < self.lastSeenChapter, !self.hasShownGuardAlert {
                    self.offerGuardRestore(current: curChapter, reason: "打着打着章节从第 \(self.lastSeenChapter + 1) 章变成了第 \(curChapter + 1) 章")
                }
                self.lastSeenChapter = max(self.lastSeenChapter, curChapter)
            }
            guard autoRecoverCheck, !self.hasShownGuardAlert,
                  let best = obj["best"] as? [String: Any],
                  let bestChapter = (best["c"] as? NSNumber)?.intValue,
                  curChapter >= 0, bestChapter > curChapter
            else { return }
            self.offerGuardRestore(current: curChapter, reason: "当前存档在第 \(curChapter + 1) 章，壳里留着一份第 \(bestChapter + 1) 章的备份")
        }
    }

    private func offerGuardRestore(current: Int, reason: String) {
        guard !hasShownGuardAlert, presentedViewController == nil else { return }
        hasShownGuardAlert = true
        let alert = UIAlertController(
            title: "存档进度被退回去了",
            message: reason + "。要用壳里的备份恢复吗？（只覆盖本地存档，不改游戏数据）",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "用备份恢复", style: .default) { [weak self] _ in
            self?.restoreGuardBackup()
        })
        // 拒绝后本次启动不再打扰，需要时摇一摇里手动恢复
        alert.addAction(UIAlertAction(title: "先不用", style: .cancel))
        present(alert, animated: true)
    }

    private func restoreGuardBackup() {
        let js = "window.__pcSaveGuardRestore?window.__pcSaveGuardRestore():'none'"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self else { return }
            if (result as? String) == "ok" {
                self.lastSeenChapter = -1
                self.showToast("已用壳内备份覆盖存档，正在重新加载…")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.webView.reload() }
            } else {
                self.showToast("没有可用的壳内备份")
            }
        }
    }

    // MARK: - 存档快照（时间机器）

    /// 一条本地存档快照：抓取当时页面 localStorage 里的全部键值（游戏存档、设置都在里面）
    private struct Snapshot: Codable {
        let id: UUID
        let date: Date
        let entries: [String: String]
    }

    /// 最多保留多少条快照（超出自动删最旧的）
    private static let snapshotLimit = 10

    private var autoSnapshotTimer: Timer?

    private static let snapshotDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private var snapshotStoreURL: URL {
        let fm = FileManager.default
        let dir = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        return dir.appendingPathComponent("PokeCatchSnapshots.json")
    }

    private func loadSnapshots() -> [Snapshot] {
        guard let data = try? Data(contentsOf: snapshotStoreURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([Snapshot].self, from: data)) ?? []
    }

    private func saveSnapshots(_ snapshots: [Snapshot]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshots) else { return }
        try? data.write(to: snapshotStoreURL, options: [.atomic])
    }

    /// 读出当前页面 localStorage 的全部键值
    private func captureLocalStorage(completion: @escaping ([String: String]?) -> Void) {
        let js = "(function(){try{var o={};for(var i=0;i<localStorage.length;i++){var k=localStorage.key(i);o[k]=String(localStorage.getItem(k));}return JSON.stringify(o);}catch(e){return null;}})()"
        webView.evaluateJavaScript(js) { result, _ in
            guard
                let json = result as? String,
                let data = json.data(using: .utf8),
                let dict = try? JSONDecoder().decode([String: String].self, from: data)
            else {
                completion(nil)
                return
            }
            completion(dict)
        }
    }

    /// 用快照内容覆盖当前页面的 localStorage
    private func applyLocalStorage(_ entries: [String: String], completion: @escaping (Bool) -> Void) {
        guard
            let data = try? JSONEncoder().encode(entries),
            let json = String(data: data, encoding: .utf8),
            let literalData = try? JSONSerialization.data(withJSONObject: json, options: [.fragmentsAllowed]),
            let literal = String(data: literalData, encoding: .utf8)
        else {
            completion(false)
            return
        }
        let js = "(function(){try{var d=\(literal);var ks=[];for(var i=0;i<localStorage.length;i++){ks.push(localStorage.key(i));}ks.forEach(function(k){localStorage.removeItem(k);});Object.keys(d).forEach(function(k){localStorage.setItem(k,d[k]);});return 'ok';}catch(e){return 'err';}})()"
        webView.evaluateJavaScript(js) { result, _ in
            completion((result as? String) == "ok")
        }
    }

    private func takeSnapshot(auto: Bool = false, completion: (() -> Void)? = nil) {
        captureLocalStorage { [weak self] entries in
            guard let self = self else { completion?(); return }
            guard let entries = entries else {
                if !auto { self.showToast("读取存档失败：页面还没加载好，稍后再试") }
                completion?()
                return
            }
            guard !entries.isEmpty else {
                if !auto { self.showToast("当前没有可保存的存档（进游戏玩一会儿再试）") }
                completion?()
                return
            }
            var snapshots = self.loadSnapshots()
            // 和最近一份完全一样就不重复占位
            if let latest = snapshots.first, latest.entries == entries {
                if !auto {
                    let time = Self.snapshotDateFormatter.string(from: latest.date)
                    self.showToast("当前进度和 \(time) 的快照一致，没有新增")
                }
                completion?()
                return
            }
            snapshots.insert(Snapshot(id: UUID(), date: Date(), entries: entries), at: 0)
            if snapshots.count > Self.snapshotLimit {
                snapshots = Array(snapshots.prefix(Self.snapshotLimit))
            }
            self.saveSnapshots(snapshots)
            if !auto {
                let time = Self.snapshotDateFormatter.string(from: Date())
                self.showToast("已保存存档快照（\(time)），共 \(snapshots.count) 个，最多保留 \(Self.snapshotLimit) 个")
            }
            self.updateChapterWatch(notifyRegression: false)
            completion?()
        }
    }

    /// 记住到过的最高章节；如果页面上显示的章节比记下来的更早，说明进度被顶回去了（常见于掉线重连）
    private func updateChapterWatch(notifyRegression: Bool) {
        let js = "(function(){try{var t=document.body.innerText||'';var m=t.match(/第\\s*(\\d+)\\s*章/);return m?parseInt(m[1],10):0;}catch(e){return 0;}})()"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self, let cur = result as? NSNumber, cur.intValue > 0 else { return }
            let key = "pcLastSeenChapter"
            let last = UserDefaults.standard.integer(forKey: key)
            if cur.intValue > last {
                UserDefaults.standard.set(cur.intValue, forKey: key)
            } else if cur.intValue < last && notifyRegression {
                self.showToast("进度好像回到第 \(cur.intValue) 章了（之前到第 \(last) 章）。摇一摇 → 恢复存档快照 可以找回")
            }
        }
    }

    /// 游戏读档失败时会把原档改名成 gachamon-save-v1.unreadable 并从第 1 章重新开始，这里把它捞回来
    private func checkUnreadableSave() {
        let js = "localStorage.getItem('gachamon-save-v1.unreadable')?'1':'0'"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self, (result as? String) == "1" else { return }
            self.showToast("上次存档读取失败，游戏留了损坏备份。摇一摇 → 从游戏损坏备份恢复")
        }
    }

    private func restoreUnreadableBackup() {
        takeSnapshot(auto: true) { [weak self] in
            guard let self = self else { return }
            let js = "(function(){try{var u=localStorage.getItem('gachamon-save-v1.unreadable');if(!u)return 'none';localStorage.setItem('gachamon-save-v1',u);localStorage.removeItem('gachamon-save-v1.unreadable');return 'ok';}catch(e){return 'err';}})()"
            self.webView.evaluateJavaScript(js) { result, _ in
                if (result as? String) == "ok" {
                    self.showToast("已用损坏备份覆盖存档，正在重新加载…")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.webView.reload() }
                } else {
                    self.showToast("没有找到损坏备份（可能已经清掉了）")
                }
            }
        }
    }

    private func showRestorePicker() {
        let snapshots = loadSnapshots()
        guard !snapshots.isEmpty else { return }

        let sheet = UIAlertController(
            title: "选择要恢复的快照",
            message: "恢复前会先把当前进度自动备份一次",
            preferredStyle: .actionSheet
        )

        for snapshot in snapshots {
            let time = Self.snapshotDateFormatter.string(from: snapshot.date)
            let title = "\(time) · \(snapshot.entries.count) 项数据"
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.confirmRestore(snapshot)
            })
        }

        sheet.addAction(UIAlertAction(title: "删除全部快照", style: .destructive) { [weak self] _ in
            self?.saveSnapshots([])
            self?.showToast("已删除全部快照")
        })
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))

        if let pop = sheet.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    private func confirmRestore(_ snapshot: Snapshot) {
        let time = Self.snapshotDateFormatter.string(from: snapshot.date)
        let alert = UIAlertController(
            title: "恢复到 \(time) 的快照？",
            message: "当前进度会先自动备份成一条新快照，然后页面会刷新。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "恢复", style: .destructive) { [weak self] _ in
            self?.restore(snapshot)
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func restore(_ snapshot: Snapshot) {
        let time = Self.snapshotDateFormatter.string(from: snapshot.date)
        restoreEntries(snapshot.entries, toastText: "已恢复到 \(time) 的存档")
    }

    /// 用任意一组 localStorage 键值覆盖当前进度（快照恢复 / 文件导入共用；覆盖前先自动备份当前进度）
    private func restoreEntries(_ entries: [String: String], toastText: String) {
        captureLocalStorage { [weak self] current in
            guard let self = self else { return }
            // 恢复前先把当前进度自动备份一条，防止点错还能吃「后悔药」
            var snapshots = self.loadSnapshots()
            if let current = current, !current.isEmpty {
                snapshots.insert(Snapshot(id: UUID(), date: Date(), entries: current), at: 0)
                if snapshots.count > Self.snapshotLimit {
                    snapshots = Array(snapshots.prefix(Self.snapshotLimit))
                }
                self.saveSnapshots(snapshots)
            }
            self.applyLocalStorage(entries) { ok in
                DispatchQueue.main.async {
                    if ok {
                        self.loadHome()
                        self.showToast(toastText)
                    } else {
                        self.showToast("恢复失败：页面还没加载好，稍后再试")
                    }
                }
            }
        }
    }

    // MARK: - 存档文件导入 / 导出

    /// 导出文件的内容格式（和快照一样，核心是 localStorage 的全部键值）
    private struct SaveExport: Codable {
        let app: String
        let type: String
        let version: Int
        let exportedAt: Date
        let entries: [String: String]
    }

    /// 把当前存档导出成 JSON 文件，用系统分享面板存到「文件」/ 发微信 / 发电脑
    private func exportSaveToFile() {
        captureLocalStorage { [weak self] entries in
            guard let self = self else { return }
            guard let entries = entries else {
                self.showToast("读取存档失败：页面还没加载好，稍后再试")
                return
            }
            guard !entries.isEmpty else {
                self.showToast("当前没有可导出的存档（进游戏玩一会儿再试）")
                return
            }
            DispatchQueue.main.async {
                let payload = SaveExport(app: "PokeCatch", type: "pokecatch-save", version: 1, exportedAt: Date(), entries: entries)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                guard let data = try? encoder.encode(payload) else {
                    self.showToast("导出失败：生成文件出错")
                    return
                }
                let df = DateFormatter()
                df.dateFormat = "yyyyMMdd_HHmmss"
                let name = "PokeCatch存档_\(df.string(from: Date())).json"
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    self.showToast("导出失败：写文件出错")
                    return
                }
                let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                if let pop = share.popoverPresentationController {
                    pop.sourceView = self.view
                    pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
                }
                self.present(share, animated: true)
            }
        }
    }

    /// 打开系统「文件」选择器，选一个之前导出的存档 JSON 导入
    private func importSaveFromFile() {
        guard presentedViewController == nil else { return }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json, .plainText, .data], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    private func handleImportedSave(at url: URL) {
        let needStop = url.startAccessingSecurityScopedResource()
        defer { if needStop { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let entries = Self.parseSaveEntries(from: data) else {
            showToast("导入失败：这不是本 App 导出的存档文件（或文件已损坏）")
            return
        }
        let alert = UIAlertController(
            title: "导入这个存档？",
            message: "文件里有 \(entries.count) 项数据。导入会覆盖当前进度（覆盖前会自动把当前进度备份成一条快照）。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "导入并覆盖", style: .destructive) { [weak self] _ in
            self?.restoreEntries(entries, toastText: "已导入存档文件并生效")
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    /// 能识别三种格式：① 本 App 导出的存档文件（{app,type,entries}）② 快照（{id,date,entries} 或数组）③ 直接是 localStorage 键值字典
    private static func parseSaveEntries(from data: Data) -> [String: String]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let arr = obj as? [[String: Any]] {
            for item in arr {
                if let entries = entriesFromDict(item) { return entries }
            }
            return nil
        }
        if let dict = obj as? [String: Any] {
            return entriesFromDict(dict)
        }
        return nil
    }

    private static func entriesFromDict(_ dict: [String: Any]) -> [String: String]? {
        if let entries = dict["entries"] as? [String: String], !entries.isEmpty { return entries }
        if let anyEntries = dict["entries"] as? [String: Any] {
            var out: [String: String] = [:]
            for (k, v) in anyEntries { if let sv = v as? String { out[k] = sv } }
            if !out.isEmpty { return out }
        }
        // 直接就是 localStorage 键值字典：要求所有值都是字符串
        var out: [String: String] = [:]
        for (k, v) in dict { if let sv = v as? String { out[k] = sv } }
        if !out.isEmpty && out.count == dict.count { return out }
        return nil
    }

    // MARK: - 轻提示（Toast）

    private func showToast(_ text: String) {
        let container = UIView()
        container.backgroundColor = UIColor(white: 0.08, alpha: 0.92)
        container.layer.cornerRadius = 12
        container.layer.borderWidth = 1
        container.layer.borderColor = accentColor.withAlphaComponent(0.6).cgColor
        container.translatesAutoresizingMaskIntoConstraints = false
        container.isUserInteractionEnabled = false
        container.alpha = 0

        let label = UILabel()
        label.text = text
        label.textColor = .white
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(label)
        view.addSubview(container)

        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),

            container.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            container.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            container.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            container.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -80),
        ])

        UIView.animate(withDuration: 0.2) { container.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            UIView.animate(withDuration: 0.3, animations: { container.alpha = 0 }) { _ in
                container.removeFromSuperview()
            }
        }
    }

    // MARK: - 实时 DPS 悬浮窗（App 外壳叠加层，只读统计）

    /// 注入到网页里的只读脚本：
    /// 观察战斗飘字（#arena-fx 里的 .dmg 数字），判断数字飘在敌方身上就记成我方造成的伤害，
    /// 每 0.5 秒把「最近 10 秒 DPS + 本次战斗累计伤害」通过 messageHandlers.dpsMeter 发给原生层显示。
    /// 脚本只读取页面上的数字，不修改、不发送任何游戏数据。
    private static let dpsMeterScript = #"""
    (function(){
      if (window.__pcDpsMeterInstalled) return;
      window.__pcDpsMeterInstalled = true;
      var events = [];          // 最近 10 秒内的伤害飘字 {t,d}
      var total = 0;
      var lastActivity = 0;
      var lastPost = 0;
      var lastPostedKey = "";
      var lastBattleLogHtml = "";
      var allyMoves = [];       // 我方最近用过的招式（胶囊第二行显示）
      var levelRecords = {};    // 本关累计：key = 名字\u0001招式 -> {n,m,d}
      var latestCast = null;    // 最近一次我方出招 {n,m,t}：后续飘字都算到它头上
      var loose = 0;            // 没能归属到任何招式的伤害（仍计入 DPS）
      var pending = [];         // 等日志追上的飘字 {v,t}
      var castCount = 0;        // 本关记录到的我方出招次数
      var dmgMap = new Map();   // 飘字节点 -> 上次读到的文字（节点可能被游戏复用）
      var sawEnemyThisBattle = false;
      var noEnemySince = 0;
      var battleOver = false;
      var levelStart = 0;       // 本关第一次造成伤害的时间（用于开局 DPS 不被 10 秒窗口稀释）
      var peakDps = 0;          // 本关峰值 DPS
      var IDLE_RESET_MS = 20000;
      var WINDOW_MS = 10000;
      var MAX_RECORDS = 10;
      var HISTORY_MAX = 10;
      var history = [];         // 最近 10 关的战绩（新的在前，用来横向对比）
      var runArchived = false;  // 本关是否已经记进历史
      var ATTACH_MS = 15000;    // 飘字最远能归属到多久之前的出招
      var LOG_LAG_MS = 240;     // 飘字等多久再归属（让战斗日志先写出来）

      function now(){ return Date.now(); }

      function parseNum(txt){
        if (!txt) return 0;
        var cleaned = String(txt).replace(/[^0-9]/g, '');
        return cleaned ? parseInt(cleaned, 10) : 0;
      }

      function stripTags(s){
        return String(s == null ? '' : s).replace(/<[^>]*>/g, '');
      }

      // 飘字的 left/top 是相对 #arena-fx 的，所以敌人中心也按同一个坐标框算
      function enemyCenter(){
        try {
          var fx = document.querySelector('#arena-fx');
          var enemy = document.querySelector('#enemy-slot .enemy:not(.fxclone)') || document.querySelector('#enemy-slot');
          if (!enemy) return null;
          var arena = document.querySelector('#arena');
          var frame = fx || arena;
          var f = (frame && frame.getBoundingClientRect) ? frame.getBoundingClientRect() : { left: 0, top: 0 };
          var e = enemy.getBoundingClientRect();
          if (!e.width && !e.height) return null;
          return {
            x: e.left - f.left + e.width / 2,
            y: e.top - f.top + e.height / 2,
            r: Math.max(220, e.width * 1.6)
          };
        } catch (err) { return null; }
      }

      function isDealtToEnemy(node){
        try {
          var c = enemyCenter();
          if (!c) return true;
          var x = parseFloat(node.style.left);
          var y = parseFloat(node.style.top);
          if (isNaN(x) || isNaN(y)) return true;
          var dx = x - c.x;
          var dy = y - c.y;
          return (dx * dx + dy * dy) <= c.r * c.r;
        } catch (err) { return true; }
      }

      // ---- 历史战绩：每过一关把这一关的结果存一条，最多留 10 条 ----
      function loadHistory(){
        try {
          var raw = localStorage.getItem('pcDpsHistory');
          if (!raw) return;
          var arr = JSON.parse(raw);
          if (arr && arr.length) history = arr.slice(0, HISTORY_MAX);
        } catch (err) {}
      }

      function saveHistory(){
        try { localStorage.setItem('pcDpsHistory', JSON.stringify(history.slice(0, HISTORY_MAX))); } catch (err) {}
      }

      function archiveRun(){
        try {
          if (runArchived) return;
          var rec = recordsSummary();
          if (!rec.total) return;
          var top = rec.list.length ? rec.list[0] : null;
          history.unshift({
            t: now(), total: rec.total, peak: peakDps, casts: castCount,
            n: top ? top[0] : '', d: top ? top[1] : 0, cnt: rec.count
          });
          if (history.length > HISTORY_MAX) history = history.slice(0, HISTORY_MAX);
          runArchived = true;
          saveHistory();
        } catch (err) {}
      }

      function resetLevelAll(){
        runArchived = false;
        levelRecords = {};
        latestCast = null;
        pending = [];
        loose = 0;
        castCount = 0;
        levelStart = 0;
        peakDps = 0;
        lastPostedKey = "";
      }

      // 清掉「最近 10 秒窗口」的 DPS/累计（过关时与明细一起归零）
      function resetDpsWindow(){
        events = [];
        total = 0;
      }

      function addToRecords(n, m, v){
        var key = n + '\u0001' + m;
        var r = levelRecords[key];
        if (!r) r = levelRecords[key] = { n: n, m: m, d: 0 };
        r.d += v;
      }

      // 飘字先排队 ~240ms：这游戏的伤害数字常常比战斗日志先出现，
      // 等日志写下「谁使出了什么」，再把这批伤害算到那只宝可梦的那个招式上。
      function flushPending(){
        if (!pending.length) return;
        var t = now();
        var rest = [];
        for (var i = 0; i < pending.length; i++) {
          var p = pending[i];
          if ((t - p.t) < LOG_LAG_MS) { rest.push(p); continue; }
          if (latestCast && (p.t - latestCast.t) >= -600 && (p.t - latestCast.t) <= ATTACH_MS) {
            addToRecords(latestCast.n, latestCast.m, p.v);
          } else {
            loose += p.v;
          }
        }
        pending = rest;
      }

      function countDmg(v){
        var t = now();
        if (lastActivity && (t - lastActivity) > IDLE_RESET_MS) { resetDpsWindow(); allyMoves = []; }
        if (!levelStart) levelStart = t;
        lastActivity = t;
        total += v;
        events.push({ t: t, d: v });
        pending.push({ v: v, t: t });
        if (pending.length > 240) pending = pending.slice(-240);
        var cut = t - WINDOW_MS - 5000;
        while (events.length && events[0].t < cut) events.shift();
        flushPending();
      }

      // 同一个飘字节点可能被游戏反复复用（改文字而不是新建），
      // 所以按「节点 + 文字」判断，文字变了就当一次新的伤害。
      function considerDmg(node){
        try {
          if (!node || node.nodeType !== 1) return;
          if (!node.classList || !node.classList.contains('dmg')) return;
          var txt = node.textContent || '';
          if (!txt || !/[0-9]/.test(txt)) return;
          if (dmgMap.get(node) === txt) return;
          dmgMap.set(node, txt);
          var v = parseNum(txt);
          if (!v) return;
          if (!isDealtToEnemy(node)) return;
          countDmg(v);
        } catch (err) {}
      }

      function scanDmg(){
        try {
          var fx = document.querySelector('#arena-fx');
          if (!fx || !fx.querySelectorAll) return;
          var nodes = fx.querySelectorAll('.dmg');
          for (var i = 0; i < nodes.length; i++) considerDmg(nodes[i]);
          if (dmgMap.size > 400) {
            var keep = [];
            for (var j = 0; j < nodes.length; j++) keep.push(nodes[j]);
            dmgMap.forEach(function(val, key){
              if (keep.indexOf(key) < 0 && (!key.isConnected)) dmgMap.delete(key);
            });
          }
        } catch (err) {}
      }

      function registerCast(attacker, moveName){
        var t = now();
        if (lastActivity && (t - lastActivity) > IDLE_RESET_MS) { resetDpsWindow(); allyMoves = []; }
        // 上一关打完（敌人消失了一会儿）：新一关的第一招 -> 明细与 DPS 一起归零
        if (battleOver) {
          flushPending();
          archiveRun();
          resetLevelAll();
          resetDpsWindow();
          battleOver = false;
          sawEnemyThisBattle = false;
        }
        latestCast = { n: attacker, m: moveName, t: t };
        castCount++;
        allyMoves.push({ name: moveName, t: t });
        while (allyMoves.length && (t - allyMoves[0].t) > 12000) allyMoves.shift();
        if (allyMoves.length > 30) allyMoves = allyMoves.slice(-30);
      }

      // 战斗日志模板（中文/法语）：{我方宝可梦}使出了 <b>招式</b>！
      // 也有不带加粗的写法：「{名} utilise {招式} !」，两种都认。
      // 「通过了第N层！」「你打败了X！」「挑战结束！」等是过关提示 -> 明细归零。
      function handleLogHtml(html){
        try {
          if (html == null) return;
          html = String(html);
          if (html === lastBattleLogHtml) return;
          lastBattleLogHtml = html;
          if (!html) return;
          var txt = stripTags(html);
          if (/(通过了第|franchi|挑战结束|Fin de la run|你打败了|Tu as battu|通关|battue)/i.test(txt)) {
            flushPending();
            archiveRun();
            resetLevelAll();
            resetDpsWindow();
            return;
          }
          if (/野生的|野生|对手的|敌方|敌人|sauvage|ennemi/i.test(txt)) return;
          var attacker = '';
          var moveName = '';
          // 招式名是这句里最后一段加粗（有的版本会把宝可梦名字也加粗）
          var bolds = html.match(/<b[^>]*>([^<]{1,40})<\/b>/gi) || [];
          if (bolds.length) {
            var lastBold = bolds[bolds.length - 1];
            var lastAt = html.lastIndexOf(lastBold);
            moveName = stripTags(lastBold).trim();
            var head = stripTags(html.slice(0, lastAt < 0 ? 0 : lastAt)).trim();
            var hm = head.match(/^(.{1,28}?)\s*(?:使出了|使用了|utilise)\s*$/);
            if (hm) attacker = hm[1].trim();
            else attacker = head.replace(/(使出了|使用了|utilise)/g, '').trim();
          }
          if (!attacker || !moveName) {
            var fm = txt.match(/^\s*(.{1,28}?)\s*(?:使出了|使用了|utilise)\s*(.{1,40}?)\s*[！!]/);
            if (fm) {
              if (!attacker) attacker = fm[1].trim();
              if (!moveName) moveName = fm[2].trim();
            }
          }
          if (!attacker || !moveName) return;
          if (attacker.length > 30 || moveName.length > 40) return;
          registerCast(attacker, moveName);
        } catch (err) {}
      }

      // #battle-log 是整段 innerHTML 替换的：直接接管 setter，
      // 连续快速出招时每一句日志都能拿到（MutationObserver 会被合并、丢中间几句）。
      function hookLogElement(){
        try {
          var el = document.querySelector('#battle-log');
          if (!el) return false;
          if (el.__pcLogHooked) return true;
          var desc = Object.getOwnPropertyDescriptor(Element.prototype, 'innerHTML');
          if (!desc || !desc.set || !desc.get) return false;
          Object.defineProperty(el, 'innerHTML', {
            configurable: true,
            enumerable: false,
            get: function(){ return desc.get.call(el); },
            set: function(v){
              desc.set.call(el, v);
              try { handleLogHtml(v); } catch (err) {}
            }
          });
          el.__pcLogHooked = true;
          return true;
        } catch (err) { return false; }
      }

      function pollLog(){
        try {
          var el = document.querySelector('#battle-log');
          if (!el) return;
          if (!el.__pcLogHooked) { if (!hookLogElement()) handleLogHtml(el.innerHTML); return; }
          handleLogHtml(el.innerHTML);
        } catch (err) {}
      }

      function checkBattle(){
        try {
          var hasEnemy = !!document.querySelector('#enemy-slot .enemy:not(.fxclone)');
          if (hasEnemy) {
            sawEnemyThisBattle = true;
            noEnemySince = 0;
            battleOver = false;
          } else if (sawEnemyThisBattle) {
            if (!noEnemySince) noEnemySince = now();
            else if ((now() - noEnemySince) > 1500) battleOver = true;
          }
        } catch (err) {}
      }

      // 按「宠物名字」合并：同一只宝可梦的所有招式输出加在一起，招式明细附在后面
      function recordsSummary(){
        var byName = {};
        function addTo(n, m, d){
          if (!d) return;
          if (!byName[n]) byName[n] = { n: n, d: 0, mv: {} };
          byName[n].d += d;
          byName[n].mv[m] = (byName[n].mv[m] || 0) + d;
        }
        var k;
        for (k in levelRecords) {
          if (!Object.prototype.hasOwnProperty.call(levelRecords, k)) continue;
          var r = levelRecords[k];
          addTo(r.n, r.m, r.d);
        }
        var arr = [];
        for (k in byName) if (Object.prototype.hasOwnProperty.call(byName, k)) arr.push(byName[k]);
        arr.sort(function(a, b){ return b.d - a.d; });
        var allTotal = 0;
        for (var j = 0; j < arr.length; j++) allTotal += arr[j].d;
        var top = arr.slice(0, MAX_RECORDS);
        var out = [];
        for (var i = 0; i < top.length; i++) {
          var item = top[i];
          var mvs = [];
          for (var mk in item.mv) if (Object.prototype.hasOwnProperty.call(item.mv, mk)) mvs.push([mk, item.mv[mk]]);
          mvs.sort(function(x, y){ return y[1] - x[1]; });
          out.push([item.n, item.d, mvs]);
        }
        return { list: out, total: allTotal, count: arr.length };
      }

      function snapshot(){
        var t = now();
        var cut = t - WINDOW_MS;
        var sum = 0;
        for (var i = 0; i < events.length; i++) { if (events[i].t >= cut) sum += events[i].d; }
        var active = total > 0 && (t - lastActivity) <= 12000;
        // 开局不足 10 秒时按实际经过时长算，不拿 10 秒去稀释
        var span = WINDOW_MS;
        if (levelStart && (t - levelStart) < WINDOW_MS) span = Math.max(1000, t - levelStart);
        var dpsNow = active ? Math.round(sum / (span / 1000)) : 0;
        if (dpsNow > peakDps) peakDps = dpsNow;
        var moves = [];
        for (var k = allyMoves.length - 1; k >= 0 && moves.length < 3; k--) {
          if ((t - allyMoves[k].t) <= 12000 && moves.indexOf(allyMoves[k].name) < 0) moves.push(allyMoves[k].name);
        }
        var rec = recordsSummary();
        var hist = [];
        for (var h = 0; h < history.length && h < HISTORY_MAX; h++) {
          var it = history[h];
          hist.push([it.t, it.total, it.peak, it.casts, it.n, it.d]);
        }
        return { dps: dpsNow, total: active ? total : 0, active: active, moves: moves, records: rec.list, recTotal: rec.total, recCount: rec.count, peak: peakDps, loose: loose, casts: castCount, history: hist };
      }

      function post(force){
        try {
          var t = now();
          if (!force && (t - lastPost) < 450) return;
          lastPost = t;
          var s = snapshot();
          var key = s.dps + '|' + s.total + '|' + (s.active ? 1 : 0) + '|' + s.moves.join(',') + '|' + JSON.stringify(s.records) + '|' + s.recTotal + '|' + s.recCount + '|' + s.peak + '|' + s.loose + '|' + s.casts + '|' + JSON.stringify(s.history);
          if (key === lastPostedKey && !force) return;
          lastPostedKey = key;
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.dpsMeter) {
            window.webkit.messageHandlers.dpsMeter.postMessage(s);
          }
        } catch (err) {}
      }

      function handleNode(n){
        if (!n || n.nodeType !== 1) return;
        if (n.classList && n.classList.contains('dmg')) { considerDmg(n); return; }
        if (n.querySelectorAll) {
          var ds = n.querySelectorAll('.dmg');
          for (var i = 0; i < ds.length; i++) considerDmg(ds[i]);
        }
      }

      var obs = new MutationObserver(function(muts){
        for (var i = 0; i < muts.length; i++) {
          var m = muts[i];
          if (!m.addedNodes) continue;
          for (var j = 0; j < m.addedNodes.length; j++) handleNode(m.addedNodes[j]);
        }
      });
      obs.observe(document.documentElement, { childList: true, subtree: true });

      loadHistory();
      hookLogElement();
      pollLog();

      // 飘字位置/文字可能原地变化，定时扫一遍补上；顺手处理等日志的伤害
      setInterval(function(){
        checkBattle();
        flushPending();
        scanDmg();
        pollLog();
      }, 110);
      setInterval(function(){ post(false); }, 500);
    })();
    """#

    private var dpsBadge: UIView?
    private var dpsBadgeLabel: UILabel?
    private var dpsMoveLabel: UILabel?
    private var dpsBadgeLeading: NSLayoutConstraint?
    private var dpsBadgeTop: NSLayoutConstraint?
    private var dpsDetailPanel: UIView?
    private var dpsDetailStack: UIStackView?
    private var dpsDetailTitle: UILabel?
    private var dpsDetailFooter: UILabel?
    private var dpsDetailLeading: NSLayoutConstraint?
    private var dpsDetailTop: NSLayoutConstraint?
    private var dpsRecords: [(name: String, dmg: Int, moves: [(move: String, dmg: Int)])] = []
    private var dpsRecordsTotal: Int = 0
    private var dpsRecordsCount: Int = 0
    private var dpsPeakDps: Int = 0
    private var dpsLoose: Int = 0
    private var dpsCasts: Int = 0
    private var dpsHistory: [(ts: Date, total: Int, peak: Int, casts: Int, top: String, topDmg: Int)] = []
    private var dpsHistoryStack: UIStackView?
    private var dpsHistoryTitle: UILabel?
    private var dpsHistorySep: UIView?
    private static let dpsTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private let dpsDetailWidth: CGFloat = 292

    private func setupDpsBadge() {
        let badge = UIView()
        badge.backgroundColor = UIColor(white: 0.05, alpha: 0.78)
        badge.layer.cornerRadius = 14
        badge.layer.borderWidth = 1
        badge.layer.borderColor = accentColor.withAlphaComponent(0.75).cgColor
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.isHidden = true
        badge.alpha = 0

        let label = UILabel()
        label.textColor = .white
        label.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false

        let moveLabel = UILabel()
        moveLabel.textColor = UIColor(white: 1, alpha: 0.92)
        moveLabel.font = .systemFont(ofSize: 12, weight: .medium)
        moveLabel.text = "招式 —"
        moveLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [label, moveLabel])
        stack.axis = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: badge.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: badge.bottomAnchor, constant: -6),
            stack.leadingAnchor.constraint(equalTo: badge.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: badge.trailingAnchor, constant: -12),
        ])

        view.addSubview(badge)

        let saved = UserDefaults.standard
        let leading = badge.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: CGFloat(saved.double(forKey: "dpsBadgeX")))
        let top: NSLayoutConstraint
        if saved.object(forKey: "dpsBadgeY") != nil {
            top = badge.topAnchor.constraint(equalTo: view.topAnchor, constant: CGFloat(saved.double(forKey: "dpsBadgeY")))
        } else {
            // 默认位置：状态栏/刘海下方、左上角
            top = badge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)
        }
        NSLayoutConstraint.activate([leading, top])

        let pan = UIPanGestureRecognizer(target: self, action: #selector(dpsBadgePanned(_:)))
        badge.addGestureRecognizer(pan)

        // 轻点胶囊：展开 / 收起「本关伤害明细」面板
        let tap = UITapGestureRecognizer(target: self, action: #selector(dpsBadgeTapped))
        tap.require(toFail: pan)
        badge.addGestureRecognizer(tap)

        dpsBadge = badge
        dpsBadgeLabel = label
        dpsMoveLabel = moveLabel
        dpsBadgeLeading = leading
        dpsBadgeTop = top
    }

    @objc private func dpsBadgePanned(_ gesture: UIPanGestureRecognizer) {
        guard let badge = dpsBadge, let leading = dpsBadgeLeading, let top = dpsBadgeTop else { return }
        switch gesture.state {
        case .began:
            view.bringSubviewToFront(badge)
        case .changed:
            let delta = gesture.translation(in: view)
            leading.constant += delta.x
            top.constant += delta.y
            gesture.setTranslation(.zero, in: view)
            clampDpsBadge()
        case .ended, .cancelled, .failed:
            let saved = UserDefaults.standard
            saved.set(Double(leading.constant), forKey: "dpsBadgeX")
            saved.set(Double(top.constant), forKey: "dpsBadgeY")
        default:
            break
        }
    }

    private func clampDpsBadge() {
        guard let badge = dpsBadge, let leading = dpsBadgeLeading, let top = dpsBadgeTop else { return }
        guard badge.bounds.width > 0, badge.bounds.height > 0 else { return }
        let minX: CGFloat = 4
        let maxX = max(minX, view.bounds.width - badge.bounds.width - 4)
        let minY = view.safeAreaInsets.top + 4
        let maxY = max(minY, view.bounds.height - view.safeAreaInsets.bottom - badge.bounds.height - 4)
        let clampedX = min(max(leading.constant, minX), maxX)
        let clampedY = min(max(top.constant, minY), maxY)
        if clampedX != leading.constant { leading.constant = clampedX }
        if clampedY != top.constant { top.constant = clampedY }
    }

    // MARK: 伤害明细面板（点 DPS 胶囊展开）

    @objc private func dpsBadgeTapped() {
        if let panel = dpsDetailPanel, !panel.isHidden {
            panel.isHidden = true
            return
        }
        showDpsDetailPanel()
    }

    private func makeDpsDetailPanel() -> UIView {
        let panel = UIView()
        panel.backgroundColor = .clear
        panel.layer.cornerRadius = 14
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 1
        panel.layer.borderColor = accentColor.withAlphaComponent(0.55).cgColor
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.45
        panel.layer.shadowRadius = 10
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        panel.translatesAutoresizingMaskIntoConstraints = false

        // 毛玻璃底：比纯黑更轻，不挡战斗画面
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
        blur.layer.cornerRadius = 14
        blur.layer.cornerCurve = .continuous
        blur.clipsToBounds = true
        blur.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(blur)
        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: panel.topAnchor),
            blur.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
        ])

        // 标题行：本关输出 TOP 10 + 关闭按钮
        let title = UILabel()
        title.textColor = .white
        title.font = .systemFont(ofSize: 12.5, weight: .bold)
        title.text = "本关输出 TOP 10（按宝可梦）"
        title.translatesAutoresizingMaskIntoConstraints = false
        title.setContentCompressionResistancePriority(.required, for: .horizontal)

        let clearHint = UILabel()
        clearHint.textColor = UIColor(white: 1, alpha: 0.5)
        clearHint.font = .systemFont(ofSize: 10.5, weight: .regular)
        clearHint.text = "过关清零"
        clearHint.translatesAutoresizingMaskIntoConstraints = false
        clearHint.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = UIView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let closeBtn = UIButton(type: .system)
        closeBtn.setTitle("✕", for: .normal)
        closeBtn.setTitleColor(UIColor(white: 1, alpha: 0.7), for: .normal)
        closeBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        closeBtn.heightAnchor.constraint(equalToConstant: 20).isActive = true
        closeBtn.addTarget(self, action: #selector(closeDpsDetailPanel), for: .touchUpInside)

        let head = UIStackView(arrangedSubviews: [title, clearHint, spacer, closeBtn])
        head.axis = .horizontal
        head.alignment = .center
        head.spacing = 6
        head.translatesAutoresizingMaskIntoConstraints = false
        head.setContentHuggingPriority(.required, for: .vertical)

        let sep = UIView()
        sep.backgroundColor = UIColor(white: 1, alpha: 0.12)
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let rows = UIStackView()
        rows.axis = .vertical
        rows.alignment = .fill
        rows.spacing = 5
        rows.translatesAutoresizingMaskIntoConstraints = false

        let footer = UILabel()
        footer.textColor = UIColor(white: 1, alpha: 0.62)
        footer.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        footer.textAlignment = .right
        footer.translatesAutoresizingMaskIntoConstraints = false
        footer.isHidden = true

        let histSep = UIView()
        histSep.backgroundColor = UIColor(white: 1, alpha: 0.12)
        histSep.translatesAutoresizingMaskIntoConstraints = false
        histSep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        histSep.isHidden = true

        let histTitle = UILabel()
        histTitle.textColor = UIColor(white: 1, alpha: 0.6)
        histTitle.font = .systemFont(ofSize: 10.5, weight: .semibold)
        histTitle.text = "最近 10 关（对比）"
        histTitle.translatesAutoresizingMaskIntoConstraints = false
        histTitle.isHidden = true

        let histRows = UIStackView()
        histRows.axis = .vertical
        histRows.alignment = .fill
        histRows.spacing = 3
        histRows.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [head, sep, rows, footer, histSep, histTitle, histRows])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        view.addSubview(panel)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -10),
            panel.widthAnchor.constraint(equalToConstant: dpsDetailWidth),
        ])

        let leading = panel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8)
        let top = panel.topAnchor.constraint(equalTo: view.topAnchor, constant: 80)
        NSLayoutConstraint.activate([leading, top])
        panel.isHidden = true

        dpsDetailPanel = panel
        dpsDetailStack = rows
        dpsHistoryStack = histRows
        dpsHistoryTitle = histTitle
        dpsHistorySep = histSep
        dpsDetailTitle = title
        dpsDetailFooter = footer
        dpsDetailLeading = leading
        dpsDetailTop = top
        rebuildDpsDetailRows()
        return panel
    }

    @objc private func closeDpsDetailPanel() {
        dpsDetailPanel?.isHidden = true
    }

    private func rebuildDpsDetailRows() {
        guard let stack = dpsDetailStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if dpsRecords.isEmpty {
            let l = UILabel()
            l.textColor = UIColor(white: 1, alpha: 0.6)
            l.font = .systemFont(ofSize: 12, weight: .regular)
            l.text = "这一关还没有记录，进战斗打一下看看"
            stack.addArrangedSubview(l)
            dpsDetailFooter?.isHidden = true
            rebuildDpsHistoryRows()
            return
        }
        let gold = UIColor(red: 1, green: 0.82, blue: 0.32, alpha: 1)
        for (i, r) in dpsRecords.enumerated() {
            let box = UIStackView()
            box.axis = .vertical
            box.alignment = .fill
            box.spacing = 1

            // 第一行：序号 + 宝可梦名字 …… 总输出 + 占比
            let left = UILabel()
            left.numberOfLines = 1
            left.lineBreakMode = .byTruncatingTail
            left.translatesAutoresizingMaskIntoConstraints = false
            left.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            left.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let nameText = NSMutableAttributedString()
            nameText.append(NSAttributedString(string: "\(i + 1). ", attributes: [
                .foregroundColor: UIColor(white: 1, alpha: 0.5),
                .font: UIFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
            ]))
            nameText.append(NSAttributedString(string: r.name, attributes: [
                .foregroundColor: UIColor.white,
                .font: UIFont.systemFont(ofSize: 12.5, weight: .semibold),
            ]))
            left.attributedText = nameText

            let right = UILabel()
            right.numberOfLines = 1
            right.textAlignment = .right
            right.translatesAutoresizingMaskIntoConstraints = false
            right.setContentCompressionResistancePriority(.required, for: .horizontal)
            right.setContentHuggingPriority(.required, for: .horizontal)
            let share = dpsRecordsTotal > 0 ? Int((Double(r.dmg) / Double(dpsRecordsTotal) * 100).rounded()) : 0
            let rightText = NSMutableAttributedString()
            rightText.append(NSAttributedString(string: Self.groupedNumber(r.dmg), attributes: [
                .foregroundColor: gold,
                .font: UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
            ]))
            rightText.append(NSAttributedString(string: " \(share)%", attributes: [
                .foregroundColor: UIColor(white: 1, alpha: 0.45),
                .font: UIFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            ]))
            right.attributedText = rightText

            let topRow = UIStackView(arrangedSubviews: [left, right])
            topRow.axis = .horizontal
            topRow.alignment = .firstBaseline
            topRow.spacing = 8
            box.addArrangedSubview(topRow)

            // 第二行：这只宝可梦用过的招式及各自输出（小号灰字）
            if !r.moves.isEmpty {
                let sub = UILabel()
                sub.numberOfLines = 3
                sub.lineBreakMode = .byTruncatingTail
                sub.font = .systemFont(ofSize: 10.5, weight: .medium)
                sub.textColor = UIColor(white: 1, alpha: 0.55)
                sub.text = r.moves.map { "\($0.move) \(Self.groupedNumber($0.dmg))" }.joined(separator: " · ")
                box.addArrangedSubview(sub)
            }
            stack.addArrangedSubview(box)
        }
        if let footer = dpsDetailFooter {
            footer.isHidden = false
            footer.numberOfLines = 0
            var txt = "本关合计 " + Self.groupedNumber(dpsRecordsTotal) + " · 峰值 DPS " + Self.groupedNumber(dpsPeakDps)
            if dpsCasts > 0 { txt += " · 出招 " + Self.groupedNumber(dpsCasts) + " 次" }
            if dpsRecordsCount > dpsRecords.count { txt += "\n共 \(dpsRecordsCount) 只，只列前 \(dpsRecords.count)" }
            if dpsLoose > 0 { txt += "\n另有 " + Self.groupedNumber(dpsLoose) + " 伤害未归属招式（反击/连击）" }
            footer.text = txt
        }
        rebuildDpsHistoryRows()
    }

    private func rebuildDpsHistoryRows() {
        guard let stack = dpsHistoryStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let hasHistory = !dpsHistory.isEmpty
        dpsHistorySep?.isHidden = !hasHistory
        dpsHistoryTitle?.isHidden = !hasHistory
        dpsHistoryTitle?.text = "最近 \(dpsHistory.count) 关（对比）"
        guard hasHistory else { return }

        let gray = UIColor(white: 1, alpha: 0.45)
        let gold = UIColor(red: 1.0, green: 0.83, blue: 0.35, alpha: 1.0)
        for (i, h) in dpsHistory.enumerated() {
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 6

            let left = UILabel()
            left.numberOfLines = 1
            left.setContentCompressionResistancePriority(.required, for: .horizontal)
            let lt = NSMutableAttributedString()
            lt.append(NSAttributedString(string: "\(dpsHistory.count - i). ", attributes: [
                .foregroundColor: gray,
                .font: UIFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            ]))
            lt.append(NSAttributedString(string: Self.dpsTimeFormatter.string(from: h.ts) + " ", attributes: [
                .foregroundColor: gray,
                .font: UIFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium),
            ]))
            lt.append(NSAttributedString(string: Self.groupedNumber(h.total), attributes: [
                .foregroundColor: gold.withAlphaComponent(0.95),
                .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold),
            ]))
            // 和上一关（更早那一关）比较
            if i + 1 < dpsHistory.count {
                let prev = dpsHistory[i + 1].total
                let delta = h.total - prev
                if delta != 0 {
                    lt.append(NSAttributedString(string: (delta > 0 ? " ▲" : " ▼") + Self.groupedNumber(abs(delta)), attributes: [
                        .foregroundColor: delta > 0 ? UIColor(red: 0.45, green: 0.9, blue: 0.55, alpha: 1) : UIColor(red: 1, green: 0.45, blue: 0.45, alpha: 1),
                        .font: UIFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold),
                    ]))
                }
            }
            left.attributedText = lt

            let right = UILabel()
            right.numberOfLines = 1
            right.lineBreakMode = .byTruncatingTail
            right.textAlignment = .right
            var rt = "峰 " + Self.groupedNumber(h.peak)
            if !h.top.isEmpty { rt += " · " + h.top }
            right.text = rt
            right.textColor = UIColor(white: 1, alpha: 0.5)
            right.font = .systemFont(ofSize: 9.5, weight: .medium)

            row.addArrangedSubview(left)
            let sp = UIView()
            sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(sp)
            row.addArrangedSubview(right)
            right.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            stack.addArrangedSubview(row)
        }
    }

    private func showDpsDetailPanel() {
        let panel = dpsDetailPanel ?? makeDpsDetailPanel()
        rebuildDpsDetailRows()
        panel.isHidden = false
        view.bringSubviewToFront(panel)
        if let badge = dpsBadge { view.bringSubviewToFront(badge) }
        view.layoutIfNeeded()
        positionDpsDetailPanel()
    }

    private func positionDpsDetailPanel() {
        guard let panel = dpsDetailPanel, let leading = dpsDetailLeading, let top = dpsDetailTop else { return }
        let badgeFrame = dpsBadge?.frame ?? CGRect(x: 8, y: view.safeAreaInsets.top + 8, width: 0, height: 0)
        let panelWidth: CGFloat = dpsDetailWidth
        let estHeight = panel.systemLayoutSizeFitting(
            CGSize(width: panelWidth, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
        let bottomLimit = view.bounds.height - view.safeAreaInsets.bottom - 8
        let topLimit = view.safeAreaInsets.top + 8
        var y = badgeFrame.maxY + 8
        if y + estHeight > bottomLimit { y = max(topLimit, badgeFrame.minY - 8 - estHeight) }
        var x = badgeFrame.minX
        x = min(max(8, x), max(8, view.bounds.width - panelWidth - 8))
        leading.constant = x
        top.constant = y
        view.layoutIfNeeded()
    }

    private func updateDpsBadge(active: Bool, dps: Int, total: Int, moves: [String]) {
        guard let badge = dpsBadge, let label = dpsBadgeLabel else { return }
        if active {
            label.text = "DPS \(Self.groupedNumber(dps)) · 本关 \(Self.groupedNumber(total))"
            dpsMoveLabel?.text = moves.isEmpty ? "招式 —" : "招式 " + moves.joined(separator: " · ")
            if badge.isHidden {
                badge.isHidden = false
                UIView.animate(withDuration: 0.2) { badge.alpha = 1 }
            }
        } else if !badge.isHidden {
            UIView.animate(withDuration: 0.3, animations: { badge.alpha = 0 }) { _ in
                badge.isHidden = true
            }
        }
    }

    private static func groupedNumber(_ n: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: n)) ?? "\(n)"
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
        // 页面加载完等一下（游戏自己还要初始化存档），再比对章节有没有回退
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.updateChapterWatch(notifyRegression: true)
            self?.checkUnreadableSave()
            self?.pollGuard(autoRecoverCheck: true)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // 系统回收了网页进程（内存不足等）：先把内存里的存档抓下来，再重新加载
        takeSnapshot(auto: true) { [weak self] in
            self?.webView.reload()
        }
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

// MARK: - DPS 悬浮窗消息接收

extension WebViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "dpsMeter", let body = message.body as? [String: Any] else { return }
        let active = (body["active"] as? Bool) ?? ((body["active"] as? NSNumber)?.boolValue ?? false)
        let dps = (body["dps"] as? NSNumber)?.intValue ?? 0
        let total = (body["total"] as? NSNumber)?.intValue ?? 0
        let moves = (body["moves"] as? [String]) ?? []
        var recs: [(name: String, dmg: Int, moves: [(move: String, dmg: Int)])] = []
        if let arr = body["records"] as? [[Any]] {
            for row in arr {
                guard row.count >= 2 else { continue }
                let name = (row[0] as? String) ?? ""
                let dmg = (row[1] as? NSNumber)?.intValue ?? 0
                var mvs: [(move: String, dmg: Int)] = []
                if row.count >= 3, let ma = row[2] as? [[Any]] {
                    for m in ma {
                        guard m.count >= 2 else { continue }
                        mvs.append((move: (m[0] as? String) ?? "", dmg: (m[1] as? NSNumber)?.intValue ?? 0))
                    }
                }
                if name.isEmpty { continue }
                recs.append((name: name, dmg: dmg, moves: mvs))
            }
        }
        dpsRecords = recs
        dpsRecordsTotal = (body["recTotal"] as? NSNumber)?.intValue ?? 0
        dpsRecordsCount = (body["recCount"] as? NSNumber)?.intValue ?? 0
        dpsPeakDps = (body["peak"] as? NSNumber)?.intValue ?? dpsPeakDps
        dpsLoose = (body["loose"] as? NSNumber)?.intValue ?? 0
        dpsCasts = (body["casts"] as? NSNumber)?.intValue ?? 0
        if let arr = body["history"] as? [[Any]] {
            var hist: [(ts: Date, total: Int, peak: Int, casts: Int, top: String, topDmg: Int)] = []
            for item in arr {
                guard item.count >= 6 else { continue }
                let ms = (item[0] as? NSNumber)?.doubleValue ?? 0
                hist.append((Date(timeIntervalSince1970: ms / 1000),
                             (item[1] as? NSNumber)?.intValue ?? 0,
                             (item[2] as? NSNumber)?.intValue ?? 0,
                             (item[3] as? NSNumber)?.intValue ?? 0,
                             (item[4] as? String) ?? "",
                             (item[5] as? NSNumber)?.intValue ?? 0))
            }
            dpsHistory = hist
        }
        updateDpsBadge(active: active, dps: dps, total: total, moves: moves)
        if let panel = dpsDetailPanel, !panel.isHidden {
            rebuildDpsDetailRows()
            view.layoutIfNeeded()
            positionDpsDetailPanel()
        }
    }
}

// MARK: - 导入存档：系统文件选择器回调

extension WebViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        DispatchQueue.main.async { [weak self] in
            self?.handleImportedSave(at: url)
        }
    }
}

/// 避免 WKUserContentController 强引用 WebViewController 造成循环引用
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
