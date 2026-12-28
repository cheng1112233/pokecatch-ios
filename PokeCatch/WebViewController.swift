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
        // 排阵：在游戏读档之前，按面板算好的顺序把队伍重排（只动顺序，不改数值）
        config.userContentController.addUserScript(
            WKUserScript(source: Self.teamPlanScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // 存档守卫：抢先挂钩 localStorage，游戏云同步想清档/用旧档覆盖时先把原档留一份在壳里
        config.userContentController.addUserScript(
            WKUserScript(source: Self.saveGuardScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        // 克制助手：队伍选择界面里列出按 Boss 属性排好序的宝可梦，点名字自动填进搜索框
        config.userContentController.addUserScript(
            WKUserScript(source: Self.teamAssistScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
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


    /// 排阵脚本：页面开始加载时（游戏读档之前）按面板算好的顺序把队伍重排，
    /// 游戏之后读到的就是新顺序。只动 team / teamSets 的顺序，不改任何数值。
    private static let teamPlanScript = #"""
(function(){try{
  var fr = localStorage.getItem('pcTeamForce'); if(!fr) return;
  var f = JSON.parse(fr), u = f && f.uids; if(!u || !u.length) return;
  var sv = localStorage.getItem('gachamon-save-v1'); if(!sv) return;
  var o = JSON.parse(sv); if(!o || !o.mons) return;
  var have = {}; o.mons.forEach(function(m){ if(m && m.uid) have[m.uid] = 1; });
  for(var i = 0; i < u.length; i++){ if(!have[u[i]]) return; }
  o.team = u.slice();
  try{
    var ts = o.teamSets;
    if(ts && ts.list && Array.isArray(ts.list[ts.on]) && ts.list[ts.on].length === u.length) ts.list[ts.on] = u.slice();
    if(o.road && Array.isArray(o.road) && o.road.length === u.length) o.road = u.slice();
    // 团战/传说区用的是独立的 zone 队伍（eventTeams），不改这里就算写了主队伍也没用
    try{
      var zid = (o.adv && o.adv.zone) ? (typeof o.adv.zone === 'object' ? o.adv.zone.id : o.adv.zone) : null;
      var et0 = o.eventTeams;
      if(et0){
        var keys = ['zone:' + zid, 'zone:' + (o.adv && o.adv.event)];
        if(f.zones && f.zones.length) keys = keys.concat(f.zones);
        keys.forEach(function(k){
          if(!k || !et0) return;
          if(k.indexOf('undefined') >= 0 || k.indexOf('null') >= 0) return;
          if(!et0[k] || !Array.isArray(et0[k])) et0[k] = u.slice();
          else et0[k] = u.slice();
        });
      }
    }catch(e4){}
    if(o.bloc && o.bloc.last && Array.isArray(o.bloc.last.team) && o.bloc.last.team.length === u.length) o.bloc.last.team = u.slice();
  }catch(e2){}
  localStorage.setItem('gachamon-save-v1', JSON.stringify(o));
  localStorage.removeItem('pcTeamForce');
}catch(e){}})();
(function(){try{
  var raw = localStorage.getItem('pcTeamWant'); if(!raw) return;
  var plan = JSON.parse(raw), w = plan && plan.uids; if(!w || !w.length) return;
  var sv = localStorage.getItem('gachamon-save-v1'); if(!sv) return;
  var o = JSON.parse(sv); if(!o || !o.team || o.team.length !== w.length) return;
  if(o.team.slice().sort().join(',') !== w.slice().sort().join(',')) return;  // 队伍换过人，计划作废
  o.team = w.slice();
  try{
    var ts = o.teamSets;
    if(ts && ts.list && Array.isArray(ts.list[ts.on]) && ts.list[ts.on] && ts.list[ts.on].length === w.length) ts.list[ts.on] = w.slice();
  }catch(e2){}
  // 野外/活动路线、传说区队伍另有自己的顺序（游戏按它们决定谁先上场），同样重排
  try{
    var key = w.slice().sort().join(',');
    var fix = function(a){
      if(!Array.isArray(a) || a.length !== w.length) return a;
      return (a.slice().sort().join(',') === key) ? w.slice() : a;
    };
    if(o.road) o.road = fix(o.road);
    var et = o.eventTeams;
    if(et){
      var zid = (o.adv && o.adv.zone) ? (typeof o.adv.zone === 'object' ? o.adv.zone.id : o.adv.zone) : null;
      if(zid && et['zone:' + zid]) et['zone:' + zid] = fix(et['zone:' + zid]);
      if(o.adv && o.adv.event && et['zone:' + o.adv.event]) et['zone:' + o.adv.event] = fix(et['zone:' + o.adv.event]);
    }
    if(o.bloc && o.bloc.last && o.bloc.last.team) o.bloc.last.team = fix(o.bloc.last.team);
  }catch(e3){}
  localStorage.setItem('gachamon-save-v1', JSON.stringify(o));
}catch(e){}})();
"""#


    /// 克制助手脚本：只读本地存档里的队伍 + 内置属性表（从游戏 bundle 提取），
    /// 在队伍选择弹窗里显示「按 Boss 属性克制排序」的名单，点名字就把该宝可梦填进游戏的搜索框，
    /// 由你自己点一下上阵，不点击、不修改任何游戏数据。
    private static let teamAssistScript = #"""
var PCDEX={"1":["妙蛙种子",["grass","poison"]],"2":["妙蛙草",["grass","poison"]],"3":["妙蛙花",["grass","poison"]],"4":["小火龙",["fire"]],"5":["火恐龙",["fire"]],"6":["喷火龙",["fire","flying"]],"7":["杰尼龟",["water"]],"8":["卡咪龟",["water"]],"9":["水箭龟",["water"]],"10":["绿毛虫",["bug"]],"11":["铁甲蛹",["bug"]],"12":["巴大蝶",["bug","flying"]],"13":["独角虫",["bug","poison"]],"14":["铁壳蛹",["bug","poison"]],"15":["大针蜂",["bug","poison"]],"16":["波波",["normal","flying"]],"17":["比比鸟",["normal","flying"]],"18":["大比鸟",["normal","flying"]],"19":["小拉达",["normal"]],"20":["拉达",["normal"]],"21":["烈雀",["normal","flying"]],"22":["大嘴雀",["normal","flying"]],"23":["阿柏蛇",["poison"]],"24":["阿柏怪",["poison"]],"25":["皮卡丘",["electric"]],"26":["雷丘",["electric"]],"27":["穿山鼠",["ground"]],"28":["穿山王",["ground"]],"29":["尼多兰",["poison"]],"30":["尼多娜",["poison"]],"31":["尼多后",["poison","ground"]],"32":["尼多朗",["poison"]],"33":["尼多力诺",["poison"]],"34":["尼多王",["poison","ground"]],"35":["皮皮",["fairy"]],"36":["皮可西",["fairy"]],"37":["六尾",["fire"]],"38":["九尾",["fire"]],"39":["胖丁",["normal","fairy"]],"40":["胖可丁",["normal","fairy"]],"41":["超音蝠",["poison","flying"]],"42":["大嘴蝠",["poison","flying"]],"43":["走路草",["grass","poison"]],"44":["臭臭花",["grass","poison"]],"45":["霸王花",["grass","poison"]],"46":["派拉斯",["bug","grass"]],"47":["派拉斯特",["bug","grass"]],"48":["毛球",["bug","poison"]],"49":["摩鲁蛾",["bug","poison"]],"50":["地鼠",["ground"]],"51":["三地鼠",["ground"]],"52":["喵喵",["normal"]],"53":["猫老大",["normal"]],"54":["可达鸭",["water"]],"55":["哥达鸭",["water"]],"56":["猴怪",["fighting"]],"57":["火暴猴",["fighting"]],"58":["卡蒂狗",["fire"]],"59":["风速狗",["fire"]],"60":["蚊香蝌蚪",["water"]],"61":["蚊香君",["water"]],"62":["蚊香泳士",["water","fighting"]],"63":["凯西",["psychic"]],"64":["勇基拉",["psychic"]],"65":["胡地",["psychic"]],"66":["腕力",["fighting"]],"67":["豪力",["fighting"]],"68":["怪力",["fighting"]],"69":["喇叭芽",["grass","poison"]],"70":["口呆花",["grass","poison"]],"71":["大食花",["grass","poison"]],"72":["玛瑙水母",["water","poison"]],"73":["毒刺水母",["water","poison"]],"74":["小拳石",["rock","ground"]],"75":["隆隆石",["rock","ground"]],"76":["隆隆岩",["rock","ground"]],"77":["小火马",["fire"]],"78":["烈焰马",["fire"]],"79":["呆呆兽",["water","psychic"]],"80":["呆壳兽",["water","psychic"]],"81":["小磁怪",["electric","steel"]],"82":["三合一磁怪",["electric","steel"]],"83":["大葱鸭",["normal","flying"]],"84":["嘟嘟",["normal","flying"]],"85":["嘟嘟利",["normal","flying"]],"86":["小海狮",["water"]],"87":["白海狮",["water","ice"]],"88":["臭泥",["poison"]],"89":["臭臭泥",["poison"]],"90":["大舌贝",["water"]],"91":["刺甲贝",["water","ice"]],"92":["鬼斯",["ghost","poison"]],"93":["鬼斯通",["ghost","poison"]],"94":["耿鬼",["ghost","poison"]],"95":["大岩蛇",["rock","ground"]],"96":["催眠貘",["psychic"]],"97":["引梦貘人",["psychic"]],"98":["大钳蟹",["water"]],"99":["巨钳蟹",["water"]],"100":["霹雳电球",["electric"]],"101":["顽皮雷弹",["electric"]],"102":["蛋蛋",["grass","psychic"]],"103":["椰蛋树",["grass","psychic"]],"104":["卡拉卡拉",["ground"]],"105":["嘎啦嘎啦",["ground"]],"106":["飞腿郎",["fighting"]],"107":["快拳郎",["fighting"]],"108":["大舌头",["normal"]],"109":["瓦斯弹",["poison"]],"110":["双弹瓦斯",["poison"]],"111":["独角犀牛",["ground","rock"]],"112":["钻角犀兽",["ground","rock"]],"113":["吉利蛋",["normal"]],"114":["蔓藤怪",["grass"]],"115":["袋兽",["normal"]],"116":["墨海马",["water"]],"117":["海刺龙",["water"]],"118":["角金鱼",["water"]],"119":["金鱼王",["water"]],"120":["海星星",["water"]],"121":["宝石海星",["water","psychic"]],"122":["魔墙人偶",["psychic","fairy"]],"123":["飞天螳螂",["bug","flying"]],"124":["迷唇姐",["ice","psychic"]],"125":["电击兽",["electric"]],"126":["鸭嘴火兽",["fire"]],"127":["凯罗斯",["bug"]],"128":["肯泰罗",["normal"]],"129":["鲤鱼王",["water"]],"130":["暴鲤龙",["water","flying"]],"131":["拉普拉斯",["water","ice"]],"132":["百变怪",["normal"]],"133":["伊布",["normal"]],"134":["水伊布",["water"]],"135":["雷伊布",["electric"]],"136":["火伊布",["fire"]],"137":["多边兽",["normal"]],"138":["菊石兽",["rock","water"]],"139":["多刺菊石兽",["rock","water"]],"140":["化石盔",["rock","water"]],"141":["镰刀盔",["rock","water"]],"142":["化石翼龙",["rock","flying"]],"143":["卡比兽",["normal"]],"144":["急冻鸟",["ice","flying"]],"145":["闪电鸟",["electric","flying"]],"146":["火焰鸟",["fire","flying"]],"147":["迷你龙",["dragon"]],"148":["哈克龙",["dragon"]],"149":["快龙",["dragon","flying"]],"150":["超梦",["psychic"]],"151":["梦幻",["psychic"]],"152":["菊草叶",["grass"]],"153":["月桂叶",["grass"]],"154":["大竺葵",["grass"]],"155":["火球鼠",["fire"]],"156":["火岩鼠",["fire"]],"157":["火暴兽",["fire"]],"158":["小锯鳄",["water"]],"159":["蓝鳄",["water"]],"160":["大力鳄",["water"]],"161":["尾立",["normal"]],"162":["大尾立",["normal"]],"163":["咕咕",["normal","flying"]],"164":["猫头夜鹰",["normal","flying"]],"165":["芭瓢虫",["bug","flying"]],"166":["安瓢虫",["bug","flying"]],"167":["圆丝蛛",["bug","poison"]],"168":["阿利多斯",["bug","poison"]],"169":["叉字蝠",["poison","flying"]],"170":["灯笼鱼",["water","electric"]],"171":["电灯怪",["water","electric"]],"172":["皮丘",["electric"]],"173":["皮宝宝",["fairy"]],"174":["宝宝丁",["normal","fairy"]],"175":["波克比",["fairy"]],"176":["波克基古",["fairy","flying"]],"177":["天然雀",["psychic","flying"]],"178":["天然鸟",["psychic","flying"]],"179":["咩利羊",["electric"]],"180":["茸茸羊",["electric"]],"181":["电龙",["electric"]],"182":["美丽花",["grass"]],"183":["玛力露",["water","fairy"]],"184":["玛力露丽",["water","fairy"]],"185":["树才怪",["rock"]],"186":["蚊香蛙皇",["water"]],"187":["毽子草",["grass","flying"]],"188":["毽子花",["grass","flying"]],"189":["毽子棉",["grass","flying"]],"190":["长尾怪手",["normal"]],"191":["向日种子",["grass"]],"192":["向日花怪",["grass"]],"193":["蜻蜻蜓",["bug","flying"]],"194":["乌波",["water","ground"]],"195":["沼王",["water","ground"]],"196":["太阳伊布",["psychic"]],"197":["月亮伊布",["dark"]],"198":["黑暗鸦",["dark","flying"]],"199":["呆呆王",["water","psychic"]],"200":["梦妖",["ghost"]],"201":["未知图腾",["psychic"]],"202":["果然翁",["psychic"]],"203":["麒麟奇",["normal","psychic"]],"204":["榛果球",["bug"]],"205":["佛烈托斯",["bug","steel"]],"206":["土龙弟弟",["normal"]],"207":["天蝎",["ground","flying"]],"208":["大钢蛇",["steel","ground"]],"209":["布鲁",["fairy"]],"210":["布鲁皇",["fairy"]],"211":["千针鱼",["water","poison"]],"212":["巨钳螳螂",["bug","steel"]],"213":["壶壶",["bug","rock"]],"214":["赫拉克罗斯",["bug","fighting"]],"215":["狃拉",["dark","ice"]],"216":["熊宝宝",["normal"]],"217":["圈圈熊",["normal"]],"218":["熔岩虫",["fire"]],"219":["熔岩蜗牛",["fire","rock"]],"220":["小山猪",["ice","ground"]],"221":["长毛猪",["ice","ground"]],"222":["太阳珊瑚",["water","rock"]],"223":["铁炮鱼",["water"]],"224":["章鱼桶",["water"]],"225":["信使鸟",["ice","flying"]],"226":["巨翅飞鱼",["water","flying"]],"227":["盔甲鸟",["steel","flying"]],"228":["戴鲁比",["dark","fire"]],"229":["黑鲁加",["dark","fire"]],"230":["刺龙王",["water","dragon"]],"231":["小小象",["ground"]],"232":["顿甲",["ground"]],"233":["多边兽２型",["normal"]],"234":["惊角鹿",["normal"]],"235":["图图犬",["normal"]],"236":["无畏小子",["fighting"]],"237":["战舞郎",["fighting"]],"238":["迷唇娃",["ice","psychic"]],"239":["电击怪",["electric"]],"240":["鸭嘴宝宝",["fire"]],"241":["大奶罐",["normal"]],"242":["幸福蛋",["normal"]],"243":["雷公",["electric"]],"244":["炎帝",["fire"]],"245":["水君",["water"]],"246":["幼基拉斯",["rock","ground"]],"247":["沙基拉斯",["rock","ground"]],"248":["班基拉斯",["rock","dark"]],"249":["洛奇亚",["psychic","flying"]],"250":["凤王",["fire","flying"]],"251":["时拉比",["psychic","grass"]],"252":["木守宫",["grass"]],"253":["森林蜥蜴",["grass"]],"254":["蜥蜴王",["grass"]],"255":["火稚鸡",["fire"]],"256":["力壮鸡",["fire","fighting"]],"257":["火焰鸡",["fire","fighting"]],"258":["水跃鱼",["water"]],"259":["沼跃鱼",["water","ground"]],"260":["巨沼怪",["water","ground"]],"261":["土狼犬",["dark"]],"262":["大狼犬",["dark"]],"263":["蛇纹熊",["normal"]],"264":["直冲熊",["normal"]],"265":["刺尾虫",["bug"]],"266":["甲壳茧",["bug"]],"267":["狩猎凤蝶",["bug","flying"]],"268":["盾甲茧",["bug"]],"269":["毒粉蛾",["bug","poison"]],"270":["莲叶童子",["water","grass"]],"271":["莲帽小童",["water","grass"]],"272":["乐天河童",["water","grass"]],"273":["橡实果",["grass"]],"274":["长鼻叶",["grass","dark"]],"275":["狡猾天狗",["grass","dark"]],"276":["傲骨燕",["normal","flying"]],"277":["大王燕",["normal","flying"]],"278":["长翅鸥",["water","flying"]],"279":["大嘴鸥",["water","flying"]],"280":["拉鲁拉丝",["psychic","fairy"]],"281":["奇鲁莉安",["psychic","fairy"]],"282":["沙奈朵",["psychic","fairy"]],"283":["溜溜糖球",["bug","water"]],"284":["雨翅蛾",["bug","flying"]],"285":["蘑蘑菇",["grass"]],"286":["斗笠菇",["grass","fighting"]],"287":["懒人獭",["normal"]],"288":["过动猿",["normal"]],"289":["请假王",["normal"]],"290":["土居忍士",["bug","ground"]],"291":["铁面忍者",["bug","flying"]],"292":["脱壳忍者",["bug","ghost"]],"293":["咕妞妞",["normal"]],"294":["吼爆弹",["normal"]],"295":["爆音怪",["normal"]],"296":["幕下力士",["fighting"]],"297":["铁掌力士",["fighting"]],"298":["露力丽",["normal","fairy"]],"299":["朝北鼻",["rock"]],"300":["向尾喵",["normal"]],"301":["优雅猫",["normal"]],"302":["勾魂眼",["dark","ghost"]],"303":["大嘴娃",["steel","fairy"]],"304":["可可多拉",["steel","rock"]],"305":["可多拉",["steel","rock"]],"306":["波士可多拉",["steel","rock"]],"307":["玛沙那",["fighting","psychic"]],"308":["恰雷姆",["fighting","psychic"]],"309":["落雷兽",["electric"]],"310":["雷电兽",["electric"]],"311":["正电拍拍",["electric"]],"312":["負电拍拍",["electric"]],"313":["电萤虫",["bug"]],"314":["甜甜萤",["bug"]],"315":["毒蔷薇",["grass","poison"]],"316":["溶食兽",["poison"]],"317":["吞食兽",["poison"]],"318":["利牙鱼",["water","dark"]],"319":["巨牙鲨",["water","dark"]],"320":["吼吼鲸",["water"]],"321":["吼鲸王",["water"]],"322":["呆火驼",["fire","ground"]],"323":["喷火驼",["fire","ground"]],"324":["煤炭龟",["fire"]],"325":["跳跳猪",["psychic"]],"326":["噗噗猪",["psychic"]],"327":["晃晃斑",["normal"]],"328":["大颚蚁",["ground"]],"329":["超音波幼虫",["ground","dragon"]],"330":["沙漠蜻蜓",["ground","dragon"]],"331":["刺球仙人掌",["grass"]],"332":["梦歌仙人掌",["grass","dark"]],"333":["青绵鸟",["normal","flying"]],"334":["七夕青鸟",["dragon","flying"]],"335":["猫鼬斩",["normal"]],"336":["饭匙蛇",["poison"]],"337":["月石",["rock","psychic"]],"338":["太阳岩",["rock","psychic"]],"339":["泥泥鳅",["water","ground"]],"340":["鲶鱼王",["water","ground"]],"341":["龙虾小兵",["water"]],"342":["铁螯龙虾",["water","dark"]],"343":["天秤偶",["ground","psychic"]],"344":["念力土偶",["ground","psychic"]],"345":["触手百合",["rock","grass"]],"346":["摇篮百合",["rock","grass"]],"347":["太古羽虫",["rock","bug"]],"348":["太古盔甲",["rock","bug"]],"349":["丑丑鱼",["water"]],"350":["美纳斯",["water"]],"351":["飘浮泡泡",["normal"]],"352":["变隐龙",["normal"]],"353":["怨影娃娃",["ghost"]],"354":["诅咒娃娃",["ghost"]],"355":["夜巡灵",["ghost"]],"356":["彷徨夜灵",["ghost"]],"357":["热带龙",["grass","flying"]],"358":["风铃铃",["psychic"]],"359":["阿勃梭鲁",["dark"]],"360":["小果然",["psychic"]],"361":["雪童子",["ice"]],"362":["冰鬼护",["ice"]],"363":["海豹球",["ice","water"]],"364":["海魔狮",["ice","water"]],"365":["帝牙海狮",["ice","water"]],"366":["珍珠贝",["water"]],"367":["猎斑鱼",["water"]],"368":["樱花鱼",["water"]],"369":["古空棘鱼",["water","rock"]],"370":["爱心鱼",["water"]],"371":["宝贝龙",["dragon"]],"372":["甲壳龙",["dragon"]],"373":["暴飞龙",["dragon","flying"]],"374":["铁哑铃",["steel","psychic"]],"375":["金属怪",["steel","psychic"]],"376":["巨金怪",["steel","psychic"]],"377":["雷吉洛克",["rock"]],"378":["雷吉艾斯",["ice"]],"379":["雷吉斯奇鲁",["steel"]],"380":["拉帝亚斯",["dragon","psychic"]],"381":["拉帝欧斯",["dragon","psychic"]],"382":["盖欧卡",["water"]],"383":["固拉多",["ground"]],"384":["烈空坐",["dragon","flying"]],"385":["基拉祈",["steel","psychic"]],"386":["代欧奇希斯",["psychic"]],"387":["草苗龟",["grass"]],"388":["树林龟",["grass"]],"389":["土台龟",["grass","ground"]],"390":["小火焰猴",["fire"]],"391":["猛火猴",["fire","fighting"]],"392":["烈焰猴",["fire","fighting"]],"393":["波加曼",["water"]],"394":["波皇子",["water"]],"395":["帝王拿波",["water","steel"]],"396":["姆克儿",["normal","flying"]],"397":["姆克鸟",["normal","flying"]],"398":["姆克鹰",["normal","flying"]],"399":["大牙狸",["normal"]],"400":["大尾狸",["normal","water"]],"401":["圆法师",["bug"]],"402":["音箱蟀",["bug"]],"403":["小猫怪",["electric"]],"404":["勒克猫",["electric"]],"405":["伦琴猫",["electric"]],"406":["含羞苞",["grass","poison"]],"407":["罗丝雷朵",["grass","poison"]],"408":["头盖龙",["rock"]],"409":["战槌龙",["rock"]],"410":["盾甲龙",["rock","steel"]],"411":["护城龙",["rock","steel"]],"412":["结草儿",["bug"]],"413":["结草贵妇",["bug","grass"]],"414":["绅士蛾",["bug","flying"]],"415":["三蜜蜂",["bug","flying"]],"416":["蜂女王",["bug","flying"]],"417":["帕奇利兹",["electric"]],"418":["泳圈鼬",["water"]],"419":["浮潜鼬",["water"]],"420":["樱花宝",["grass"]],"421":["樱花儿",["grass"]],"422":["无壳海兔",["water"]],"423":["海兔兽",["water","ground"]],"424":["双尾怪手",["normal"]],"425":["飘飘球",["ghost","flying"]],"426":["随风球",["ghost","flying"]],"427":["卷卷耳",["normal"]],"428":["长耳兔",["normal"]],"429":["梦妖魔",["ghost"]],"430":["乌鸦头头",["dark","flying"]],"431":["魅力喵",["normal"]],"432":["东施喵",["normal"]],"433":["铃铛响",["psychic"]],"434":["臭鼬噗",["poison","dark"]],"435":["坦克臭鼬",["poison","dark"]],"436":["铜镜怪",["steel","psychic"]],"437":["青铜钟",["steel","psychic"]],"438":["盆才怪",["rock"]],"439":["魔尼尼",["psychic","fairy"]],"440":["小福蛋",["normal"]],"441":["聒噪鸟",["normal","flying"]],"442":["花岩怪",["ghost","dark"]],"443":["圆陆鲨",["dragon","ground"]],"444":["尖牙陆鲨",["dragon","ground"]],"445":["烈咬陆鲨",["dragon","ground"]],"446":["小卡比兽",["normal"]],"447":["利欧路",["fighting"]],"448":["路卡利欧",["fighting","steel"]],"449":["沙河马",["ground"]],"450":["河马兽",["ground"]],"451":["钳尾蝎",["poison","bug"]],"452":["龙王蝎",["poison","dark"]],"453":["不良蛙",["poison","fighting"]],"454":["毒骷蛙",["poison","fighting"]],"455":["尖牙笼",["grass"]],"456":["荧光鱼",["water"]],"457":["霓虹鱼",["water"]],"458":["小球飞鱼",["water","flying"]],"459":["雪笠怪",["grass","ice"]],"460":["暴雪王",["grass","ice"]],"461":["玛狃拉",["dark","ice"]],"462":["自爆磁怪",["electric","steel"]],"463":["大舌舔",["normal"]],"464":["超甲狂犀",["ground","rock"]],"465":["巨蔓藤",["grass"]],"466":["电击魔兽",["electric"]],"467":["鸭嘴炎兽",["fire"]],"468":["波克基斯",["fairy","flying"]],"469":["远古巨蜓",["bug","flying"]],"470":["叶伊布",["grass"]],"471":["冰伊布",["ice"]],"472":["天蝎王",["ground","flying"]],"473":["象牙猪",["ice","ground"]],"474":["多边兽乙型",["normal"]],"475":["艾路雷朵",["psychic","fighting"]],"476":["大朝北鼻",["rock","steel"]],"477":["黑夜魔灵",["ghost"]],"478":["雪妖女",["ice","ghost"]],"479":["洛托姆",["electric","ghost"]],"480":["由克希",["psychic"]],"481":["艾姆利多",["psychic"]],"482":["亚克诺姆",["psychic"]],"483":["帝牙卢卡",["steel","dragon"]],"484":["帕路奇亚",["water","dragon"]],"485":["席多蓝恩",["fire","steel"]],"486":["雷吉奇卡斯",["normal"]],"487":["骑拉帝纳",["ghost","dragon"]],"488":["克雷色利亚",["psychic"]],"489":["霏欧纳",["water"]],"490":["玛纳霏",["water"]],"491":["达克莱伊",["dark"]],"492":["谢米",["grass"]],"493":["阿尔宙斯",["normal"]],"494":["比克提尼",["psychic","fire"]],"495":["藤藤蛇",["grass"]],"496":["青藤蛇",["grass"]],"497":["君主蛇",["grass"]],"498":["暖暖猪",["fire"]],"499":["炒炒猪",["fire","fighting"]],"500":["炎武王",["fire","fighting"]],"501":["水水獭",["water"]],"502":["双刃丸",["water"]],"503":["大剑鬼",["water"]],"504":["探探鼠",["normal"]],"505":["步哨鼠",["normal"]],"506":["小约克",["normal"]],"507":["哈约克",["normal"]],"508":["长毛狗",["normal"]],"509":["扒手猫",["dark"]],"510":["酷豹",["dark"]],"511":["花椰猴",["grass"]],"512":["花椰猿",["grass"]],"513":["爆香猴",["fire"]],"514":["爆香猿",["fire"]],"515":["冷水猴",["water"]],"516":["冷水猿",["water"]],"517":["食梦梦",["psychic"]],"518":["梦梦蚀",["psychic"]],"519":["豆豆鸽",["normal","flying"]],"520":["咕咕鸽",["normal","flying"]],"521":["高傲雉鸡",["normal","flying"]],"522":["斑斑马",["electric"]],"523":["雷电斑马",["electric"]],"524":["石丸子",["rock"]],"525":["地幔岩",["rock"]],"526":["庞岩怪",["rock"]],"527":["滚滚蝙蝠",["psychic","flying"]],"528":["心蝙蝠",["psychic","flying"]],"529":["螺钉地鼠",["ground"]],"530":["龙头地鼠",["ground","steel"]],"531":["差不多娃娃",["normal"]],"532":["搬运小匠",["fighting"]],"533":["铁骨土人",["fighting"]],"534":["修建老匠",["fighting"]],"535":["圆蝌蚪",["water"]],"536":["蓝蟾蜍",["water","ground"]],"537":["蟾蜍王",["water","ground"]],"538":["投摔鬼",["fighting"]],"539":["打击鬼",["fighting"]],"540":["虫宝包",["bug","grass"]],"541":["宝包茧",["bug","grass"]],"542":["保姆虫",["bug","grass"]],"543":["百足蜈蚣",["bug","poison"]],"544":["车轮球",["bug","poison"]],"545":["蜈蚣王",["bug","poison"]],"546":["木棉球",["grass","fairy"]],"547":["风妖精",["grass","fairy"]],"548":["百合根娃娃",["grass"]],"549":["裙儿小姐",["grass"]],"550":["野蛮鲈鱼",["water"]],"551":["黑眼鳄",["ground","dark"]],"552":["混混鳄",["ground","dark"]],"553":["流氓鳄",["ground","dark"]],"554":["火红不倒翁",["fire"]],"555":["达摩狒狒",["fire"]],"556":["沙铃仙人掌",["grass"]],"557":["石居蟹",["bug","rock"]],"558":["岩殿居蟹",["bug","rock"]],"559":["滑滑小子",["dark","fighting"]],"560":["头巾混混",["dark","fighting"]],"561":["象征鸟",["psychic","flying"]],"562":["哭哭面具",["ghost"]],"563":["迭失棺",["ghost"]],"564":["原盖海龟",["water","rock"]],"565":["肋骨海龟",["water","rock"]],"566":["始祖小鸟",["rock","flying"]],"567":["始祖大鸟",["rock","flying"]],"568":["破破袋",["poison"]],"569":["灰尘山",["poison"]],"570":["索罗亚",["dark"]],"571":["索罗亚克",["dark"]],"572":["泡沫栗鼠",["normal"]],"573":["奇诺栗鼠",["normal"]],"574":["哥德宝宝",["psychic"]],"575":["哥德小童",["psychic"]],"576":["哥德小姐",["psychic"]],"577":["单卵细胞球",["psychic"]],"578":["双卵细胞球",["psychic"]],"579":["人造细胞卵",["psychic"]],"580":["鸭宝宝",["water","flying"]],"581":["舞天鹅",["water","flying"]],"582":["迷你冰",["ice"]],"583":["多多冰",["ice"]],"584":["双倍多多冰",["ice"]],"585":["四季鹿",["normal","grass"]],"586":["萌芽鹿",["normal","grass"]],"587":["电飞鼠",["electric","flying"]],"588":["盖盖虫",["bug"]],"589":["骑士蜗牛",["bug","steel"]],"590":["哎呀球菇",["grass","poison"]],"591":["败露球菇",["grass","poison"]],"592":["轻飘飘",["water","ghost"]],"593":["胖嘟嘟",["water","ghost"]],"594":["保姆曼波",["water"]],"595":["电电虫",["bug","electric"]],"596":["电蜘蛛",["bug","electric"]],"597":["种子铁球",["grass","steel"]],"598":["坚果哑铃",["grass","steel"]],"599":["齿轮儿",["steel"]],"600":["齿轮组",["steel"]],"601":["齿轮怪",["steel"]],"602":["麻麻小鱼",["electric"]],"603":["麻麻鳗",["electric"]],"604":["麻麻鳗鱼王",["electric"]],"605":["小灰怪",["psychic"]],"606":["大宇怪",["psychic"]],"607":["烛光灵",["ghost","fire"]],"608":["灯火幽灵",["ghost","fire"]],"609":["水晶灯火灵",["ghost","fire"]],"610":["牙牙",["dragon"]],"611":["斧牙龙",["dragon"]],"612":["双斧战龙",["dragon"]],"613":["喷嚏熊",["ice"]],"614":["冻原熊",["ice"]],"615":["几何雪花",["ice"]],"616":["小嘴蜗",["bug"]],"617":["敏捷虫",["bug"]],"618":["泥巴鱼",["ground","electric"]],"619":["功夫鼬",["fighting"]],"620":["师父鼬",["fighting"]],"621":["赤面龙",["dragon"]],"622":["泥偶小人",["ground","ghost"]],"623":["泥偶巨人",["ground","ghost"]],"624":["驹刀小兵",["dark","steel"]],"625":["劈斩司令",["dark","steel"]],"626":["爆炸头水牛",["normal"]],"627":["毛头小鹰",["normal","flying"]],"628":["勇士雄鹰",["normal","flying"]],"629":["秃鹰丫头",["dark","flying"]],"630":["秃鹰娜",["dark","flying"]],"631":["熔蚁兽",["fire"]],"632":["铁蚁",["bug","steel"]],"633":["单首龙",["dark","dragon"]],"634":["双首暴龙",["dark","dragon"]],"635":["三首恶龙",["dark","dragon"]],"636":["燃烧虫",["bug","fire"]],"637":["火神蛾",["bug","fire"]],"638":["勾帕路翁",["steel","fighting"]],"639":["代拉基翁",["rock","fighting"]],"640":["毕力吉翁",["grass","fighting"]],"641":["龙卷云",["flying"]],"642":["雷电云",["electric","flying"]],"643":["莱希拉姆",["dragon","fire"]],"644":["捷克罗姆",["dragon","electric"]],"645":["土地云",["ground","flying"]],"646":["酋雷姆",["dragon","ice"]],"647":["凯路迪欧",["water","fighting"]],"648":["美洛耶塔",["normal","psychic"]],"649":["盖诺赛克特",["bug","steel"]],"650":["哈力栗",["grass"]],"651":["胖胖哈力",["grass"]],"652":["布里卡隆",["grass","fighting"]],"653":["火狐狸",["fire"]],"654":["长尾火狐",["fire"]],"655":["妖火红狐",["fire","psychic"]],"656":["呱呱泡蛙",["water"]],"657":["呱头蛙",["water"]],"658":["甲贺忍蛙",["water","dark"]],"659":["掘掘兔",["normal"]],"660":["掘地兔",["normal","ground"]],"661":["小箭雀",["normal","flying"]],"662":["火箭雀",["fire","flying"]],"663":["烈箭鹰",["fire","flying"]],"664":["粉蝶虫",["bug"]],"665":["粉蝶蛹",["bug"]],"666":["彩粉蝶",["bug","flying"]],"667":["小狮狮",["fire","normal"]],"668":["火炎狮",["fire","normal"]],"669":["花蓓蓓",["fairy"]],"670":["花叶蒂",["fairy"]],"671":["花洁夫人",["fairy"]],"672":["坐骑小羊",["grass"]],"673":["坐骑山羊",["grass"]],"674":["顽皮熊猫",["fighting"]],"675":["霸道熊猫",["fighting","dark"]],"676":["多丽米亚",["normal"]],"677":["妙喵",["psychic"]],"678":["超能妙喵",["psychic"]],"679":["独剑鞘",["steel","ghost"]],"680":["双剑鞘",["steel","ghost"]],"681":["坚盾剑怪",["steel","ghost"]],"682":["粉香香",["fairy"]],"683":["芳香精",["fairy"]],"684":["绵绵泡芙",["fairy"]],"685":["胖甜妮",["fairy"]],"686":["好啦鱿",["dark","psychic"]],"687":["乌贼王",["dark","psychic"]],"688":["龟脚脚",["rock","water"]],"689":["龟足巨铠",["rock","water"]],"690":["垃垃藻",["poison","water"]],"691":["毒藻龙",["poison","dragon"]],"692":["铁臂枪虾",["water"]],"693":["钢炮臂虾",["water"]],"694":["伞电蜥",["electric","normal"]],"695":["光电伞蜥",["electric","normal"]],"696":["宝宝暴龙",["rock","dragon"]],"697":["怪颚龙",["rock","dragon"]],"698":["冰雪龙",["rock","ice"]],"699":["冰雪巨龙",["rock","ice"]],"700":["仙子伊布",["fairy"]],"701":["摔角鹰人",["fighting","flying"]],"702":["咚咚鼠",["electric","fairy"]],"703":["小碎钻",["rock","fairy"]],"704":["黏黏宝",["dragon"]],"705":["黏美儿",["dragon"]],"706":["黏美龙",["dragon"]],"707":["钥圈儿",["steel","fairy"]],"708":["小木灵",["ghost","grass"]],"709":["朽木妖",["ghost","grass"]],"710":["南瓜精",["ghost","grass"]],"711":["南瓜怪人",["ghost","grass"]],"712":["冰宝",["ice"]],"713":["冰岩怪",["ice"]],"714":["嗡蝠",["flying","dragon"]],"715":["音波龙",["flying","dragon"]],"716":["哲尔尼亚斯",["fairy"]],"717":["伊裴尔塔尔",["dark","flying"]],"718":["基格尔德",["dragon","ground"]],"719":["蒂安希",["rock","fairy"]],"720":["胡帕",["psychic","ghost"]],"721":["波尔凯尼恩",["fire","water"]]};var PCCHART={"normal":{"rock":0.5,"ghost":0,"steel":0.5},"fire":{"fire":0.5,"water":0.5,"grass":2,"ice":2,"bug":2,"rock":0.5,"dragon":0.5,"steel":2},"water":{"fire":2,"water":0.5,"grass":0.5,"ground":2,"rock":2,"dragon":0.5},"electric":{"water":2,"electric":0.5,"grass":0.5,"ground":0,"flying":2,"dragon":0.5},"grass":{"fire":0.5,"water":2,"grass":0.5,"poison":0.5,"ground":2,"flying":0.5,"bug":0.5,"rock":2,"dragon":0.5,"steel":0.5},"ice":{"fire":0.5,"water":0.5,"grass":2,"ice":0.5,"ground":2,"flying":2,"dragon":2,"steel":0.5},"fighting":{"normal":2,"ice":2,"poison":0.5,"flying":0.5,"psychic":0.5,"bug":0.5,"rock":2,"ghost":0,"dark":2,"steel":2,"fairy":0.5},"poison":{"grass":2,"poison":0.5,"ground":0.5,"rock":0.5,"ghost":0.5,"steel":0,"fairy":2},"ground":{"fire":2,"electric":2,"grass":0.5,"poison":2,"flying":0,"bug":0.5,"rock":2,"steel":2},"flying":{"electric":0.5,"grass":2,"fighting":2,"bug":2,"rock":0.5,"steel":0.5},"psychic":{"fighting":2,"poison":2,"psychic":0.5,"dark":0,"steel":0.5},"bug":{"fire":0.5,"grass":2,"fighting":0.5,"poison":0.5,"flying":0.5,"psychic":2,"ghost":0.5,"dark":2,"steel":0.5,"fairy":0.5},"rock":{"fire":2,"ice":2,"fighting":0.5,"ground":0.5,"flying":2,"bug":2,"steel":0.5},"ghost":{"normal":0,"psychic":2,"ghost":2,"dark":0.5},"dragon":{"dragon":2,"steel":0.5,"fairy":0},"dark":{"fighting":0.5,"psychic":2,"ghost":2,"dark":0.5,"fairy":0.5},"steel":{"fire":0.5,"water":0.5,"electric":0.5,"ice":2,"rock":2,"steel":0.5,"fairy":2},"fairy":{"fire":0.5,"fighting":2,"poison":0.5,"dragon":2,"dark":2,"steel":0.5}};(function(){
  if (window.__pcTeamAssist) return;
  window.__pcTeamAssist = 1;
  var DATA_VER = 'v1.2 · 12/27';
  var DEX_N = 0;
  (function(){ for(var k in PCDEX){ if(Object.prototype.hasOwnProperty.call(PCDEX, k)) DEX_N++; } })();
  var TCN = {normal:'一般',fire:'火',water:'水',grass:'草',electric:'电',ice:'冰',fighting:'格斗',poison:'毒',ground:'地面',flying:'飞行',psychic:'超能',bug:'虫',rock:'岩',ghost:'幽灵',dragon:'龙',dark:'恶',steel:'钢',fairy:'妖精'};
  var ORDER = ['normal','fire','water','grass','electric','ice','fighting','poison','ground','flying','psychic','bug','rock','ghost','dragon','dark','steel','fairy'];
  function effOne(at, dt){ var r = PCCHART[at] || {}; return (dt in r) ? r[dt] : 1; }
  function eff(at, dts){ return effOne(at, dts[0]) * (dts[1] ? effOne(at, dts[1]) : 1); }
  function bossTypes(){
    try{ var b = JSON.parse(localStorage.getItem('pcAssistBoss') || '[]'); return Array.isArray(b) ? b : []; }catch(e){ return []; }
  }
  function setBossTypes(a){ try{ localStorage.setItem('pcAssistBoss', JSON.stringify(a)); }catch(e){} }
  // ---- Boss 自动识别（只读页面文字，不改游戏） ----
  // 英文名 -> 图鉴编号：界面切英文（或日志是英文）时也能认出 Boss、对回中文名
  var PCEN = {"1":"Bulbasaur","2":"Ivysaur","3":"Venusaur","4":"Charmander","5":"Charmeleon","6":"Charizard","7":"Squirtle","8":"Wartortle","9":"Blastoise","10":"Caterpie","11":"Metapod","12":"Butterfree","13":"Weedle","14":"Kakuna","15":"Beedrill","16":"Pidgey","17":"Pidgeotto","18":"Pidgeot","19":"Rattata","20":"Raticate","21":"Spearow","22":"Fearow","23":"Ekans","24":"Arbok","25":"Pikachu","26":"Raichu","27":"Sandshrew","28":"Sandslash","29":"Nidoran♀","30":"Nidorina","31":"Nidoqueen","32":"Nidoran♂","33":"Nidorino","34":"Nidoking","35":"Clefairy","36":"Clefable","37":"Vulpix","38":"Ninetales","39":"Jigglypuff","40":"Wigglytuff","41":"Zubat","42":"Golbat","43":"Oddish","44":"Gloom","45":"Vileplume","46":"Paras","47":"Parasect","48":"Venonat","49":"Venomoth","50":"Diglett","51":"Dugtrio","52":"Meowth","53":"Persian","54":"Psyduck","55":"Golduck","56":"Mankey","57":"Primeape","58":"Growlithe","59":"Arcanine","60":"Poliwag","61":"Poliwhirl","62":"Poliwrath","63":"Abra","64":"Kadabra","65":"Alakazam","66":"Machop","67":"Machoke","68":"Machamp","69":"Bellsprout","70":"Weepinbell","71":"Victreebel","72":"Tentacool","73":"Tentacruel","74":"Geodude","75":"Graveler","76":"Golem","77":"Ponyta","78":"Rapidash","79":"Slowpoke","80":"Slowbro","81":"Magnemite","82":"Magneton","83":"Farfetch’d","84":"Doduo","85":"Dodrio","86":"Seel","87":"Dewgong","88":"Grimer","89":"Muk","90":"Shellder","91":"Cloyster","92":"Gastly","93":"Haunter","94":"Gengar","95":"Onix","96":"Drowzee","97":"Hypno","98":"Krabby","99":"Kingler","100":"Voltorb","101":"Electrode","102":"Exeggcute","103":"Exeggutor","104":"Cubone","105":"Marowak","106":"Hitmonlee","107":"Hitmonchan","108":"Lickitung","109":"Koffing","110":"Weezing","111":"Rhyhorn","112":"Rhydon","113":"Chansey","114":"Tangela","115":"Kangaskhan","116":"Horsea","117":"Seadra","118":"Goldeen","119":"Seaking","120":"Staryu","121":"Starmie","122":"Mr. Mime","123":"Scyther","124":"Jynx","125":"Electabuzz","126":"Magmar","127":"Pinsir","128":"Tauros","129":"Magikarp","130":"Gyarados","131":"Lapras","132":"Ditto","133":"Eevee","134":"Vaporeon","135":"Jolteon","136":"Flareon","137":"Porygon","138":"Omanyte","139":"Omastar","140":"Kabuto","141":"Kabutops","142":"Aerodactyl","143":"Snorlax","144":"Articuno","145":"Zapdos","146":"Moltres","147":"Dratini","148":"Dragonair","149":"Dragonite","150":"Mewtwo","151":"Mew","152":"Chikorita","153":"Bayleef","154":"Meganium","155":"Cyndaquil","156":"Quilava","157":"Typhlosion","158":"Totodile","159":"Croconaw","160":"Feraligatr","161":"Sentret","162":"Furret","163":"Hoothoot","164":"Noctowl","165":"Ledyba","166":"Ledian","167":"Spinarak","168":"Ariados","169":"Crobat","170":"Chinchou","171":"Lanturn","172":"Pichu","173":"Cleffa","174":"Igglybuff","175":"Togepi","176":"Togetic","177":"Natu","178":"Xatu","179":"Mareep","180":"Flaaffy","181":"Ampharos","182":"Bellossom","183":"Marill","184":"Azumarill","185":"Sudowoodo","186":"Politoed","187":"Hoppip","188":"Skiploom","189":"Jumpluff","190":"Aipom","191":"Sunkern","192":"Sunflora","193":"Yanma","194":"Wooper","195":"Quagsire","196":"Espeon","197":"Umbreon","198":"Murkrow","199":"Slowking","200":"Misdreavus","201":"Unown","202":"Wobbuffet","203":"Girafarig","204":"Pineco","205":"Forretress","206":"Dunsparce","207":"Gligar","208":"Steelix","209":"Snubbull","210":"Granbull","211":"Qwilfish","212":"Scizor","213":"Shuckle","214":"Heracross","215":"Sneasel","216":"Teddiursa","217":"Ursaring","218":"Slugma","219":"Magcargo","220":"Swinub","221":"Piloswine","222":"Corsola","223":"Remoraid","224":"Octillery","225":"Delibird","226":"Mantine","227":"Skarmory","228":"Houndour","229":"Houndoom","230":"Kingdra","231":"Phanpy","232":"Donphan","233":"Porygon2","234":"Stantler","235":"Smeargle","236":"Tyrogue","237":"Hitmontop","238":"Smoochum","239":"Elekid","240":"Magby","241":"Miltank","242":"Blissey","243":"Raikou","244":"Entei","245":"Suicune","246":"Larvitar","247":"Pupitar","248":"Tyranitar","249":"Lugia","250":"Ho-Oh","251":"Celebi","252":"Treecko","253":"Grovyle","254":"Sceptile","255":"Torchic","256":"Combusken","257":"Blaziken","258":"Mudkip","259":"Marshtomp","260":"Swampert","261":"Poochyena","262":"Mightyena","263":"Zigzagoon","264":"Linoone","265":"Wurmple","266":"Silcoon","267":"Beautifly","268":"Cascoon","269":"Dustox","270":"Lotad","271":"Lombre","272":"Ludicolo","273":"Seedot","274":"Nuzleaf","275":"Shiftry","276":"Taillow","277":"Swellow","278":"Wingull","279":"Pelipper","280":"Ralts","281":"Kirlia","282":"Gardevoir","283":"Surskit","284":"Masquerain","285":"Shroomish","286":"Breloom","287":"Slakoth","288":"Vigoroth","289":"Slaking","290":"Nincada","291":"Ninjask","292":"Shedinja","293":"Whismur","294":"Loudred","295":"Exploud","296":"Makuhita","297":"Hariyama","298":"Azurill","299":"Nosepass","300":"Skitty","301":"Delcatty","302":"Sableye","303":"Mawile","304":"Aron","305":"Lairon","306":"Aggron","307":"Meditite","308":"Medicham","309":"Electrike","310":"Manectric","311":"Plusle","312":"Minun","313":"Volbeat","314":"Illumise","315":"Roselia","316":"Gulpin","317":"Swalot","318":"Carvanha","319":"Sharpedo","320":"Wailmer","321":"Wailord","322":"Numel","323":"Camerupt","324":"Torkoal","325":"Spoink","326":"Grumpig","327":"Spinda","328":"Trapinch","329":"Vibrava","330":"Flygon","331":"Cacnea","332":"Cacturne","333":"Swablu","334":"Altaria","335":"Zangoose","336":"Seviper","337":"Lunatone","338":"Solrock","339":"Barboach","340":"Whiscash","341":"Corphish","342":"Crawdaunt","343":"Baltoy","344":"Claydol","345":"Lileep","346":"Cradily","347":"Anorith","348":"Armaldo","349":"Feebas","350":"Milotic","351":"Castform","352":"Kecleon","353":"Shuppet","354":"Banette","355":"Duskull","356":"Dusclops","357":"Tropius","358":"Chimecho","359":"Absol","360":"Wynaut","361":"Snorunt","362":"Glalie","363":"Spheal","364":"Sealeo","365":"Walrein","366":"Clamperl","367":"Huntail","368":"Gorebyss","369":"Relicanth","370":"Luvdisc","371":"Bagon","372":"Shelgon","373":"Salamence","374":"Beldum","375":"Metang","376":"Metagross","377":"Regirock","378":"Regice","379":"Registeel","380":"Latias","381":"Latios","382":"Kyogre","383":"Groudon","384":"Rayquaza","385":"Jirachi","386":"Deoxys","387":"Turtwig","388":"Grotle","389":"Torterra","390":"Chimchar","391":"Monferno","392":"Infernape","393":"Piplup","394":"Prinplup","395":"Empoleon","396":"Starly","397":"Staravia","398":"Staraptor","399":"Bidoof","400":"Bibarel","401":"Kricketot","402":"Kricketune","403":"Shinx","404":"Luxio","405":"Luxray","406":"Budew","407":"Roserade","408":"Cranidos","409":"Rampardos","410":"Shieldon","411":"Bastiodon","412":"Burmy","413":"Wormadam","414":"Mothim","415":"Combee","416":"Vespiquen","417":"Pachirisu","418":"Buizel","419":"Floatzel","420":"Cherubi","421":"Cherrim","422":"Shellos","423":"Gastrodon","424":"Ambipom","425":"Drifloon","426":"Drifblim","427":"Buneary","428":"Lopunny","429":"Mismagius","430":"Honchkrow","431":"Glameow","432":"Purugly","433":"Chingling","434":"Stunky","435":"Skuntank","436":"Bronzor","437":"Bronzong","438":"Bonsly","439":"Mime Jr.","440":"Happiny","441":"Chatot","442":"Spiritomb","443":"Gible","444":"Gabite","445":"Garchomp","446":"Munchlax","447":"Riolu","448":"Lucario","449":"Hippopotas","450":"Hippowdon","451":"Skorupi","452":"Drapion","453":"Croagunk","454":"Toxicroak","455":"Carnivine","456":"Finneon","457":"Lumineon","458":"Mantyke","459":"Snover","460":"Abomasnow","461":"Weavile","462":"Magnezone","463":"Lickilicky","464":"Rhyperior","465":"Tangrowth","466":"Electivire","467":"Magmortar","468":"Togekiss","469":"Yanmega","470":"Leafeon","471":"Glaceon","472":"Gliscor","473":"Mamoswine","474":"Porygon-Z","475":"Gallade","476":"Probopass","477":"Dusknoir","478":"Froslass","479":"Rotom","480":"Uxie","481":"Mesprit","482":"Azelf","483":"Dialga","484":"Palkia","485":"Heatran","486":"Regigigas","487":"Giratina","488":"Cresselia","489":"Phione","490":"Manaphy","491":"Darkrai","492":"Shaymin","493":"Arceus","494":"Victini","495":"Snivy","496":"Servine","497":"Serperior","498":"Tepig","499":"Pignite","500":"Emboar","501":"Oshawott","502":"Dewott","503":"Samurott","504":"Patrat","505":"Watchog","506":"Lillipup","507":"Herdier","508":"Stoutland","509":"Purrloin","510":"Liepard","511":"Pansage","512":"Simisage","513":"Pansear","514":"Simisear","515":"Panpour","516":"Simipour","517":"Munna","518":"Musharna","519":"Pidove","520":"Tranquill","521":"Unfezant","522":"Blitzle","523":"Zebstrika","524":"Roggenrola","525":"Boldore","526":"Gigalith","527":"Woobat","528":"Swoobat","529":"Drilbur","530":"Excadrill","531":"Audino","532":"Timburr","533":"Gurdurr","534":"Conkeldurr","535":"Tympole","536":"Palpitoad","537":"Seismitoad","538":"Throh","539":"Sawk","540":"Sewaddle","541":"Swadloon","542":"Leavanny","543":"Venipede","544":"Whirlipede","545":"Scolipede","546":"Cottonee","547":"Whimsicott","548":"Petilil","549":"Lilligant","550":"Basculin","551":"Sandile","552":"Krokorok","553":"Krookodile","554":"Darumaka","555":"Darmanitan","556":"Maractus","557":"Dwebble","558":"Crustle","559":"Scraggy","560":"Scrafty","561":"Sigilyph","562":"Yamask","563":"Cofagrigus","564":"Tirtouga","565":"Carracosta","566":"Archen","567":"Archeops","568":"Trubbish","569":"Garbodor","570":"Zorua","571":"Zoroark","572":"Minccino","573":"Cinccino","574":"Gothita","575":"Gothorita","576":"Gothitelle","577":"Solosis","578":"Duosion","579":"Reuniclus","580":"Ducklett","581":"Swanna","582":"Vanillite","583":"Vanillish","584":"Vanilluxe","585":"Deerling","586":"Sawsbuck","587":"Emolga","588":"Karrablast","589":"Escavalier","590":"Foongus","591":"Amoonguss","592":"Frillish","593":"Jellicent","594":"Alomomola","595":"Joltik","596":"Galvantula","597":"Ferroseed","598":"Ferrothorn","599":"Klink","600":"Klang","601":"Klinklang","602":"Tynamo","603":"Eelektrik","604":"Eelektross","605":"Elgyem","606":"Beheeyem","607":"Litwick","608":"Lampent","609":"Chandelure","610":"Axew","611":"Fraxure","612":"Haxorus","613":"Cubchoo","614":"Beartic","615":"Cryogonal","616":"Shelmet","617":"Accelgor","618":"Stunfisk","619":"Mienfoo","620":"Mienshao","621":"Druddigon","622":"Golett","623":"Golurk","624":"Pawniard","625":"Bisharp","626":"Bouffalant","627":"Rufflet","628":"Braviary","629":"Vullaby","630":"Mandibuzz","631":"Heatmor","632":"Durant","633":"Deino","634":"Zweilous","635":"Hydreigon","636":"Larvesta","637":"Volcarona","638":"Cobalion","639":"Terrakion","640":"Virizion","641":"Tornadus","642":"Thundurus","643":"Reshiram","644":"Zekrom","645":"Landorus","646":"Kyurem","647":"Keldeo","648":"Meloetta","649":"Genesect","650":"Chespin","651":"Quilladin","652":"Chesnaught","653":"Fennekin","654":"Braixen","655":"Delphox","656":"Froakie","657":"Frogadier","658":"Greninja","659":"Bunnelby","660":"Diggersby","661":"Fletchling","662":"Fletchinder","663":"Talonflame","664":"Scatterbug","665":"Spewpa","666":"Vivillon","667":"Litleo","668":"Pyroar","669":"Flabébé","670":"Floette","671":"Florges","672":"Skiddo","673":"Gogoat","674":"Pancham","675":"Pangoro","676":"Furfrou","677":"Espurr","678":"Meowstic","679":"Honedge","680":"Doublade","681":"Aegislash","682":"Spritzee","683":"Aromatisse","684":"Swirlix","685":"Slurpuff","686":"Inkay","687":"Malamar","688":"Binacle","689":"Barbaracle","690":"Skrelp","691":"Dragalge","692":"Clauncher","693":"Clawitzer","694":"Helioptile","695":"Heliolisk","696":"Tyrunt","697":"Tyrantrum","698":"Amaura","699":"Aurorus","700":"Sylveon","701":"Hawlucha","702":"Dedenne","703":"Carbink","704":"Goomy","705":"Sliggoo","706":"Goodra","707":"Klefki","708":"Phantump","709":"Trevenant","710":"Pumpkaboo","711":"Gourgeist","712":"Bergmite","713":"Avalugg","714":"Noibat","715":"Noivern","716":"Xerneas","717":"Yveltal","718":"Zygarde","719":"Diancie","720":"Hoopa","721":"Volcanion"};
  var NAME2ID = {}, NAMEARR = [];
  // 名字规范化：全角转半角、去掉各个版本的间隔点（· ・ •）和空白，
  // 否则「多边兽２型 / 多边兽2型」「卡璞·鸣鸣 / 卡璞・鸣鸣」会对不上
  function nk(v){
    try{
      return String(v == null ? '' : v)
        .replace(/[\uFF01-\uFF5E]/g, function(ch){ return String.fromCharCode(ch.charCodeAt(0) - 0xFEE0); })
        .replace(/\u3000/g, '')
        .replace(/[\u00b7\u30fb\u2022\u2027]/g, '')
        .replace(/\s+/g, '');
    }catch(e){ return String(v == null ? '' : v); }
  }
  (function(){
    for(var k in PCDEX){
      if(!Object.prototype.hasOwnProperty.call(PCDEX, k)) continue;
      var nm = PCDEX[k][0];
      if(nm && !NAME2ID[nm]){ NAME2ID[nm] = k; NAMEARR.push({ n: nm, k: nk(nm) }); }
    }
    // 英文别名：英文界面下卡片/日志都是英文名，用别名对回中文名和属性
    var al = {};
    for(var eid in PCEN){
      if(!Object.prototype.hasOwnProperty.call(PCEN, eid)) continue;
      var cn2 = PCDEX[eid] ? PCDEX[eid][0] : '';
      var en2 = PCEN[eid];
      if(!cn2 || !en2) continue;
      var ek2 = nk(en2);
      if(ek2 && !NAME2ID[en2]){ NAME2ID[en2] = eid; NAMEARR.push({ n: cn2, k: ek2 }); }
      if(ek2) al[ek2] = cn2;
    }
    try{ window.__pcAlias = al; }catch(e){}
    NAMEARR.sort(function(a, b){ return b.k.length - a.k.length; });
  })();
  function matchName(txt){
    if(!txt) return '';
    var t = nk(txt), i, it;
    for(i = 0; i < NAMEARR.length; i++){
      it = NAMEARR[i];
      if(it.k && t.indexOf(it.k) >= 0) return it.n;
    }
    return '';
  }
  function txtOf(sel){
    try{ var e = document.querySelector(sel); if(!e) return ''; return String(e.innerText || e.textContent || '').replace(/\s+/g, ''); }catch(e){ return ''; }
  }
  var bossNow = null, bossTextCache = '', bossNameCache = '', bossUnknown = false;
  // 最可靠：敌方小图路径里带图鉴编号（assets/pokemon/art/shiny/647.gif），和界面语言无关
  function idFromEnemy(){
    try{
      var e = document.querySelector('#enemy-slot .enemy:not(.fxclone)');
      if(!e) return 0;
      var img = e.querySelector('img');
      if(!img) return 0;
      var src = String(img.getAttribute('src') || '');
      var m = src.match(/\/art\/[^\/]+\/(\d{1,4})\./);
      if(m && PCDEX[parseInt(m[1], 10)]) return parseInt(m[1], 10);
      var d = parseInt(img.getAttribute('data-id') || '0', 10);
      if(d && PCDEX[d]) return d;
      return 0;
    }catch(e){ return 0; }
  }
  // 真实页面里 #enemy-slot 只有等级牌，Boss 名字在下方信息卡 .adv-side（「传说区域 · 奇楠市 / 胡帕 / Lv.100」）
  function nameFromSide(){
    try{
      var e = document.querySelector('.adv-side');
      if(!e) return '';
      var t = String(e.innerText || e.textContent || '')
        .replace(/Lv\.?\s*\d+/gi, '').replace(/[▾▼]/g, '');
      return matchName(t);
    }catch(e){ return ''; }
  }
  var bossLast = null, bossLastAt = 0, lastTouch = 0;
  function detectBoss(){
    try{
      var t1 = txtOf('#enemy-slot');
      var eid = idFromEnemy();
      var nm = eid && PCDEX[eid] ? PCDEX[eid][0] : nameFromSide();
      if(nm){ bossTextCache = t1; bossNameCache = nm; }
      else if(t1 === bossTextCache){ nm = bossNameCache; }
      else{
        nm = matchName(t1);
        if(!nm){
          var lg = txtOf('#battle-log');
          if(lg){
            var m = lg.match(/(?:野生的|对手的|敌方的|遇到了?)([\u4e00-\u9fa5\u00b7]{2,8})/);
            if(m) nm = matchName(m[1]) || (NAME2ID[m[1]] ? m[1] : '');
          }
        }
        bossTextCache = t1; bossNameCache = nm;
      }
      if(!nm || !NAME2ID[nm]){
        // 敌方区域有内容却认不出名字 -> 多半是游戏更新加了新宝可梦，内置图鉴过期
        bossUnknown = (t1 && t1.length > 3);
        if(bossUnknown) noteUnknown(t1);
        // 认不到就沿用上一次识别结果（2 分钟内）：开队伍弹窗时敌方区域常被遮挡
        if(bossLast && (Date.now() - bossLastAt) < 120000) return bossLast;
        return null;
      }
      bossUnknown = false;
      var found = { name: nm, types: PCDEX[NAME2ID[nm]][1] || [] };
      bossLast = found; bossLastAt = Date.now();
      return found;
    }catch(e){ return null; }
  }
  // 未收录的 Boss 名字：认不出来就记下来，面板上能看，用户可直接反馈补数据
  function unknownList(){
    try{ var a = JSON.parse(localStorage.getItem('pcUnknownBoss') || '[]'); return Array.isArray(a) ? a : []; }catch(e){ return []; }
  }
  function noteUnknown(t){
    try{
      if(!t) return;
      var clean = String(t).replace(/Lv\.?\s?\d+/gi, '').replace(/[0-9%\/\.\s]/g, '');
      var m = clean.match(/[\u4e00-\u9fa5\u00b7\u30fb]{2,9}/);
      if(!m) return;
      var nm = m[0];
      if(NAME2ID[nm]) return;
      // 战斗日志里的状态/提示词不是宝可梦名，别记成「未收录 Boss」
      if(/^(睡眠|睡着|中毒|麻痹|烧伤|灼伤|冰冻|冻结|混乱|害怕|畏缩|回复|醒|昏|倒下|击倒|逃走|出现|动作|招式)/.test(nm)) return;
      if(nm.length < 2) return;
      var a = unknownList();
      if(a.indexOf(nm) < 0){
        a.unshift(nm);
        if(a.length > 20) a = a.slice(0, 20);
        localStorage.setItem('pcUnknownBoss', JSON.stringify(a));
      }
    }catch(e){}
  }
  function autoMode(){ try{ return localStorage.getItem('pcAssistAuto') !== '0'; }catch(e){ return true; } }
  function setAutoMode(v){ try{ localStorage.setItem('pcAssistAuto', v ? '1' : '0'); }catch(e){} }
  // 自动识别到 Boss 就用它的属性；手动选过就用手的（「自动」按钮可切回）
  // 当前打开的团战详情/选队弹窗上直接写着 Boss 属性（span.ty[data-type]），优先用它，
  // 否则会沿用上一次打过的 Boss（比如刚打完凯路迪欧去打闪电鸟，属性还停在 水·格斗）
  function domBossTypes(){
    try{
      var sels = ['#evt-pick-head .type[data-type]', '#evt-pick-head .ty[data-type]', '.mp-det .mp-chips .ty[data-type]', '.mp-det .mp-chips .type[data-type]'];
      for(var s = 0; s < sels.length; s++){
        var els = document.querySelectorAll(sels[s]), out = [], i;
        for(i = 0; i < els.length; i++){
          var t = els[i].getAttribute('data-type');
          if(t && out.indexOf(t) < 0) out.push(t);
        }
        if(out.length) return out;
      }
    }catch(e){}
    return [];
  }
  function domBossName(){
    try{
      var h = document.querySelector('#evt-pick-head h2');
      if(h){
        var t = String(h.textContent || '').replace(/\s+/g, ' ').trim();
        var m = t.split(/\bvs\.?\b|contre/i).pop();
        if(m) return m.trim();
      }
      var d = document.querySelector('.mp-det .ttl h3, .mp-det h3');
      if(d && d.textContent.trim()) return d.textContent.trim();
    }catch(e){}
    return '';
  }
  function activeBossTypes(){
    var d = domBossTypes();
    if(d.length) return d;
    if(autoMode() && bossNow && bossNow.types && bossNow.types.length) return bossNow.types;
    return bossTypes();
  }
  function myMons(){
    try{
      var s = JSON.parse(localStorage.getItem('gachamon-save-v1') || '{}');
      return (s.mons || []).filter(function(m){ return m && m.id && PCDEX[m.id]; });
    }catch(e){ return []; }
  }
  // ---- 队伍血线总览（只读左侧队伍栏的血条宽度） ----
  var UID2ID = {};
  function refreshUidMap(){
    try{
      var sv = JSON.parse(localStorage.getItem('gachamon-save-v1') || '{}');
      var ms = sv.mons || [], i;
      for(i = 0; i < ms.length; i++) if(ms[i] && ms[i].uid) UID2ID[ms[i].uid] = ms[i].id;
    }catch(e){}
  }
  function teamHp(){
    var out = [];
    try{
      var rows = document.querySelectorAll('#team-rail .tr-row[data-uid]');
      for(var i = 0; i < rows.length && i < 6; i++){
        var r = rows[i], uid = r.getAttribute('data-uid'), id = UID2ID[uid];
        var nm = (id && PCDEX[id]) ? PCDEX[id][0] : '';
        if(!nm){
          var ti = r.getAttribute('title') || '';
          nm = String(ti).split('—')[0].trim();
        }
        var bar = r.querySelector('.tr-hp i');
        var pct = bar ? (parseFloat(bar.style.width) || 0) : 0;
        var ko = !!(r.classList && r.classList.contains('ko'));
        out.push({ name: nm || '?', pct: ko ? 0 : pct, ko: ko });
      }
    }catch(e){}
    return out;
  }
  function hpColor(p){ return p > 50 ? '#5fdc8a' : (p > 25 ? '#ffd54a' : '#ff6b6b'); }
  // 预计还要打多久：已造成伤害 ÷ 已打掉的血量比例 = 整条血需要的伤害，再除以当前 DPS
  // 敌人满血血量：只用「3~9 秒窗口里的伤害增量 ÷ 血条掉的百分点」推，避免中途进战斗时
  // 拿已经掉过的血配我们的累计伤害，算出荒唐的「≈7 秒打完」
  var bossHpSamp = [];
  function bossMaxHp(){
    try{
      var o = window.__pcOutput || {};
      if(!o.live){ bossHpSamp = []; return 0; }
      var pct = (typeof o.enemyPct === 'number') ? o.enemyPct : -1;
      if(pct < 0) return 0;
      pct = Math.max(0, Math.min(100, pct));
      var now = Date.now(), tot = o.total || 0, s = {t: now, pct: pct, tot: tot};
      var last = bossHpSamp[bossHpSamp.length - 1];
      if(last && (tot < last.tot || pct > last.pct + 1)){                     // 换了一场
        bossHpSamp = [];
        if(last && pct > last.pct + 20) bossRound++;                            // 打输了自动重开 = 新一轮
      }
      if(!last || (now - last.t) > 250 || Math.abs(pct - last.pct) > 0.05 || Math.abs(tot - last.tot) > 0){
        bossHpSamp.push(s); if(bossHpSamp.length > 80) bossHpSamp.shift();
      }
      // 先用整段累计（血量百分比只有整数，短窗口容易 1% 误差就翻倍）
      var f0 = bossHpSamp[0], i, base = null;
      var segT = (now - f0.t) / 1000, segD = tot - f0.tot, segP = f0.pct - pct;
      if(segT >= 6 && segP >= 2 && segD > 0) return segD / (segP / 100);
      for(i = bossHpSamp.length - 1; i >= 0; i--){
        var age = (now - bossHpSamp[i].t) / 1000;
        if(age >= 3 && age <= 12){ base = bossHpSamp[i]; break; }
        if(age > 12) break;
      }
      if(!base) return 0;
      var dTot = tot - base.tot, dPct = base.pct - pct;
      if(dTot <= 0 || dPct <= 0.5) return 0;
      return dTot / (dPct / 100);
    }catch(e){ return 0; }
  }
  // 最近 lo~hi 秒的持续输出（用同一批采样点，避开「菜单/idle 时间」把平均拉低）
  function dpsOver(lo, hi){
    try{
      if(!bossHpSamp.length) return 0;
      var now = Date.now(), cur = bossHpSamp[bossHpSamp.length - 1], base = null, i;
      for(i = bossHpSamp.length - 1; i >= 0; i--){
        var age = (now - bossHpSamp[i].t) / 1000;
        if(age >= lo && age <= hi){ base = bossHpSamp[i]; break; }
        if(age > hi) break;
      }
      if(!base) return 0;
      var dt = (cur.t - base.t) / 1000, dTot = cur.tot - base.tot;
      if(dt < 1 || dTot <= 0) return 0;
      return dTot / dt;
    }catch(e){ return 0; }
  }
  // 本场累计秒伤（从这场的第一个采样算起）：比 3~9 秒窗口稳，血条只有整数百分比不会乱跳
  function cumDps(){
    try{
      if(bossHpSamp.length < 3) return 0;
      var first = bossHpSamp[0], cur = bossHpSamp[bossHpSamp.length - 1];
      var dt = (cur.t - first.t) / 1000; if(dt < 4) return 0;
      var dTot = cur.tot - first.tot; if(dTot <= 0) return 0;
      return dTot / dt;
    }catch(e){ return 0; }
  }
  var etaLast = 0, etaLastAt = 0, bossRound = 1;
  var roundWatch = { pct: -1, boss: '' };
  // 单独盯「敌人血回满」：输掉自动重开时血量从很低直接跳回 100%，那就是新的一轮
  function watchBossRound(){
    try{
      var o = window.__pcOutput || {};
      var p = (typeof o.enemyPct === 'number') ? o.enemyPct : -1;
      var nm = (bossNow && bossNow.name) ? bossNow.name : '';
      if(nm && roundWatch.boss && nm !== roundWatch.boss){ bossRound = 1; roundWatch.pct = -1; }
      if(nm) roundWatch.boss = nm;
      if(p < 0){ return; }
      if(roundWatch.pct >= 0 && p > roundWatch.pct + 15 && p > 60) bossRound++;
      roundWatch.pct = p;
    }catch(e){}
  }
  function etaInfo(){
    try{
      var o = window.__pcOutput;
      if(!o || !o.live) return null;
      var pct = (typeof o.enemyPct === 'number') ? o.enemyPct : -1;
      if(pct < 0) return null;
      pct = Math.max(0, Math.min(100, pct));
      var tot = o.total || 0, dnow = o.dpsNow || 0;
      // 近 10 秒的 dpsNow 偏「峰值」，实机验证会比真实持续输出高 40% 左右（ETA 因此乐观 1/3），
      // 用「本场累计 ÷ 本场已用时」当持续输出更接近真实
      // 队伍会倒人（本场输出越打越低），只取近 20 秒反而乐观：取「近 15 秒」和「近 35 秒」里较小的那个
      var s1 = dpsOver(8, 18), s2 = dpsOver(24, 40), avg = cumDps(), sus = 0;
      var rec = (s1 > 0 && s2 > 0) ? Math.min(s1, s2) : (s1 || s2);
      if(avg > 0 && rec > 0) sus = Math.min(avg * 1.15, rec);   // 累计偏乐观（后期掉人），和近期取小
      else sus = rec || avg;
      if(sus > 0) dnow = Math.round(sus);
      // 敌人满血但已有一堆累计伤害 = 上一场刚结束、新一场才开打，别把旧 DPS 当本场
      // 团战/精英都是「打掉 2% 以上」才给秒数，开头那一段太飘
      var res = { pct: Math.round(pct), dps: dnow, eta: 0, full: 0, round: bossRound, fresh: (pct > 98) };
      if(pct > 0 && pct < 100 && dnow > 0){
        var fullHp = bossMaxHp();
        if(fullHp > 0){
          res.full = Math.round(fullHp);
          var rest = fullHp * pct / 100;
          if(rest > 0){
            var raw = Math.max(1, rest / dnow);
            var now2 = Date.now();
            if(etaLast > 0 && raw > etaLast * 2) raw = etaLast * 2;
            if(etaLast > 0 && raw < etaLast / 2) raw = etaLast / 2;
            if(etaLast > 0 && (now2 - etaLastAt) < 20000) raw = etaLast * 0.65 + raw * 0.35;   // 平滑，别一秒一个数
            etaLast = raw; etaLastAt = now2;
            res.eta = Math.max(1, Math.round(raw));
          }
        }
      }
      return res;
    }catch(e){ return null; }
  }
  function movesOf(name){
    try{
      var o = window.__pcOutput;
      var m = (o && o.moves) ? o.moves[name] : null;
      return m || [];
    }catch(e){ return []; }
  }
  function outputMap(){
    try{
      var o = window.__pcOutput;
      if(!o) return {};
      var cur = o.cur || {}, last = o.last || {};
      var m = {}, k;
      // 战斗中用本场数据；不在战斗中就用上一场的最终数据（两者不混，避免看着像一直在叠加）
      if(o.live){
        for(k in cur) if(cur[k]) m[k] = cur[k];
      }else{
        for(k in last) if(last[k]) m[k] = last[k];
      }
      return m;
    }catch(e){ return {}; }
  }
  // 秒伤 = 这只的本场总伤害 / 本关已用时长，和顶部「DPS」面板同一口径，加起来接近本关 DPS
  function dpsMap(){
    try{
      var o = window.__pcOutput;
      if(!o) return {};
      var el = o.elapsed || 0;
      if(!el) return (o.live ? o.dps : o.lastDps) || {};
      var src = o.live ? (o.cur || {}) : (o.last || {});
      var m = {};
      for(var k in src){
        if(!Object.prototype.hasOwnProperty.call(src, k)) continue;
        if(!src[k]) continue;
        m[k] = Math.round(src[k] / el);
      }
      return m;
    }catch(e){ return {}; }
  }
  function sortMode(){
    try{
      var v = localStorage.getItem('pcAssistSort');
      if(v === 'dps' || v === 'sdps') return v;
      return 'type';
    }catch(e){ return 'type'; }
  }
  function setSortMode(v){ try{ localStorage.setItem('pcAssistSort', v); }catch(e){} }
  // 挂机前提：队伍是否满 6 只、球还剩多少
  function bagInfo(){
    try{
      var st = JSON.parse(localStorage.getItem('gachamon-save-v1') || '{}');
      var teamN = (st.team || []).length;
      var ball = '';
      var bp = document.querySelector('#bag-panel');
      if(bp){
        var m = String(bp.innerText || '').match(/[×x]\s?([\d,]{2,})/);
        if(m) ball = m[1];
      }
      return { team: teamN, ball: ball };
    }catch(e){ return null; }
  }
  // 挂机回来那张「Welcome back」结算卡：存摘要，方便回看打了多久/赚多少/有没有抓传说
  var lastIdleTxt = '';
  function catchIdle(){
    try{
      var h = document.querySelector('.dc-head');
      if(!h || !h.parentElement) return;
      var t = String(h.parentElement.innerText || '').replace(/\s+/g, ' ').trim();
      if(!t || t.indexOf('Welcome back') < 0) return;
      var won = (t.match(/Battles won\s*(\d+)/i) || [])[1] || '';
      var money = (t.match(/\+\s*([\d,]+)\s*₽/) || [])[1] || '';
      var away = (t.match(/away\s*(\d+\s*(?:min|h|hour)[a-z]*)/i) || [])[1] || '';
      var rare = '';
      var lc = t.match(/LEGENDARY CAUGHT\s*([A-Za-z][A-Za-z.'-]{1,13})/i);
      if(!lc) lc = t.match(/SHINY CAUGHT\s*([A-Za-z][A-Za-z.'-]{1,13})/i);
      if(lc) rare = lc[1].trim();
      // 同一张结算卡会随等级动画刷新几次文本，按关键字段去重
      var key = [away, won, money, rare].join('|');
      if(key === lastIdleTxt) return;
      lastIdleTxt = key;
      var rec = { at: Date.now(), away: away.trim(), won: won, money: money, rare: rare, txt: t.slice(0, 260) };
      var a = [];
      try{ a = JSON.parse(localStorage.getItem('pcIdleLog') || '[]') || []; }catch(e){ a = []; }
      a.unshift(rec);
      if(a.length > 8) a = a.slice(0, 8);
      localStorage.setItem('pcIdleLog', JSON.stringify(a));
    }catch(e){}
  }
  function todayStr(){
    var d = new Date();
    return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
  }
  // 今日待办（只读存档里的日期字段判断做没做，不代点）
  function dailyTodo(){
    try{
      var s = JSON.parse(localStorage.getItem('gachamon-save-v1') || '{}');
      var today = todayStr(), items = [];
      function chk(n, done){ items.push({ n: n, done: !!done }); }
      chk('抽奖', s.dayDraw && s.dayDraw.day === today);
      chk('地下', s.under && s.under.day === today);
      chk('世界', s.worldDay && s.worldDay.d === today);
      chk('花园', String(s.fgDay || '') === today);
      var fa = (s.feed && s.feed.at) || 0, fok = false;
      if(fa){
        var fd = new Date(fa);
        fok = (fd.getFullYear() + '-' + ('0' + (fd.getMonth() + 1)).slice(-2) + '-' + ('0' + fd.getDate()).slice(-2)) === today;
      }
      chk('喂食', fok);
      return items;
    }catch(e){ return []; }
  }
  // 挂机停了的最直接信号：页面已经好几分钟没有任何战斗动作
  function stallMin(){
    try{
      var t = window.__pcLastAct || 0;
      if(!t) return 0;
      var d = Date.now() - t;
      return d > 0 ? Math.floor(d / 60000) : 0;
    }catch(e){ return 0; }
  }
  // 上次挂机的效率：每分钟几场、每分钟多少钱
  function idleRate(rec){
    try{
      var m = String(rec.away || '').match(/(\d+)\s*(min|h|hour)/i);
      if(!m) return '';
      var min = parseInt(m[1], 10) * (/min/i.test(m[2]) ? 1 : 60);
      if(!min) return '';
      var won = parseInt(rec.won || '0', 10);
      var money = parseInt(String(rec.money || '0').replace(/,/g, ''), 10);
      var out = [];
      if(won) out.push((Math.round(won / min * 10) / 10) + ' 场/分');
      if(money) out.push(Math.round(money / min) + '₽/分');
      return out.join(' · ');
    }catch(e){ return ''; }
  }
  function lastIdle(){
    try{
      var a = JSON.parse(localStorage.getItem('pcIdleLog') || '[]');
      return (a && a.length) ? a[0] : null;
    }catch(e){ return null; }
  }
  function teamRows(){
    try{ return [].slice.call(document.querySelectorAll('#team-rail .tr-row')); }catch(e){ return []; }
  }
  // 场上还剩几只没倒（防翻车：只剩 1-2 只时提醒）
  function aliveCount(){
    var r = teamRows(), n = 0, i;
    for(i = 0; i < r.length; i++) if(!r[i].classList.contains('ko')) n++;
    return n;
  }
  // 下一只会自动上场的（按队伍顺序跳过已倒下的），顺带算它会不会被 Boss 克
  function nextUp(){
    try{
      var rows = teamRows();
      if(!rows.length) return null;
      var ai = -1, i;
      for(i = 0; i < rows.length; i++) if(rows[i].classList.contains('active')) ai = i;
      for(var j = 1; j <= rows.length; j++){
        var r = rows[(ai + j) % rows.length];
        if(!r || r.classList.contains('ko')) continue;
        var uid = r.getAttribute('data-uid'), id = UID2ID[uid];
        var nm = (id && PCDEX[id]) ? PCDEX[id][0] : String(r.getAttribute('title') || '').split('—')[0].trim();
        var taken = 0;
        if(id && PCDEX[id]){
          var bt = activeBossTypes(), ty = PCDEX[id][1];
          for(var q = 0; q < bt.length; q++){ var v = eff(bt[q], ty); if(v > taken) taken = v; }
        }
        return { name: nm, taken: taken };
      }
      return null;
    }catch(e){ return null; }
  }
  // 敌方身上的异常状态（中毒/睡眠会持续掉血，ETA 会更快）
  function enemyState(){
    try{
      var e = document.querySelector('#enemy-slot .enemy:not(.fxclone)');
      if(!e) return '';
      var c = String(e.className || ''), out = [], k;
      var map = {psn:'中毒', sleep:'睡眠', slp:'睡眠', brn:'烧伤', par:'麻痹', frz:'冰冻', tox:'剧毒'};
      for(k in map) if(c.indexOf('st-' + k) >= 0) out.push(map[k]);
      var m = String(e.innerText || '').match(/(\d+)\s*(PSN|SLP|BRN|PAR|FRZ|TOX)/);
      if(m){ var nm2 = ({PSN:'中毒',SLP:'睡眠',BRN:'烧伤',PAR:'麻痹',FRZ:'冰冻',TOX:'剧毒'})[m[2]]; if(out.indexOf(nm2) < 0) out.push(nm2 + m[1]); }
      return out.join('·');
    }catch(e){ return ''; }
  }
  // 当前在场的那只（左侧队伍栏 active 行）
  function activeName(){
    try{
      var r = document.querySelector('#team-rail .tr-row.active');
      if(!r) return '';
      var uid = r.getAttribute('data-uid') || '', id = UID2ID[uid];
      if(id && PCDEX[id]) return PCDEX[id][0];
      return String(r.getAttribute('title') || '').split('—')[0].trim();
    }catch(e){ return ''; }
  }
  function rank(){
    var bt = activeBossTypes();
    var secMap = {}, secFMap = {}, knownMap = {};
    try{
      var bi0 = basisInfo(), rest0 = restHpNow(), list0 = myMons(), i0;
      var bt0 = activeBossTypes();
      for(i0 = 0; i0 < list0.length; i0++){
        var mm0 = list0[i0]; if(!mm0 || !PCDEX[mm0.id]) continue;
        var nm0 = PCDEX[mm0.id][0];
        if(secMap[nm0] !== undefined) continue;
        var ty0 = PCDEX[mm0.id][1], b0 = 0, tk0 = 0, k0, q0;
        for(k0 = 0; k0 < ty0.length; k0++){
          if(bt0.length){ var v0 = eff(ty0[k0], bt0); if(v0 > b0) b0 = v0; }
          for(q0 = 0; q0 < bt0.length; q0++){ var tv0 = eff(bt0[q0], ty0[k0]); if(tv0 > tk0) tk0 = tv0; }
        }
        var e0 = estOf(nm0, bi0.lvMax[nm0] || mm0.level || 1, b0, tk0, bi0, rest0);
        secMap[nm0] = e0.sec; secFMap[nm0] = e0.secF; knownMap[nm0] = e0.known ? 1 : 0;
      }
    }catch(e0b){}
    var dmg = outputMap();
    var dps = dpsMap();
    var kk = 0.55;
    try{ var ua = basisInfo().uAvg; if(ua > 0) kk = ua / 90; }catch(e){}
    var out = myMons().map(function(m){
      var types = PCDEX[m.id][1], best = bt.length ? -1 : 0;
      for(var i = 0; i < types.length && bt.length; i++){ var v = eff(types[i], bt); if(v > best) best = v; }
      // 反向：Boss 的属性打我，取最痛的那个（>1 就是会被克制，容易先倒）
      var taken = 0;
      for(var q = 0; q < bt.length; q++){ var tv = eff(bt[q], types); if(tv > taken) taken = tv; }
      var nm = PCDEX[m.id][0];
      // 没有实测数据时用种族值给个「预计秒伤」，让列表在开打前也能比较
      var estD = Math.round(kk * statsPow(PCSPS[m.id], m.level || 1) * (best > 0 ? best : 1) * (taken > 1 ? 0.6 : 1));
      return {name: nm, types: types, level: m.level || 1, mult: best, dmg: dmg[nm] || 0, dps: dps[nm] || 0, estD: estD, taken: taken, sec: secMap[nm] || 0, secF: secFMap[nm] || 0, known: knownMap[nm] || 0};
    });
    var seen = {}, merged = [];
    for(var q = 0; q < out.length; q++){
      var it2 = out[q];
      var g = seen[it2.name];
      if(g){
        g.cnt++;
        if((it2.level || 0) > (g.level || 0)) { g.level = it2.level; g.types = it2.types; g.mult = it2.mult; }
      } else {
        it2.cnt = 1;
        seen[it2.name] = it2;
        merged.push(it2);
      }
    }
    out = merged;
    var smd = sortMode();
    if(smd === 'sdps'){
      out.sort(function(a, b){ return ((b.dps || b.estD) - (a.dps || a.estD)) || (b.dmg - a.dmg) || (b.level - a.level); });
    } else if(smd === 'dps'){
      out.sort(function(a, b){ return ((b.dmg || b.estD) - (a.dmg || a.estD)) || (b.mult - a.mult) || (b.level - a.level); });
    } else {
      out.sort(function(a, b){
        if((b.mult - a.mult) !== 0) return b.mult - a.mult;
        if(a.sec && b.sec && a.sec !== b.sec) return a.sec - b.sec;
        var da = a.dps || a.estD || 0, db = b.dps || b.estD || 0;
        if(db !== da) return db - da;         // 同样克制时，越能打的排前面
        return (b.level - a.level);
      });
    }
    return out;
  }
  // ---- 排阵：算出最优上阵顺序写成「计划」，App 下次启动时先改档再读档，队伍就按它上阵 ----
  var flashMsg = '', flashAt = 0;
  function flash(t){ flashMsg = t; flashAt = Date.now(); lastHtml = ''; }
  function orderOn(){ try{ return localStorage.getItem('pcAutoOrder') === '1'; }catch(e){ return false; } }
  function setOrderOn(v){ try{ localStorage.setItem('pcAutoOrder', v ? '1' : '0'); }catch(e){} }
  function saveGet(){ try{ return JSON.parse(localStorage.getItem('gachamon-save-v1') || '{}'); }catch(e){ return null; } }
  // ---- 全队模拟（v1.9.1）：估算「换这只上阵还要几秒」，按预计用时排最快 ----
  // 口径：亲眼看到的秒伤 ÷ 它自身对 Boss 的克制倍率 = 这只的「每级 ×1 基准」，
  //       再乘别的宠对当前 Boss 的倍率，就是它上阵后大概打多快；没实测过的按同队基准 × 等级折算。
  function basisInfo(){
    try{
      var dm = {};
      try{ dm = dpsMap(); }catch(e){}
      var list = myMons(), bt = activeBossTypes();
      var per = {}, lvMax = {}, i, k;
      for(i = 0; i < list.length; i++){
        var m = list[i]; if(!m || !PCDEX[m.id]) continue;
        var nm = PCDEX[m.id][0], lv = m.level || 1;
        if(!lvMax[nm] || lv > lvMax[nm]) lvMax[nm] = lv;
        if(per[nm]) continue;
        var types = PCDEX[m.id][1], best = 0;
        for(k = 0; k < types.length; k++){ if(bt.length){ var v = eff(types[k], bt); if(v > best) best = v; } }
        var mul = bt.length ? (best > 0 ? best : 1) : 1;
        var seen = dm[nm] || 0;   // 用与列表同一口径的秒伤，避免「秒伤高却更慢」的自相矛盾
        per[nm] = { mul: mul, seen: seen };
      }
      var sum = 0, n = 0;
      for(var pn in per){
        if(!per[pn].seen) continue;
        sum += (per[pn].seen / per[pn].mul) / (lvMax[pn] || 1); n++;
      }
      return {uAvg: n ? (sum / n) : 0, per: per, lvMax: lvMax, n: n};
    }catch(e){ return {uAvg: 0, per: {}, lvMax: {}, n: 0}; }
  }
  // 敌方还剩多少血（绝对值估算）
  function restHpNow(){
    try{
      var et = etaInfo();
      if(et && et.pct > 0 && et.pct < 100 && et.full > 0){
        return Math.max(0, Math.round(et.full * et.pct / 100));
      }
    }catch(e){}
    return 0;
  }
  function statsPow(sp, lv){
    // 种族值折成「相对输出」：攻/特攻取高，耐久加成，等级折算
    if(!sp) return (lv || 1) * 0.8;
    var powS = Math.max(sp[1], sp[3]);
    var bulk = (sp[0] + sp[2] + sp[4]) / 3;
    var lvF = 0.4 + 0.6 * Math.min(1, (lv || 1) / 100);
    return powS * lvF * (1 + bulk / 300);
  }
  function estOf(name, lv, mult, taken, bi, restHp, sp){
    var seen = (bi.per[name] && bi.per[name].seen) ? bi.per[name].seen : 0;
    var mul = mult > 0 ? mult : 1;
    var k = bi.uAvg > 0 ? (bi.uAvg / 90) : 0.55;   // 用实测均值校准「种族值 → 秒伤」
    var basis = seen > 0 ? (seen / mul) : (k * statsPow(sp, lv));
    var ed = basis * mul;
    if(taken > 1) ed = ed / (1 + (taken - 1) * 0.55);   // 会被打倒，折算掉换人空转（实机被 2 倍克的全队 50 秒就没了）
    var sf = (restHp > 0 && ed > 0) ? (restHp / ed) : 0;
    return {est: Math.round(ed), sec: sf ? Math.max(1, Math.round(sf)) : 0, secF: sf, known: seen > 0};
  }
  function simModel(sv){
    try{
      var s = sv || saveGet(); if(!s) return null;
      var team = (s.team || []).slice(); if(!team.length) return null;
      var mons = {}; (s.mons || []).forEach(function(m){ if(m && m.uid) mons[m.uid] = m; });
      var bt = activeBossTypes(), bi = basisInfo(), restHp = restHpNow();
      var rows = [], i, k, q;
      for(i = 0; i < team.length; i++){
        var uid = team[i], m = mons[uid];
        if(!m || !PCDEX[m.id]){ rows.push({uid: uid, name: '', mult: 0, taken: 0, lv: 1, est: 0, sec: 0, known: false}); continue; }
        var types = PCDEX[m.id][1], best = 0, taken = 0;
        for(k = 0; k < types.length; k++){
          if(bt.length){ var v = eff(types[k], bt); if(v > best) best = v; }
          for(q = 0; q < bt.length; q++){ var tv = eff(bt[q], types[k]); if(tv > taken) taken = tv; }
        }
        var nm = PCDEX[m.id][0], lv = m.level || 1;
        var e1 = estOf(nm, lv, best, taken, bi, restHp, PCSPS[m.id]);
        rows.push({uid: uid, name: nm, mult: best, taken: taken, lv: lv, est: e1.est, sec: e1.sec, secF: e1.secF, known: e1.known});
      }
      rows.sort(function(a, b){
        if(a.sec && b.sec) return (a.sec - b.sec) || (b.est - a.est);
        if(a.sec) return -1; if(b.sec) return 1;
        return (b.est - a.est) || (b.mult - a.mult) || (b.lv - a.lv);
      });
      return {rows: rows, restHp: restHp, unitAvg: bi.uAvg};
    }catch(e){ return null; }
  }
  function simSecOf(name){
    try{
      var sm = simModel(); if(!sm) return 0;
      for(var i = 0; i < sm.rows.length; i++) if(sm.rows[i].name === name) return sm.rows[i].sec;
    }catch(e){}
    return 0;
  }
  // 全仓库（不只队伍 6 只）的「换它上阵 ≈ 几秒」，用于列表展示
  function simSecAll(){
    try{
      var sm = simModel(); if(!sm) return {};
      var bi = basisInfo(), bt = activeBossTypes(), restHp = restHpNow();
      var out = {}, list = myMons(), i, k, q;
      for(i = 0; i < list.length; i++){
        var m = list[i]; if(!m || !PCDEX[m.id]) continue;
        var nm = PCDEX[m.id][0];
        if(out[nm] !== undefined) continue;
        var types = PCDEX[m.id][1], best = 0, taken = 0;
        for(k = 0; k < types.length; k++){
          if(bt.length){ var v = eff(types[k], bt); if(v > best) best = v; }
          for(q = 0; q < bt.length; q++){ var tv = eff(bt[q], types[k]); if(tv > taken) taken = tv; }
        }
        var e2 = estOf(nm, bi.lvMax[nm] || m.level || 1, best, taken, bi, restHp, PCSPS[m.id]);
        out[nm] = e2.sec;
      }
      return out;
    }catch(e){ return {}; }
  }
  // ---- 按 Boss 记的实测秒伤（同一只 Boss 打过一次后，下次直接用真数据排序）----
  function bossKey(){
    try{
      var nm = domBossName() || (bossNow && bossNow.name) || '';
      var ty = domBossTypes(); if(!ty.length && bossNow && bossNow.types) ty = bossNow.types;
      if(!nm && !ty.length) return '';
      return nm + '|' + (ty || []).join(',');
    }catch(e){ return ''; }
  }
  function bossDpsStore(){
    try{ var v = JSON.parse(localStorage.getItem('pcBossDps') || '{}'); return (v && typeof v === 'object') ? v : {}; }catch(e){ return {}; }
  }
  function saveBossDps(){
    try{
      var o = window.__pcOutput; if(!o) return;
      if(!o.elapsed || o.elapsed < 5) return;   // 开打不足 5 秒的先不记（数太飘）
      var k = bossKey(); if(!k || k.indexOf('|') < 0) return;
      var dm = dpsMap(), all = bossDpsStore(), cur = all[k] || {};
      for(var n in dm){ if(!dm[n]) continue; if(!cur[n] || dm[n] > cur[n]) cur[n] = dm[n]; }
      all[k] = cur;
      localStorage.setItem('pcBossDps', JSON.stringify(all));
    }catch(e){}
  }
  // 种族值 [hp,atk,def,spa,spd,spe]（从游戏数据表抽出，用于估真实输出/耐久）
  var PCSPS={1:[45,49,49,65,65,45],2:[60,62,63,80,80,60],3:[80,82,83,100,100,80],4:[39,52,43,60,50,65],5:[58,64,58,80,65,80],6:[78,84,78,109,85,100],7:[44,48,65,50,64,43],8:[59,63,80,65,80,58],9:[79,83,100,85,105,78],10:[45,30,35,20,20,45],11:[50,20,55,25,25,30],12:[60,45,50,90,80,70],13:[40,35,30,20,20,50],14:[45,25,50,25,25,35],15:[65,90,40,45,80,75],16:[40,45,40,35,35,56],17:[63,60,55,50,50,71],18:[83,80,75,70,70,101],19:[30,56,35,25,35,72],20:[55,81,60,50,70,97],21:[40,60,30,31,31,70],22:[65,90,65,61,61,100],23:[35,60,44,40,54,55],24:[60,95,69,65,79,80],25:[35,55,40,50,50,90],26:[60,90,55,90,80,110],27:[50,75,85,20,30,40],28:[75,100,110,45,55,65],29:[55,47,52,40,40,41],30:[70,62,67,55,55,56],31:[90,92,87,75,85,76],32:[46,57,40,40,40,50],33:[61,72,57,55,55,65],34:[81,102,77,85,75,85],35:[70,45,48,60,65,35],36:[95,70,73,95,90,60],37:[38,41,40,50,65,65],38:[73,76,75,81,100,100],39:[115,45,20,45,25,20],40:[140,70,45,85,50,45],41:[40,45,35,30,40,55],42:[75,80,70,65,75,90],43:[45,50,55,75,65,30],44:[60,65,70,85,75,40],45:[75,80,85,110,90,50],46:[35,70,55,45,55,25],47:[60,95,80,60,80,30],48:[60,55,50,40,55,45],49:[70,65,60,90,75,90],50:[10,55,25,35,45,95],51:[35,100,50,50,70,120],52:[40,45,35,40,40,90],53:[65,70,60,65,65,115],54:[50,52,48,65,50,55],55:[80,82,78,95,80,85],56:[40,80,35,35,45,70],57:[65,105,60,60,70,95],58:[55,70,45,70,50,60],59:[90,110,80,100,80,95],60:[40,50,40,40,40,90],61:[65,65,65,50,50,90],62:[90,95,95,70,90,70],63:[25,20,15,105,55,90],64:[40,35,30,120,70,105],65:[55,50,45,135,95,120],66:[70,80,50,35,35,35],67:[80,100,70,50,60,45],68:[90,130,80,65,85,55],69:[50,75,35,70,30,40],70:[65,90,50,85,45,55],71:[80,105,65,100,70,70],72:[40,40,35,50,100,70],73:[80,70,65,80,120,100],74:[40,80,100,30,30,20],75:[55,95,115,45,45,35],76:[80,120,130,55,65,45],77:[50,85,55,65,65,90],78:[65,100,70,80,80,105],79:[90,65,65,40,40,15],80:[95,75,110,100,80,30],81:[25,35,70,95,55,45],82:[50,60,95,120,70,70],83:[52,90,55,58,62,60],84:[35,85,45,35,35,75],85:[60,110,70,60,60,110],86:[65,45,55,45,70,45],87:[90,70,80,70,95,70],88:[80,80,50,40,50,25],89:[105,105,75,65,100,50],90:[30,65,100,45,25,40],91:[50,95,180,85,45,70],92:[30,35,30,100,35,80],93:[45,50,45,115,55,95],94:[60,65,60,130,75,110],95:[35,45,160,30,45,70],96:[60,48,45,43,90,42],97:[85,73,70,73,115,67],98:[30,105,90,25,25,50],99:[55,130,115,50,50,75],100:[40,30,50,55,55,100],101:[60,50,70,80,80,150],102:[60,40,80,60,45,40],103:[95,95,85,125,75,55],104:[50,50,95,40,50,35],105:[60,80,110,50,80,45],106:[50,120,53,35,110,87],107:[50,105,79,35,110,76],108:[90,55,75,60,75,30],109:[40,65,95,60,45,35],110:[65,90,120,85,70,60],111:[80,85,95,30,30,25],112:[105,130,120,45,45,40],113:[250,5,5,35,105,50],114:[65,55,115,100,40,60],115:[105,95,80,40,80,90],116:[30,40,70,70,25,60],117:[55,65,95,95,45,85],118:[45,67,60,35,50,63],119:[80,92,65,65,80,68],120:[30,45,55,70,55,85],121:[60,75,85,100,85,115],122:[40,45,65,100,120,90],123:[70,110,80,55,80,105],124:[65,50,35,115,95,95],125:[65,83,57,95,85,105],126:[65,95,57,100,85,93],127:[65,125,100,55,70,85],128:[75,100,95,40,70,110],129:[20,10,55,15,20,80],130:[95,125,79,60,100,81],131:[130,85,80,85,95,60],132:[48,48,48,48,48,48],133:[55,55,50,45,65,55],134:[130,65,60,110,95,65],135:[65,65,60,110,95,130],136:[65,130,60,95,110,65],137:[65,60,70,85,75,40],138:[35,40,100,90,55,35],139:[70,60,125,115,70,55],140:[30,80,90,55,45,55],141:[60,115,105,65,70,80],142:[80,105,65,60,75,130],143:[160,110,65,65,110,30],144:[90,85,100,95,125,85],145:[90,90,85,125,90,100],146:[90,100,90,125,85,90],147:[41,64,45,50,50,50],148:[61,84,65,70,70,70],149:[91,134,95,100,100,80],150:[106,110,90,154,90,130],151:[100,100,100,100,100,100],152:[45,49,65,49,65,45],153:[60,62,80,63,80,60],154:[80,82,100,83,100,80],155:[39,52,43,60,50,65],156:[58,64,58,80,65,80],157:[78,84,78,109,85,100],158:[50,65,64,44,48,43],159:[65,80,80,59,63,58],160:[85,105,100,79,83,78],161:[35,46,34,35,45,20],162:[85,76,64,45,55,90],163:[60,30,30,36,56,50],164:[100,50,50,86,96,70],165:[40,20,30,40,80,55],166:[55,35,50,55,110,85],167:[40,60,40,40,40,30],168:[70,90,70,60,70,40],169:[85,90,80,70,80,130],170:[75,38,38,56,56,67],171:[125,58,58,76,76,67],172:[20,40,15,35,35,60],173:[50,25,28,45,55,15],174:[90,30,15,40,20,15],175:[35,20,65,40,65,20],176:[55,40,85,80,105,40],177:[40,50,45,70,45,70],178:[65,75,70,95,70,95],179:[55,40,40,65,45,35],180:[70,55,55,80,60,45],181:[90,75,85,115,90,55],182:[75,80,95,90,100,50],183:[70,20,50,20,50,40],184:[100,50,80,60,80,50],185:[70,100,115,30,65,30],186:[90,75,75,90,100,70],187:[35,35,40,35,55,50],188:[55,45,50,45,65,80],189:[75,55,70,55,95,110],190:[55,70,55,40,55,85],191:[30,30,30,30,30,30],192:[75,75,55,105,85,30],193:[65,65,45,75,45,95],194:[55,45,45,25,25,15],195:[95,85,85,65,65,35],196:[65,65,60,130,95,110],197:[95,65,110,60,130,65],198:[60,85,42,85,42,91],199:[95,75,80,100,110,30],200:[60,60,60,85,85,85],201:[48,72,48,72,48,48],202:[190,33,58,33,58,33],203:[70,80,65,90,65,85],204:[50,65,90,35,35,15],205:[75,90,140,60,60,40],206:[100,70,70,65,65,45],207:[65,75,105,35,65,85],208:[75,85,200,55,65,30],209:[60,80,50,40,40,30],210:[90,120,75,60,60,45],211:[65,95,85,55,55,85],212:[70,130,100,55,80,65],213:[20,10,230,10,230,5],214:[80,125,75,40,95,85],215:[55,95,55,35,75,115],216:[60,80,50,50,50,40],217:[90,130,75,75,75,55],218:[40,40,40,70,40,20],219:[60,50,120,90,80,30],220:[50,50,40,30,30,50],221:[100,100,80,60,60,50],222:[65,55,95,65,95,35],223:[35,65,35,65,35,65],224:[75,105,75,105,75,45],225:[45,55,45,65,45,75],226:[85,40,70,80,140,70],227:[65,80,140,40,70,70],228:[45,60,30,80,50,65],229:[75,90,50,110,80,95],230:[75,95,95,95,95,85],231:[90,60,60,40,40,40],232:[90,120,120,60,60,50],233:[85,80,90,105,95,60],234:[73,95,62,85,65,85],235:[55,20,35,20,45,75],236:[35,35,35,35,35,35],237:[50,95,95,35,110,70],238:[45,30,15,85,65,65],239:[45,63,37,65,55,95],240:[45,75,37,70,55,83],241:[95,80,105,40,70,100],242:[255,10,10,75,135,55],243:[90,85,75,115,100,115],244:[115,115,85,90,75,100],245:[100,75,115,90,115,85],246:[50,64,50,45,50,41],247:[70,84,70,65,70,51],248:[100,134,110,95,100,61],249:[106,90,130,90,154,110],250:[106,130,90,110,154,90],251:[100,100,100,100,100,100],252:[40,45,35,65,55,70],253:[50,65,45,85,65,95],254:[70,85,65,105,85,120],255:[45,60,40,70,50,45],256:[60,85,60,85,60,55],257:[80,120,70,110,70,80],258:[50,70,50,50,50,40],259:[70,85,70,60,70,50],260:[100,110,90,85,90,60],261:[35,55,35,30,30,35],262:[70,90,70,60,60,70],263:[38,30,41,30,41,60],264:[78,70,61,50,61,100],265:[45,45,35,20,30,20],266:[50,35,55,25,25,15],267:[60,70,50,100,50,65],268:[50,35,55,25,25,15],269:[60,50,70,50,90,65],270:[40,30,30,40,50,30],271:[60,50,50,60,70,50],272:[80,70,70,90,100,70],273:[40,40,50,30,30,30],274:[70,70,40,60,40,60],275:[90,100,60,90,60,80],276:[40,55,30,30,30,85],277:[60,85,60,75,50,125],278:[40,30,30,55,30,85],279:[60,50,100,95,70,65],280:[28,25,25,45,35,40],281:[38,35,35,65,55,50],282:[68,65,65,125,115,80],283:[40,30,32,50,52,65],284:[70,60,62,100,82,80],285:[60,40,60,40,60,35],286:[60,130,80,60,60,70],287:[60,60,60,35,35,30],288:[80,80,80,55,55,90],289:[150,160,100,95,65,100],290:[31,45,90,30,30,40],291:[61,90,45,50,50,160],292:[1,90,45,30,30,40],293:[64,51,23,51,23,28],294:[84,71,43,71,43,48],295:[104,91,63,91,73,68],296:[72,60,30,20,30,25],297:[144,120,60,40,60,50],298:[50,20,40,20,40,20],299:[30,45,135,45,90,30],300:[50,45,45,35,35,50],301:[70,65,65,55,55,90],302:[50,75,75,65,65,50],303:[50,85,85,55,55,50],304:[50,70,100,40,40,30],305:[60,90,140,50,50,40],306:[70,110,180,60,60,50],307:[30,40,55,40,55,60],308:[60,60,75,60,75,80],309:[40,45,40,65,40,65],310:[70,75,60,105,60,105],311:[60,50,40,85,75,95],312:[60,40,50,75,85,95],313:[65,73,75,47,85,85],314:[65,47,75,73,85,85],315:[50,60,45,100,80,65],316:[70,43,53,43,53,40],317:[100,73,83,73,83,55],318:[45,90,20,65,20,65],319:[70,120,40,95,40,95],320:[130,70,35,70,35,60],321:[170,90,45,90,45,60],322:[60,60,40,65,45,35],323:[70,100,70,105,75,40],324:[70,85,140,85,70,20],325:[60,25,35,70,80,60],326:[80,45,65,90,110,80],327:[60,60,60,60,60,60],328:[45,100,45,45,45,10],329:[50,70,50,50,50,70],330:[80,100,80,80,80,100],331:[50,85,40,85,40,35],332:[70,115,60,115,60,55],333:[45,40,60,40,75,50],334:[75,70,90,70,105,80],335:[73,115,60,60,60,90],336:[73,100,60,100,60,65],337:[90,55,65,95,85,70],338:[90,95,85,55,65,70],339:[50,48,43,46,41,60],340:[110,78,73,76,71,60],341:[43,80,65,50,35,35],342:[63,120,85,90,55,55],343:[40,40,55,40,70,55],344:[60,70,105,70,120,75],345:[66,41,77,61,87,23],346:[86,81,97,81,107,43],347:[45,95,50,40,50,75],348:[75,125,100,70,80,45],349:[20,15,20,10,55,80],350:[95,60,79,100,125,81],351:[70,70,70,70,70,70],352:[60,90,70,60,120,40],353:[44,75,35,63,33,45],354:[64,115,65,83,63,65],355:[20,40,90,30,90,25],356:[40,70,130,60,130,25],357:[99,68,83,72,87,51],358:[75,50,80,95,90,65],359:[65,130,60,75,60,75],360:[95,23,48,23,48,23],361:[50,50,50,50,50,50],362:[80,80,80,80,80,80],363:[70,40,50,55,50,25],364:[90,60,70,75,70,45],365:[110,80,90,95,90,65],366:[35,64,85,74,55,32],367:[55,104,105,94,75,52],368:[55,84,105,114,75,52],369:[100,90,130,45,65,55],370:[43,30,55,40,65,97],371:[45,75,60,40,30,50],372:[65,95,100,60,50,50],373:[95,135,80,110,80,100],374:[40,55,80,35,60,30],375:[60,75,100,55,80,50],376:[80,135,130,95,90,70],377:[80,100,200,50,100,50],378:[80,50,100,100,200,50],379:[80,75,150,75,150,50],380:[80,80,90,110,130,110],381:[80,90,80,130,110,110],382:[100,100,90,150,140,90],383:[100,150,140,100,90,90],384:[105,150,90,150,90,95],385:[100,100,100,100,100,100],386:[50,150,50,150,50,150],387:[55,68,64,45,55,31],388:[75,89,85,55,65,36],389:[95,109,105,75,85,56],390:[44,58,44,58,44,61],391:[64,78,52,78,52,81],392:[76,104,71,104,71,108],393:[53,51,53,61,56,40],394:[64,66,68,81,76,50],395:[84,86,88,111,101,60],396:[40,55,30,30,30,60],397:[55,75,50,40,40,80],398:[85,120,70,50,60,100],399:[59,45,40,35,40,31],400:[79,85,60,55,60,71],401:[37,25,41,25,41,25],402:[77,85,51,55,51,65],403:[45,65,34,40,34,45],404:[60,85,49,60,49,60],405:[80,120,79,95,79,70],406:[40,30,35,50,70,55],407:[60,70,65,125,105,90],408:[67,125,40,30,30,58],409:[97,165,60,65,50,58],410:[30,42,118,42,88,30],411:[60,52,168,47,138,30],412:[40,29,45,29,45,36],413:[60,59,85,79,105,36],414:[70,94,50,94,50,66],415:[30,30,42,30,42,70],416:[70,80,102,80,102,40],417:[60,45,70,45,90,95],418:[55,65,35,60,30,85],419:[85,105,55,85,50,115],420:[45,35,45,62,53,35],421:[70,60,70,87,78,85],422:[76,48,48,57,62,34],423:[111,83,68,92,82,39],424:[75,100,66,60,66,115],425:[90,50,34,60,44,70],426:[150,80,44,90,54,80],427:[55,66,44,44,56,85],428:[65,76,84,54,96,105],429:[60,60,60,105,105,105],430:[100,125,52,105,52,71],431:[49,55,42,42,37,85],432:[71,82,64,64,59,112],433:[45,30,50,65,50,45],434:[63,63,47,41,41,74],435:[103,93,67,71,61,84],436:[57,24,86,24,86,23],437:[67,89,116,79,116,33],438:[50,80,95,10,45,10],439:[20,25,45,70,90,60],440:[100,5,5,15,65,30],441:[76,65,45,92,42,91],442:[50,92,108,92,108,35],443:[58,70,45,40,45,42],444:[68,90,65,50,55,82],445:[108,130,95,80,85,102],446:[135,85,40,40,85,5],447:[40,70,40,35,40,60],448:[70,110,70,115,70,90],449:[68,72,78,38,42,32],450:[108,112,118,68,72,47],451:[40,50,90,30,55,65],452:[70,90,110,60,75,95],453:[48,61,40,61,40,50],454:[83,106,65,86,65,85],455:[74,100,72,90,72,46],456:[49,49,56,49,61,66],457:[69,69,76,69,86,91],458:[45,20,50,60,120,50],459:[60,62,50,62,60,40],460:[90,92,75,92,85,60],461:[70,120,65,45,85,125],462:[70,70,115,130,90,60],463:[110,85,95,80,95,50],464:[115,140,130,55,55,40],465:[100,100,125,110,50,50],466:[75,123,67,95,85,95],467:[75,95,67,125,95,83],468:[85,50,95,120,115,80],469:[86,76,86,116,56,95],470:[65,110,130,60,65,95],471:[65,60,110,130,95,65],472:[75,95,125,45,75,95],473:[110,130,80,70,60,80],474:[85,80,70,135,75,90],475:[68,125,65,65,115,80],476:[60,55,145,75,150,40],477:[45,100,135,65,135,45],478:[70,80,70,80,70,110],479:[50,50,77,95,77,91],480:[75,75,130,75,130,95],481:[80,105,105,105,105,80],482:[75,125,70,125,70,115],483:[100,120,120,150,100,90],484:[90,120,100,150,120,100],485:[91,90,106,130,106,77],486:[110,160,110,80,110,100],487:[150,100,120,100,120,90],488:[120,70,110,75,120,85],489:[80,80,80,80,80,80],490:[100,100,100,100,100,100],491:[70,90,90,135,90,125],492:[100,100,100,100,100,100],493:[120,120,120,120,120,120],494:[100,100,100,100,100,100],495:[45,45,55,45,55,63],496:[60,60,75,60,75,83],497:[75,75,95,75,95,113],498:[65,63,45,45,45,45],499:[90,93,55,70,55,55],500:[110,123,65,100,65,65],501:[55,55,45,63,45,45],502:[75,75,60,83,60,60],503:[95,100,85,108,70,70],504:[45,55,39,35,39,42],505:[60,85,69,60,69,77],506:[45,60,45,25,45,55],507:[65,80,65,35,65,60],508:[85,110,90,45,90,80],509:[41,50,37,50,37,66],510:[64,88,50,88,50,106],511:[50,53,48,53,48,64],512:[75,98,63,98,63,101],513:[50,53,48,53,48,64],514:[75,98,63,98,63,101],515:[50,53,48,53,48,64],516:[75,98,63,98,63,101],517:[76,25,45,67,55,24],518:[116,55,85,107,95,29],519:[50,55,50,36,30,43],520:[62,77,62,50,42,65],521:[80,115,80,65,55,93],522:[45,60,32,50,32,76],523:[75,100,63,80,63,116],524:[55,75,85,25,25,15],525:[70,105,105,50,40,20],526:[85,135,130,60,80,25],527:[65,45,43,55,43,72],528:[67,57,55,77,55,114],529:[60,85,40,30,45,68],530:[110,135,60,50,65,88],531:[103,60,86,60,86,50],532:[75,80,55,25,35,35],533:[85,105,85,40,50,40],534:[105,140,95,55,65,45],535:[50,50,40,50,40,64],536:[75,65,55,65,55,69],537:[105,95,75,85,75,74],538:[120,100,85,30,85,45],539:[75,125,75,30,75,85],540:[45,53,70,40,60,42],541:[55,63,90,50,80,42],542:[75,103,80,70,80,92],543:[30,45,59,30,39,57],544:[40,55,99,40,79,47],545:[60,100,89,55,69,112],546:[40,27,60,37,50,66],547:[60,67,85,77,75,116],548:[45,35,50,70,50,30],549:[70,60,75,110,75,90],550:[70,92,65,80,55,98],551:[50,72,35,35,35,65],552:[60,82,45,45,45,74],553:[95,117,80,65,70,92],554:[70,90,45,15,45,50],555:[105,140,55,30,55,95],556:[75,86,67,106,67,60],557:[50,65,85,35,35,55],558:[70,105,125,65,75,45],559:[50,75,70,35,70,48],560:[65,90,115,45,115,58],561:[72,58,80,103,80,97],562:[38,30,85,55,65,30],563:[58,50,145,95,105,30],564:[54,78,103,53,45,22],565:[74,108,133,83,65,32],566:[55,112,45,74,45,70],567:[75,140,65,112,65,110],568:[50,50,62,40,62,65],569:[80,95,82,60,82,75],570:[40,65,40,80,40,65],571:[60,105,60,120,60,105],572:[55,50,40,40,40,75],573:[75,95,60,65,60,115],574:[45,30,50,55,65,45],575:[60,45,70,75,85,55],576:[70,55,95,95,110,65],577:[45,30,40,105,50,20],578:[65,40,50,125,60,30],579:[110,65,75,125,85,30],580:[62,44,50,44,50,55],581:[75,87,63,87,63,98],582:[36,50,50,65,60,44],583:[51,65,65,80,75,59],584:[71,95,85,110,95,79],585:[60,60,50,40,50,75],586:[80,100,70,60,70,95],587:[55,75,60,75,60,103],588:[50,75,45,40,45,60],589:[70,135,105,60,105,20],590:[69,55,45,55,55,15],591:[114,85,70,85,80,30],592:[55,40,50,65,85,40],593:[100,60,70,85,105,60],594:[165,75,80,40,45,65],595:[50,47,50,57,50,65],596:[70,77,60,97,60,108],597:[44,50,91,24,86,10],598:[74,94,131,54,116,20],599:[40,55,70,45,60,30],600:[60,80,95,70,85,50],601:[60,100,115,70,85,90],602:[35,55,40,45,40,60],603:[65,85,70,75,70,40],604:[85,115,80,105,80,50],605:[55,55,55,85,55,30],606:[75,75,75,125,95,40],607:[50,30,55,65,55,20],608:[60,40,60,95,60,55],609:[60,55,90,145,90,80],610:[46,87,60,30,40,57],611:[66,117,70,40,50,67],612:[76,147,90,60,70,97],613:[55,70,40,60,40,40],614:[95,130,80,70,80,50],615:[80,50,50,95,135,105],616:[50,40,85,40,65,25],617:[80,70,40,100,60,145],618:[109,66,84,81,99,32],619:[45,85,50,55,50,65],620:[65,125,60,95,60,105],621:[77,120,90,60,90,48],622:[59,74,50,35,50,35],623:[89,124,80,55,80,55],624:[45,85,70,40,40,60],625:[65,125,100,60,70,70],626:[95,110,95,40,95,55],627:[70,83,50,37,50,60],628:[100,123,75,57,75,80],629:[70,55,75,45,65,60],630:[110,65,105,55,95,80],631:[85,97,66,105,66,65],632:[58,109,112,48,48,109],633:[52,65,50,45,50,38],634:[72,85,70,65,70,58],635:[92,105,90,125,90,98],636:[55,85,55,50,55,60],637:[85,60,65,135,105,100],638:[91,90,129,90,72,108],639:[91,129,90,72,90,108],640:[91,90,72,90,129,108],641:[79,115,70,125,80,111],642:[79,115,70,125,80,111],643:[100,120,100,150,120,90],644:[100,150,120,120,100,90],645:[89,125,90,115,80,101],646:[125,130,90,130,90,95],647:[91,72,90,129,90,108],648:[100,77,77,128,128,90],649:[71,120,95,120,95,99],650:[56,61,65,48,45,38],651:[61,78,95,56,58,57],652:[88,107,122,74,75,64],653:[40,45,40,62,60,60],654:[59,59,58,90,70,73],655:[75,69,72,114,100,104],656:[41,56,40,62,44,71],657:[54,63,52,83,56,97],658:[72,95,67,103,71,122],659:[38,36,38,32,36,57],660:[85,56,77,50,77,78],661:[45,50,43,40,38,62],662:[62,73,55,56,52,84],663:[78,81,71,74,69,126],664:[38,35,40,27,25,35],665:[45,22,60,27,30,29],666:[80,52,50,90,50,89],667:[62,50,58,73,54,72],668:[86,68,72,109,66,106],669:[44,38,39,61,79,42],670:[54,45,47,75,98,52],671:[78,65,68,112,154,75],672:[66,65,48,62,57,52],673:[123,100,62,97,81,68],674:[67,82,62,46,48,43],675:[95,124,78,69,71,58],676:[75,80,60,65,90,102],677:[62,48,54,63,60,68],678:[74,48,76,83,81,104],679:[45,80,100,35,37,28],680:[59,110,150,45,49,35],681:[60,50,140,50,140,60],682:[78,52,60,63,65,23],683:[101,72,72,99,89,29],684:[62,48,66,59,57,49],685:[82,80,86,85,75,72],686:[53,54,53,37,46,45],687:[86,92,88,68,75,73],688:[42,52,67,39,56,50],689:[72,105,115,54,86,68],690:[50,60,60,60,60,30],691:[65,75,90,97,123,44],692:[50,53,62,58,63,44],693:[71,73,88,120,89,59],694:[44,38,33,61,43,70],695:[62,55,52,109,94,109],696:[58,89,77,45,45,48],697:[82,121,119,69,59,71],698:[77,59,50,67,63,46],699:[123,77,72,99,92,58],700:[95,65,65,110,130,60],701:[78,92,75,74,63,118],702:[67,58,57,81,67,101],703:[50,50,150,50,150,50],704:[45,50,35,55,75,40],705:[68,75,53,83,113,60],706:[90,100,70,110,150,80],707:[57,80,91,80,87,75],708:[43,70,48,50,60,38],709:[85,110,76,65,82,56],710:[49,66,70,44,55,51],711:[65,90,122,58,75,84],712:[55,69,85,32,35,28],713:[95,117,184,44,46,28],714:[40,30,35,45,40,55],715:[85,70,80,97,80,123],716:[126,131,95,131,98,99],717:[126,131,95,131,98,99],718:[108,100,121,81,95,95],719:[50,100,150,100,150,50],720:[80,110,60,150,130,70],721:[80,110,120,130,90,70]};
  var LEGEND = {144:1,145:1,146:1,150:1,151:1,243:1,244:1,245:1,249:1,250:1,251:1,377:1,378:1,379:1,380:1,381:1,382:1,383:1,384:1,385:1,386:1,480:1,481:1,482:1,483:1,484:1,485:1,486:1,487:1,488:1,489:1,490:1,491:1,492:1,493:1,494:1,638:1,639:1,640:1,641:1,642:1,643:1,644:1,645:1,646:1,647:1,648:1,649:1,716:1,717:1,718:1,719:1,720:1,721:1};
  // 团体战/异色战选队：从全仓库按「预计打完秒数」挑 6 只（同名只留最好那只）
  function bestSix(limitLegend){
    try{
      var bi = basisInfo(), bt = activeBossTypes(), i, k, q;
      var bd = bossDpsStore()[bossKey()] || {}, dm = {};
      try{ dm = dpsMap(); }catch(e){}
      var ms = myMons(), best = {};
      for(i = 0; i < ms.length; i++){
        var m = ms[i]; if(!m || !PCDEX[m.id]) continue;
        var nm = PCDEX[m.id][0], types = PCDEX[m.id][1], b = 0, tk = 0, res = 1;
        for(k = 0; k < types.length; k++){
          if(bt.length){ var v = eff(types[k], bt); if(v > b) b = v; }
          for(q = 0; q < bt.length; q++){
            var tv = eff(bt[q], types[k]); if(tv > tk) tk = tv;
            if(tv < res) res = tv;                                // Boss 打它反而不痛 = 抗打
          }
        }
        var lv = m.level || 1;
        var seenD = dm[nm] || bd[nm] || 0;                       // 先看本场/上场实测，再看这只 Boss 的历史实测
        var sp = PCSPS[m.id] || null;                            // 种族值：决定真实输出/耐久，不再只看等级
        var powS = sp ? Math.max(sp[1], sp[3]) : 60;              // 攻击或特攻，取高的那边
        var bulk = sp ? (sp[0] + sp[2] + sp[4]) / 3 : 60;         // 血量+防+特防 均值
        var lvF = 0.4 + 0.6 * Math.min(1, lv / 100);              // 等级折算（Lv100=1.0）
        var mul = b > 0 ? b : 1;
        var exp;
        if(seenD > 0){
          // 有实测秒伤：直接用真实输出（已经包含这只宠的招式动画/威力/克制效果），不再乘属性倍率
          exp = seenD * (1 + bulk / 400);
        }else{
          // 没打过：用种族输出 × 等级 × 耐久 × 克制倍率估
          // 换算到「实测秒伤」同一量纲：种族输出普遍比真实秒伤高约 4.5 倍
          exp = powS * lvF * (1 + bulk / 160) * mul / 4.5;
        }
        // 抗打/被克：团战是多轮消耗，站得住比一时爆发更值钱
        if(tk >= 2) exp = exp * 0.35;
        else if(tk > 1) exp = exp * 0.75;
        else if(res < 1) exp = exp * 1.35;                       // 双抗：Boss 打它不痛

        var prev = best[nm];
        if(!prev || exp > prev.exp || (exp === prev.exp && lv > prev.lv)){
          best[nm] = {uid: m.uid, id: m.id, name: nm, exp: exp, known: seenD > 0, lv: lv, mult: b, tk: tk};
        }
      }
      var arr = []; for(var kk in best) arr.push(best[kk]);
      arr.sort(function(a, c){                                   // 先排除会被 2 倍克的，其余按期望输出
        if(a.tk !== c.tk) return a.tk ? 1 : -1;
        return c.exp - a.exp;
      });
      if(limitLegend){
        var out = [], leg = 0;
        for(i = 0; i < arr.length && out.length < 6; i++){
          if(LEGEND[arr[i].id]){ if(leg) continue; leg = 1; }
          out.push(arr[i]);
        }
        return out;
      }
      return arr.slice(0, 12);
    }catch(e){ return []; }
  }
  function raidPickerOpen(){
    try{
      if(teamScreenRoot()) return true;
      var r = pickRoot();
      if(r === document) return false;
      return slotEls(r).length > 0;
    }catch(e){ return false; }
  }
  // 游戏里「Manage team / 管理队伍」界面（异色团战队伍为空时会进这里）：真实结构是 #team-slots 里 6 个 div.slot，
  // 上阵方式不是点卡片，而是把 PC 卡片拖进槽位（pointerdown→move>6px→pointerup）
  function teamScreenRoot(){
    try{
      var sc = document.querySelector('#screen-team');
      if(!sc || !sc.classList.contains('active')) return null;
      var slots = sc.querySelector('#team-slots') || sc.querySelector('.team-slots');
      if(!slots) return null;
      if(slots.querySelectorAll('.slot').length < 2) return null;
      var r = slots.getBoundingClientRect();
      if(r.width < 60) return null;
      return slots;
    }catch(e){ return null; }
  }
  function teamSlots(){
    var root = teamScreenRoot(); if(!root) return [];
    return [].slice.call(root.querySelectorAll('.slot'));
  }
  function isFreeTeamSlot(el){
    try{
      if(el.classList.contains('filled')) return false;
      if(el.getAttribute('data-uid') || el.getAttribute('data-team-uid')) return false;   // 已放了人（图片还没加载也不能当空槽）
      if(el.querySelector('img')) return false;
      return true;
    }catch(e){ return false; }
  }
  function teamFree(){
    var s = teamSlots(), n = 0, i;
    for(i = 0; i < s.length; i++) if(isFreeTeamSlot(s[i])) n++;
    return n;
  }
  function teamCellOf(uid){
    try{
      var c = document.querySelector('#pc-grid .pc-cell[data-uid="' + uid + '"]');
      if(c && c.getBoundingClientRect().width > 0) return c;
    }catch(e){}
    return null;
  }
  // 队伍界面的 PC 网格只渲染 140 个卡片（仓库 2000+），必须先用搜索框把目标筛出来
  // 游戏的搜索只认「当前界面语言」的名字：中文版搜英文名是 0 结果
  function uiZh(){
    try{
      var el = document.querySelector('#pc-search') || document.querySelector('#evt-search') || document.querySelector('input[type="search"]');
      if(el && /[\u4e00-\u9fa5]/.test(el.placeholder || '')) return true;
      if(el && el.placeholder && /search|recherch|buscar|suche|検索|검색/i.test(el.placeholder)) return false;
      var lg = (document.documentElement.lang || '').toLowerCase();
      if(lg.indexOf('zh') === 0) return true;
      if(lg) return false;
      return /[\u4e00-\u9fa5]/.test((document.body && document.body.innerText || '').slice(0, 300));
    }catch(e){ return false; }
  }
  // 依次试：本语言名 -> 另一语言名 -> 图鉴编号（编号跨语言都能搜到）
  function searchCands(p){
    var zh = p.name || '', en = PCEN[p.id] || '', num = String(p.id || '');
    var order = uiZh() ? [zh, en, num] : [en, zh, num], out = [], i;
    for(i = 0; i < order.length; i++) if(order[i] && out.indexOf(order[i]) < 0) out.push(order[i]);
    return out;
  }
  function setPcSearch(txt){
    try{
      var sb = document.querySelector('#pc-search');
      if(!sb) return false;
      sb.value = txt;
      sb.dispatchEvent(new Event('input', {bubbles:true}));
      return true;
    }catch(e){ return false; }
  }
  function firstCellByName(name){
    try{
      var cs = document.querySelectorAll('#pc-grid .pc-cell[data-uid]'), i;
      for(i = 0; i < cs.length; i++){
        var t = cs[i].getAttribute('title') || '';
        if(t.indexOf(name) === 0) return cs[i];
      }
    }catch(e){}
    return null;
  }
  // 合成一次拖拽：从 PC 卡片拖到槽位
  function dbg(t){ try{ var L = window.__pcAFLog = window.__pcAFLog || []; L.push(t); if(L.length > 60) L.shift(); }catch(e){} }
  // 在槽位矩形内找一个 elementFromPoint 能落回槽位（或其后代）的点
  function dropPointIn(slot, b){
    var cands = [[0.5,0.5],[0.5,0.28],[0.5,0.72],[0.16,0.5],[0.84,0.5],[0.5,0.12],[0.5,0.88],
                 [0.16,0.28],[0.84,0.28],[0.16,0.72],[0.84,0.72],[0.5,0.06],[0.5,0.94]], i, fallback = null;
    for(i = 0; i < cands.length; i++){
      var x = b.left + b.width * cands[i][0], y = b.top + b.height * cands[i][1];
      if(y < 6 || y > window.innerHeight - 6) continue;
      var e = document.elementFromPoint(x, y);
      // 空槽里的「空」占位（.muted）会挡住落点、游戏也不认它：临时取消它的命中
      if(e && e.classList && e.classList.contains('muted')){
        try{ e.style.pointerEvents = 'none'; }catch(e1){}
        e = document.elementFromPoint(x, y);
      }
      if(!e) continue;
      var ok = (e === slot || slot.contains(e) || e.contains(slot));
      if(!ok) continue;
      // 空槽里的「空」提示（.muted）不接拖放事件，落在它上面游戏不认，必须换点
      if(e !== slot && e.classList && e.classList.contains('muted')){ if(!fallback) fallback = {x:x, y:y}; continue; }
      return {x:x, y:y};
    }
    return fallback;
  }
  function assistPanel(){ return document.getElementById('pc-assist'); }
  // 游戏自己的弹窗（比如「欢迎回来！」离线结算卡）会整块压住界面，先替用户点掉
  function hasGameModal(){
    try{
      var ms = document.querySelectorAll('.oc-modal, .modal-root.open .oc-modal, .dexcard-modal');
      for(var i = 0; i < ms.length; i++){ if(ms[i].offsetParent || ms[i].getBoundingClientRect().width > 0) return true; }
    }catch(e){}
    return false;
  }
  function clearGameModal(){
    try{
      if(!hasGameModal()) return false;
      var closed = false, i;
      // 1) 各代关闭按钮
      var xs = document.querySelectorAll('.oc-modal .dc-x, .oc-modal .oc-x, .dexcard-modal .dc-x, .modal-root.open .dc-x, .modal-root.open [class*=close]');
      for(i = 0; i < xs.length; i++){
        if(xs[i].getBoundingClientRect().width > 0){
          try{ var r = xs[i].getBoundingClientRect(), x = r.left + r.width/2, y = r.top + r.height/2;
            var b0 = {bubbles:true,cancelable:true,clientX:x,clientY:y,pointerId:91,pointerType:'mouse',isPrimary:true,button:0};
            xs[i].dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, b0, {buttons:1})));
            document.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, b0, {buttons:0})));
            xs[i].click();
          }catch(e){}
          closed = true; break;
        }
      }
      // 2) 找不到按钮就点弹窗里带「确定/OK/太棒了/继续」的按钮
      if(!closed){
        var btns = document.querySelectorAll('.modal-root.open button, .oc-modal button');
        for(i = 0; i < btns.length; i++){
          if(btns[i].getBoundingClientRect().width > 0 && /确定|好|OK|继续|太棒了|知道了|关闭/i.test(btns[i].textContent || '')){
            try{ btns[i].click(); }catch(e){}
            closed = true; break;
          }
        }
      }
      document.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', code:'Escape', keyCode:27, which:27, bubbles:true}));
      return true;
    }catch(e){ return false; }
  }
  function panelGhost(on){
    var el = assistPanel(); if(!el) return;
    el.style.pointerEvents = on ? 'none' : '';
    el.style.opacity = on ? '0.25' : '';
  }
  // 把卡片滚到"手能点到"的位置（底部导航 / 浮层都会让卡片点不到）
  function ensureCellVisible(cell){
    try{
      if(cellPoint(cell)) return;
      // 1) 内层网格滚动（队伍界面是 fixed 布局，window 滚动对它没用）
      var sc = cell.parentElement, guard = 0, cand = [];
      while(sc && guard++ < 8){
        var st = getComputedStyle(sc);
        if((st.overflowY === 'auto' || st.overflowY === 'scroll') && sc.scrollHeight > sc.clientHeight + 4) cand.push(sc);
        sc = sc.parentElement;
      }
      var i;
      for(i = 0; i < cand.length; i++){
        var c0 = cand[i], cr = c0.getBoundingClientRect(), rr = cell.getBoundingClientRect();
        c0.scrollTop = Math.max(0, c0.scrollTop + (rr.top - cr.top) - cr.height / 2 + rr.height / 2);
        if(cellPoint(cell)) return;
      }
      // 2) 页面滚动
      try{ cell.scrollIntoView({block:'center'}); }catch(e){}
      if(cellPoint(cell)) return;
      var r = cell.getBoundingClientRect();
      window.scrollBy(0, (r.top + r.height / 2) - window.innerHeight / 2);
      if(cellPoint(cell)) return;
      // 3) 实在点不到：把这格滚到网格可视区最上面（避开底部导航）
      if(cand.length){
        var c1 = cand[0], cr2 = c1.getBoundingClientRect(), rr2 = cell.getBoundingClientRect();
        c1.scrollTop = Math.max(0, c1.scrollTop + (rr2.top - cr2.top) - 70);
      }
    }catch(e){}
  }
  function cellPoint(cell){
    var r = cell.getBoundingClientRect();
    var cands = [[0.5,0.5],[0.5,0.25],[0.5,0.78],[0.2,0.5],[0.8,0.5]], i;
    for(i = 0; i < cands.length; i++){
      var x = r.left + r.width * cands[i][0], y = r.top + r.height * cands[i][1];
      if(y < 8 || y > window.innerHeight - 8) continue;
      var e = document.elementFromPoint(x, y);
      if(e && (e === cell || cell.contains(e) || e.contains(cell))) return {x:x, y:y};
    }
    return null;
  }
  function dragCellToSlot(cell, slot){
    try{
      dbg('drag ' + (cell.getAttribute('title')||'') + ' -> slot');
      // 顺序很关键：先让槽位可见（window 滚动），再让卡片在网格内部可见
      // 反过来的话 slot.scrollIntoView 会把槽位一行滚出屏幕，落点变成负坐标，必失败
      for(var v = 0; v < 2; v++){
        var sb0 = slot.getBoundingClientRect();
        if(sb0.top < 10 || sb0.bottom > window.innerHeight - 10){
          try{ slot.scrollIntoView({block:'start'}); }catch(e){}
        }
        ensureCellVisible(cell);
        var sb1 = slot.getBoundingClientRect();
        if(sb1.top >= 10 && sb1.bottom <= window.innerHeight - 10) break;
      }
      var a = cell.getBoundingClientRect();
      var cp = cellPoint(cell);
      if(!cp){
        var rr0 = cell.getBoundingClientRect();
        dbg('cell 不在可点区 rect=' + Math.round(rr0.left) + ',' + Math.round(rr0.top) + ' 照旧拖');
        cp = {x: rr0.left + rr0.width / 2, y: rr0.top + rr0.height / 2};
      }
      var x0 = cp.x, y0 = cp.y;
      var b = slot.getBoundingClientRect();
      var x1 = b.left + b.width / 2, y1 = b.top + b.height / 2;
      var hit0 = document.elementFromPoint(x1, y1);
      dbg('drop@' + Math.round(x1) + ',' + Math.round(y1) + ' hit=' + (hit0 ? (hit0.className || hit0.tagName) : 'none'));
      // 槽位可能被浮层面板盖住：找一个槽位内真正能命中的落点
      var hit = dropPointIn(slot, b);
      if(hit){ x1 = hit.x; y1 = hit.y; }
      var _pid = 100 + ((Date.now() + Math.floor(Math.random()*900)) % 8000);
      var base = {bubbles:true, cancelable:true, pointerId:_pid, pointerType:'mouse', isPrimary:true, button:0};
      cell.dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, base, {clientX:x0, clientY:y0, buttons:1})));
      for(var i = 1; i <= 8; i++){
        document.dispatchEvent(new PointerEvent('pointermove', Object.assign({}, base,
          {clientX: x0 + (x1 - x0) * i / 8, clientY: y0 + (y1 - y0) * i / 8, buttons:1})));
      }
      // 落点按「此刻」的槽位位置重算，避免滚动后坐标过期
      var b2 = slot.getBoundingClientRect();
      var hit2 = dropPointIn(slot, b2);
      if(hit2){ x1 = hit2.x; y1 = hit2.y; }
      else { x1 = b2.left + b2.width / 2; y1 = b2.top + b2.height / 2; }
      // 落点上真正命中的元素（空槽里是 .muted / .sprbox，不是槽本身）：也补一遍事件
      var hitEl = document.elementFromPoint(x1, y1);
      if(hitEl && hitEl !== slot && slot.contains(hitEl)){
        hitEl.dispatchEvent(new PointerEvent('pointerover', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:1})));
        hitEl.dispatchEvent(new PointerEvent('pointermove', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:1})));
        hitEl.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:0})));
      }
      slot.dispatchEvent(new PointerEvent('pointerover', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:1})));
      slot.dispatchEvent(new PointerEvent('pointermove', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:1})));
      slot.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:0})));
      document.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, base, {clientX:x1, clientY:y1, buttons:0})));
      return true;
    }catch(e){ return false; }
  }
  // 拖不进去时的保底：直接把 6 只按顺序写进存档队伍，然后重载让游戏重新读档
  function syncTeamWrite(){
    try{ if(window.__pcAFNoSync) { dbg('sync skipped'); return false; }
      var s = saveGet(); if(!s) return false;
      var picks = bestSix(true); if(!picks.length) return false;
      var after = picks.map(function(p){ return p.uid; });
      var cur = (s.team || []).slice();
      var zid0 = (s.adv && s.adv.zone) ? (typeof s.adv.zone === 'object' ? s.adv.zone.id : s.adv.zone) : null;
      var zkeys0 = [];
      if(zid0) zkeys0.push('zone:' + zid0);
      if(s.adv && s.adv.event) zkeys0.push('zone:' + s.adv.event);
      var same = function(arr){ return arr && arr.length === after.length && arr.join(',') === after.join(','); };
      var needZone = false;
      for(var zk = 0; zk < zkeys0.length; zk++){ if(!same((s.eventTeams || {})[zkeys0[zk]])) needZone = true; }
      if(same(cur) && !needZone) return false;
      s.team = after;
      try{
        var ts = s.teamSets;
        if(ts && ts.list && Array.isArray(ts.list[ts.on]) && ts.list[ts.on].length === after.length) ts.list[ts.on] = after.slice();
        var zid2 = (s.adv && s.adv.zone) ? (typeof s.adv.zone === 'object' ? s.adv.zone.id : s.adv.zone) : null;
        window.__pcZoneKeys = [];
        var et2 = s.eventTeams;
        if(et2){
          ['zone:' + zid2, 'zone:' + (s.adv && s.adv.event)].forEach(function(k){
            if(!k || !et2) return;
            if(zid2) try{ window.__pcZoneKeys.push(k); }catch(e){}
            if(k.indexOf('adv') === 0) return;
            if(!et2[k] || !Array.isArray(et2[k])) et2[k] = after.slice();
            else et2[k] = after.slice();
          });
        }
      }catch(e2){}
      localStorage.setItem('gachamon-save-v1', JSON.stringify(s));
      // 游戏退出时用内存里的队伍覆盖存档，所以把「强制队伍」留给下次启动的注入脚本，在游戏读档前写进去
      try{ localStorage.setItem('pcTeamForce', JSON.stringify({at: Date.now(), uids: after, names: picks.map(function(p){ return p.name; }), zones: (window.__pcZoneKeys || []).filter(function(k){ return k && k.indexOf('undefined') < 0 && k.indexOf('null') < 0; })})); }catch(e){}
      dbg('syncTeamWrite ' + picks.map(function(p){ return p.name; }).join('>'));
      flash('队伍已写好 6 只，重载生效…');
      setTimeout(function(){ try{ location.reload(); }catch(e){} }, 900);
      return true;
    }catch(e){ return false; }
  }
  // 队伍界面里把「最快→最慢」的 6 只依次拖进空槽
  function autoFillTeamScreen(){
    if(hasGameModal()){ clearGameModal(); setTimeout(function(){ autoFillTeamScreen(); }, 700); flash('先关掉游戏弹窗…'); return; }
    var picks = bestSix(true);
    if(!picks.length){ flash('没算出入选名单'); return; }
    var done = 0, qi = 0, tries = 0;
    try{ panelGhost(true); }catch(e){}
    var modalTimer = setInterval(function(){ try{ if(hasGameModal()) clearGameModal(); }catch(e){} }, 500);
    var finish = function(){ try{ panelGhost(false); }catch(e){} try{ clearInterval(modalTimer); }catch(e){} };
    var step = function(){
      var slots = teamSlots(), empties = [], i;
      for(i = 0; i < slots.length; i++) if(isFreeTeamSlot(slots[i])) empties.push(slots[i]);
      if(!empties.length){
        setPcSearch(''); try{ setTimeout(function(){ setPcSearch(''); }, 400); }catch(e){}
        finish();
        var filledN = teamSlots().filter(function(x){ return !isFreeTeamSlot(x); }).length;
        flash('已上阵 ' + filledN + ' 只（最快→最慢）');
        setTimeout(function(){ lastHtml = ''; }, 1200);
        return;
      }
      if(qi >= picks.length){ finish(); if(teamFree() > 0) syncTeamWrite(); else flash('已填 ' + done + ' 只'); return; }
      if(tries > 44){ finish(); syncTeamWrite(); return; }
      tries++;
      var p = picks[qi++], cell = teamCellOf(p.uid);
      dbg('pick ' + p.name + ' uid=' + p.uid + ' cell=' + !!cell + ' empties=' + empties.length);
      if(cell){ doDrag(cell, empties[0], p); return; }
      // 没在当前 140 格里：按「本语言名 → 另一语言名 → 图鉴编号」逐个试搜索，再按 uid 定位
      var cands = searchCands(p), ci = 0;
      var trySearch = function(){
        if(ci >= cands.length){ setTimeout(step, 250); return; }
        var q = cands[ci++];
        setPcSearch(q);
        setTimeout(function(){
          var c2 = teamCellOf(p.uid);
          if(!c2 && ci < cands.length){ dbg('队界面搜 ' + q + ' 没命中，换写法'); trySearch(); return; }
          if(!c2) c2 = firstCellByName(p.name) || firstCellByName(PCEN[p.id] || '');
          if(!c2){ setTimeout(step, 250); return; }
          doDrag(c2, empties[0], p);
        }, 460);
      };
      trySearch();
    };
    var doDrag = function(cell, slot, p){
      try{ if(hasGameModal()) clearGameModal(); }catch(e){}
      try{ cell.scrollIntoView({block:'center'}); }catch(e){}
      setTimeout(function(){
        var slots = teamSlots(), target = slot, i;
        // 重新取一次槽位（重渲染后旧节点可能已失效）
        for(i = 0; i < slots.length; i++){ if(isFreeTeamSlot(slots[i])){ target = slots[i]; break; } }
        dragCellToSlot(cell, target);
        setTimeout(function(){
          var left = teamFree();
          if(left < 6 - done - 0){ /* noop */ }
          var filled = teamSlots().filter(function(s){ return !isFreeTeamSlot(s); }).length;
          if(filled > done){ done = filled; flash('⚡ 自动上阵 ' + filled + '/6'); setTimeout(step, 300); }
          else { setTimeout(function(){ retryOnce(cell, target, p); }, 320); }
        }, 420);
      }, 200);
    };
    var retryOnce = function(cell, slot, p){
      var slots = teamSlots(), target = slot, i;
      for(i = 0; i < slots.length; i++){ if(isFreeTeamSlot(slots[i])){ target = slots[i]; break; } }
      var c2 = teamCellOf(p.uid) || cell;
      dragCellToSlot(c2, target);
      setTimeout(function(){
        var filled = teamSlots().filter(function(s){ return !isFreeTeamSlot(s); }).length;
        if(filled > done){ done = filled; flash('⚡ 自动上阵 ' + filled + '/6'); setTimeout(step, 300); }
        else { flash('第 ' + (done + 1) + ' 只没拖进去，换下一只再试'); setTimeout(step, 300); }
      }, 460);
    };
    flash('⚡ 自动上阵中… 0/6');
    step();
  }
  // 找到「当前真正显示着」的选队弹窗（游戏里可能同时存在多个未销毁的弹窗实例）
  function pickRoot(){
    try{
      var list = document.querySelectorAll('.evt-pick-back, #evt-pick, [role="dialog"]'), i, el, r;
      for(i = list.length - 1; i >= 0; i--){
        el = list[i];
        r = el.getBoundingClientRect();
        if(r.width < 60 || r.height < 60) continue;
        var cs = getComputedStyle(el);
        if(cs.display === 'none' || cs.visibility === 'hidden' || +cs.opacity < 0.05) continue;
        if(el.querySelector('.evt-slot, .team-slots, #evt-pc, .pc-grid, #evt-search')) return el;
      }
    }catch(e){}
    return document;
  }
  function slotEls(root){
    try{ return (root || pickRoot()).querySelectorAll('.evt-slot, .team-slots .slot'); }catch(e){ return []; }
  }
  // 空槽 = 没有精灵图、也没有 title（游戏里已上阵的槽位 title 是那只的名字）
  function isFreeSlot(el){
    try{
      if(el.getAttribute('data-uid') || el.getAttribute('data-team-uid')) return false;
      return !el.querySelector('img') && !el.getAttribute('title');
    }catch(e){ return false; }
  }
  function freeSlots(root){
    try{
      var s = slotEls(root), n = 0, i;
      for(i = 0; i < s.length; i++){
        if(s[i].getBoundingClientRect().width > 0 && isFreeSlot(s[i])) n++;
      }
      return n;
    }catch(e){ return -1; }
  }
  function pcCellOf(uid, root){
    try{
      var r = root || pickRoot();
      var c = r.querySelector('#evt-pc .pc-cell[data-uid="' + uid + '"], .pc-grid .pc-cell[data-uid="' + uid + '"]');
      if(c && c.getBoundingClientRect().width > 0) return c;
      var all = r.querySelectorAll('.pc-cell[data-uid="' + uid + '"]'), i;
      for(i = 0; i < all.length; i++) if(all[i].getBoundingClientRect().width > 0) return all[i];
    }catch(e){}
    return null;
  }
  // 游戏是 pointerdown→pointerup 才判定「点一下加/减」，单纯 click() 无效
  function tapCell(cell){
    try{
      var r = cell.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
      var base = {bubbles:true, cancelable:true, clientX:x, clientY:y, pointerId:99, pointerType:'mouse', isPrimary:true, button:0};
      cell.dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, base, {buttons:1})));
      document.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, base, {buttons:0})));
      return true;
    }catch(e){ return false; }
  }
  // 选队界面里按上面的顺序一只一只填进空槽（等于替你点了 6 次卡片）
  function autoFill(){
    try{
      if(teamScreenRoot()){ autoFillTeamScreen(); return; }
      var root = pickRoot();
      if(root === document || !slotEls(root).length){ flash('先打开团体战/异色战选队界面'); return; }
      var free0 = freeSlots(root);
      if(free0 <= 0){ flash('6 个槽都满了，先点掉一只，或点「⇄ 换6只」'); return; }
      var picks = bestSix(true);
      if(!picks.length){ flash('没算出入选名单'); return; }
      flash('⚡ 自动上阵中… 0/' + free0);
      var done = 0, qi = 0, last = free0;
      var step = function(){
        var leftN = freeSlots(root);
        if(leftN === 0){
          try{ var bx = root.querySelector('#evt-search, input[type="search"]'); if(bx && bx.value){ bx.value=''; bx.dispatchEvent(new Event('input',{bubbles:true})); } }catch(e){}
          lastHtml = '';
          flash('已上阵 ' + (6 - freeSlots(root)) + ' 只（最快→最慢）'); return;
        }
        if(qi >= picks.length){ flash('已填 ' + done + ' 只，其余没有合适候选'); return; }
        var p = picks[qi++];
        var box = root.querySelector('#evt-search, input[type="search"]');
        var cands = searchCands(p), ci = 0;
        var nextTry = function(){
          if(ci >= cands.length){ setTimeout(step, 240); return; }
          var q = cands[ci++];
          if(box){ box.value = q; box.dispatchEvent(new Event('input', {bubbles:true})); }
          dbg('pick ' + p.name + ' 搜「' + q + '」');
          setTimeout(function(){
            var c = pcCellOf(p.uid, root);
            dbg('  -> cell=' + !!c + ' 卡片数=' + root.querySelectorAll('#evt-pc .pc-cell').length);
            if(!c && ci < cands.length){ dbg('搜 ' + q + ' 没找到，换写法'); nextTry(); return; }
            if(!c){ setTimeout(step, 240); return; }
            tapCell(c);
            setTimeout(function(){
              var now = freeSlots(root);
              if(now < last){ done++; last = now; flash('⚡ 自动上阵 ' + (6 - now) + '/6'); setTimeout(step, 260); }
              else if(now > last){
                var c3 = pcCellOf(p.uid, root);
                if(c3) tapCell(c3);
                setTimeout(function(){ if(freeSlots(root) < last){ done++; last = freeSlots(root); } setTimeout(step, 260); }, 320);
              } else { setTimeout(step, 260); }
            }, 360);
          }, 320);
        };
        nextTry();
      };
      step();
    }catch(e){ flash('自动上阵失败'); }
  }

  // ---- 「换成最快 6 只」：点掉已上阵的（点槽位 = 游戏自己的移出动作），再走一键上阵 ----
  function freeCountIn(root){
    var sl = (root || pickRoot()).querySelectorAll('.team-slots .slot, .evt-slot'), n = 0, i;
    for(i = 0; i < sl.length; i++) if(!sl[i].querySelector('img') && !sl[i].getAttribute('title')) n++;
    return n;
  }
  function tapSlot(el){
    try{
      var r = el.getBoundingClientRect();
      var base = {bubbles:true, cancelable:true, clientX:r.left + r.width / 2, clientY:r.top + r.height / 2, pointerId:66, pointerType:'mouse', isPrimary:true, button:0};
      el.dispatchEvent(new PointerEvent('pointerdown', Object.assign({}, base, {buttons:1})));
      document.dispatchEvent(new PointerEvent('pointerup', Object.assign({}, base, {buttons:0})));
      return true;
    }catch(e){ return false; }
  }
  function autoFillReplace(){
    try{
      if(teamScreenRoot()){ flash('这个界面改不了已有队伍，先点掉一只再来'); return; }
      var root = pickRoot();
      if(root === document || !slotEls(root).length){ flash('先打开团体战/异色战选队界面'); return; }
      var names = (function(){ var out = [], sl = slotEls(root), i; for(i = 0; i < sl.length; i++){ var t = sl[i].getAttribute('title'); if(t) out.push(t); } return out; })();
      if(!names.length){ autoFill(); return; }
      flash('先点掉已上阵的 ' + names.length + ' 只…');
      var guard = 0;
      var step = function(){
        if(++guard > 14){ autoFill(); return; }
        var sl = slotEls(root), i, target = null;
        for(i = 0; i < sl.length; i++){ if(!isFreeSlot(sl[i])){ target = sl[i]; break; } }
        if(!target){ setTimeout(function(){ autoFill(); }, 240); return; }
        tapSlot(target);
        setTimeout(step, 300);
      };
      step();
    }catch(e){ flash('换队失败'); }
  }
  function bestOrder(sv){
    try{
      var sm = simModel(sv);
      if(sm && sm.rows && sm.rows.length){
        return sm.rows.map(function(r){
          return {uid: r.uid, name: r.name, mult: r.mult, taken: r.taken, lv: r.lv,
            sc: r.sec ? (100000 - r.sec) : (r.est || 0), dps: r.est || 0, dmg: r.est || 0, sec: r.sec || 0};
        });
      }
    }catch(e){}
    try{
      var s = sv || saveGet(); if(!s) return null;
      var team = (s.team || []).slice();
      if(!team.length) return null;
      var mons = {}, i;
      (s.mons || []).forEach(function(m){ if(m && m.uid) mons[m.uid] = m; });
      var bt = activeBossTypes(), dps = dpsMap(), dmg = outputMap();
      var arr = [];
      for(i = 0; i < team.length; i++){
        var uid = team[i], m = mons[uid];
        if(!m || !PCDEX[m.id]){ arr.push({uid: uid, name: '', mult: 0, taken: 0, sc: -999, dps: 0, dmg: 0, lv: 1}); continue; }
        var types = PCDEX[m.id][1], best = 0, taken = 0, k, q;
        for(k = 0; k < types.length; k++){
          if(bt.length){ var v = eff(types[k], bt); if(v > best) best = v; }
          for(q = 0; q < bt.length; q++){ var tv = eff(bt[q], types[k]); if(tv > taken) taken = tv; }
        }
        var nm = PCDEX[m.id][0];
        arr.push({uid: uid, name: nm, mult: best, taken: taken,
          sc: (bt.length ? best * 20 : 0) - taken * 3,
          dps: dps[nm] || 0, dmg: dmg[nm] || 0, lv: m.level || 1});
      }
      arr.sort(function(a, b){ return (b.sc - a.sc) || (b.dps - a.dps) || (b.dmg - a.dmg) || (b.lv - a.lv); });
      return arr;
    }catch(e){ return null; }
  }
  function sameOrder(a, b){ return a && b && a.length === b.length && a.join(',') === b.join(','); }
  // 写计划（不打断当前这局）：下次启动由存档守卫在游戏读档前应用
  function applyOrder(silent){
    try{
      var s = saveGet(); if(!s) return false;
      if(!activeBossTypes().length){ if(!silent) flash('先认到 Boss 属性再排'); return false; }
      var before = (s.team || []).slice();
      var arr = bestOrder(s); if(!arr || !arr.length) return false;
      var after = arr.map(function(a){ return a.uid; });
      var names = arr.map(function(a){ return a.name || '?'; });
      localStorage.setItem('pcTeamWant', JSON.stringify({at: Date.now(), uids: after, names: names}));
      try{
        var lg = JSON.parse(localStorage.getItem('pcOrderLog') || '[]');
        lg.unshift({at: Date.now(), names: names.join(' > ')});
        if(lg.length > 6) lg = lg.slice(0, 6);
        localStorage.setItem('pcOrderLog', JSON.stringify(lg));
      }catch(e){}
      if(sameOrder(before, after)){
        if(!silent) flash('已经是最优顺序');
        return false;
      }
      // 顺手把当前存档也改好（万一这局之后没有存盘，下次启动前也在位）
      s.team = after;
      try{
        var ts = s.teamSets;
        if(ts && ts.list && Array.isArray(ts.list[ts.on]) && ts.list[ts.on] && ts.list[ts.on].length === after.length) ts.list[ts.on] = after.slice();
      }catch(e2){}
      localStorage.setItem('gachamon-save-v1', JSON.stringify(s));
      var hs = simSecOf(names[0]);
      flash((silent ? '已自动排阵 → ' : '已排好 → 首席 ') + names[0] + (hs ? '（≈' + hs + 's 打完）' : '') + '，下次打开 App 生效');
      return true;
    }catch(e){ flash('排阵失败'); return false; }
  }
  function orderHead(){
    try{
      var s = saveGet(); if(!s) return '';
      var team = s.team || [], mons = {}, i;
      (s.mons || []).forEach(function(m){ if(m && m.uid) mons[m.uid] = m; });
      if(!team.length) return '';
      var m0 = mons[team[0]];
      return (m0 && PCDEX[m0.id]) ? PCDEX[m0.id][0] : '';
    }catch(e){ return ''; }
  }
  function planHead(){
    try{ var p = JSON.parse(localStorage.getItem('pcTeamWant') || 'null'); return (p && p.names && p.names[0]) ? p.names[0] : ''; }catch(e){ return ''; }
  }
  var EN_OF = null;
  function enOfName(nm){
    try{
      if(!EN_OF){
        EN_OF = {};
        for(var id in PCEN){
          if(!Object.prototype.hasOwnProperty.call(PCEN, id)) continue;
          var cn = (PCDEX[id] && PCDEX[id][0]) || '';
          if(cn && !EN_OF[cn]) EN_OF[cn] = PCEN[id];
        }
      }
      return EN_OF[nm] || nm;
    }catch(e){ return nm; }
  }
  function search(name){
    // 队伍界面用 #pc-search，团战弹窗用 #evt-search；哪个开着填哪个
    var box = document.querySelector('#pc-search');
    if(!box || box.offsetParent === null) box = document.querySelector('#evt-search');
    if(!box) return false;
    box.value = enOfName(name);
    try{ box.dispatchEvent(new Event('input', {bubbles: true})); }catch(e){}
    try{ box.focus(); }catch(e){}
    return true;
  }
  var el = null, open = true, lastHtml = '', dragMoved = false, dragOn = false;
  var curMode = 'full', manualFull = false, expandName = '', showUnknown = false, userMin = false, wasPicker = false;
  function render(){
    if(!el) return;
    var bt = activeBossTypes();
    var sm = sortMode();
    var mini = (curMode === 'mini');
    try{
      el.style.width = mini ? 'auto' : '216px';
      el.style.padding = mini ? '3px 7px 3px 8px' : '6px 7px';
    }catch(e){}
    if(mini){
      var hpM = teamHp();
      var bars = '';
      if(hpM.length){
        bars = '<span style="display:flex;gap:2px;align-items:center">';
        for(var mq = 0; mq < hpM.length; mq++){
          var pm = Math.max(0, Math.min(100, hpM[mq].pct));
          bars += '<i style="display:block;width:13px;height:6px;background:#222c42;border-radius:2px;overflow:hidden">'
            + '<b style="display:block;height:6px;width:' + pm + '%;background:' + hpColor(pm) + '"></b></i>';
        }
        bars += '</span>';
      }
      var tag = (bossNow && bossNow.name) ? bossNow.name : '';
      var alive0 = aliveCount();
      var et2 = etaInfo();
      var info = '';
      var sm2 = stallMin();
      if(et2 && et2.fresh){ et2 = null; }
      if(sm2 >= 5){
        info = '<span style="font-size:10px;font-weight:700;color:#ff6b6b">停 ' + sm2 + 'm</span>';
      } else if(alive0 > 0 && alive0 <= 2){
        info = '<span style="font-size:10px;font-weight:700;color:#ff6b6b">剩 ' + alive0 + ' 只</span>';
      } else if(et2){
        var c2 = et2.pct <= 30 ? '#ff8a8a' : (et2.pct <= 60 ? '#ffd54a' : '#9fd8b0');
        var tail2 = '';
        if(et2.pct > 0){
          tail2 = ' · ' + et2.pct + '%';
          if(et2.round > 1) tail2 += ' <span style="color:#ffb347">第' + et2.round + '轮</span>';
        }
        info = '<span style="font-size:10px;font-weight:700;color:' + c2 + ';white-space:nowrap">'
          + (et2.pct <= 0 ? '击倒' : (et2.fresh ? '估算中' : (et2.eta ? '≈' + et2.eta + 's' : (et2.pct >= 98 ? '刚开打' : '≈?')))) + tail2 + '</span>';
      } else if(tag){
        info = '<span style="font-size:10px;color:#8fb3ff;max-width:58px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">' + tag + '</span>';
      } else {
        info = '<span style="font-weight:700;font-size:10px">助手</span>';
      }
      var html2 = '<div data-h="1" style="display:flex;align-items:center;gap:5px;height:20px;min-width:' + (bars ? '96px' : '70px') + ';justify-content:space-between">'
        + bars + info
        + '<span style="font-size:11px;color:#6f83a8">›</span></div>';
      if(html2 !== lastHtml){ el.innerHTML = html2; lastHtml = html2; }
      return;
    }
    var html = '<div data-h="1" style="display:flex;justify-content:space-between;align-items:center;font-size:12px;font-weight:700;margin:-2px 0 4px;min-height:26px">'
      + '<span style="padding:2px 0">克制助手</span>'
      + '<span data-tg="1" style="cursor:pointer;display:flex;align-items:center;justify-content:center;min-width:44px;height:24px;padding:0 9px;margin-right:-4px;border-radius:6px;background:#2b3550;font-size:11px;font-weight:600">'
      + (open ? '收起' : '展开') + '</span></div>';
    if(flashMsg && (Date.now() - flashAt) < 8000){
      html += '<div style="font-size:10px;margin:0 0 5px;color:#7ce38b;font-weight:700">' + flashMsg + '</div>';
    }
    var hpf = teamHp();
    if(hpf.length){
      html += '<div style="display:flex;gap:3px;margin:0 0 5px">';
      for(var qi = 0; qi < hpf.length; qi++){
        var h1 = hpf[qi], p1 = Math.max(0, Math.min(100, h1.pct));
        var nm1 = h1.name.length > 4 ? h1.name.slice(0, 4) : h1.name;
        html += '<div style="flex:1;min-width:0;text-align:center">'
          + '<div style="font-size:8px;line-height:1.2;opacity:' + (h1.ko ? '.4' : '.78') + ';white-space:nowrap;overflow:hidden;text-overflow:ellipsis">' + (h1.ko ? '倒' : nm1) + '</div>'
          + '<div style="height:3px;margin-top:1px;background:#222c42;border-radius:2px;overflow:hidden"><i style="display:block;height:3px;width:' + p1 + '%;background:' + hpColor(p1) + '"></i></div></div>';
      }
      html += '</div>';
    }
    // 敌方异常状态：中毒/睡眠在持续掉血，等于白送伤害
    var es0 = enemyState();
    if(es0) html += '<div style="font-size:10px;margin:0 0 5px;color:#c9a7ff">敌 ' + es0 + ' · 状态在掉血</div>';
    var eta = etaInfo();
    if(eta){
      var etaCol = '#9fd8b0';
      if(eta.eta > 60) etaCol = '#ff8a8a';
      else if(eta.eta > 30) etaCol = '#ffd54a';
      html += '<div style="display:flex;justify-content:space-between;font-size:10px;margin:0 0 5px;color:#c9d4ea">'
        + '<span>敌血 <b style="color:' + hpColor(eta.pct) + '">' + eta.pct + '%</b>' + (eta.round > 1 ? ' <span style="color:#ffb347">第' + eta.round + '轮</span>' : '') + ' · <span style="opacity:.7">' + (eta.fresh ? '—' : eta.dps + '/s') + '</span></span>'
        + '<span style="color:' + etaCol + ';font-weight:700">' + (eta.pct <= 0 ? '已击倒' : (eta.fresh ? '刚开打' : (eta.eta ? '≈ ' + eta.eta + ' 秒打完' : '估算中…'))) + '</span></div>';
    }
    // 下一只自动上场的：如果它会被 Boss 克，提前说一句，好换顺序或吃药
    try{
      var nu = nextUp();
      if(nu && nu.taken > 1){
        html += '<div style="font-size:10px;margin:0 0 5px;color:#ff9d9d">↓ 下一只 <b>' + nu.name + '</b> 会被克（×' + nu.taken + '），可先换顺序</div>';
      }
    }catch(e){}
    // 一句话建议：只有在队里有明显更克制的、且当前那只差两个倍率档时才提示
    try{
      var rk0 = rank(), top0 = rk0.length ? rk0[0] : null, cur0 = activeName();
      if(top0 && top0.mult >= 2 && cur0 && cur0 !== top0.name){
        var curM = 0;
        for(var ri0 = 0; ri0 < rk0.length; ri0++) if(rk0[ri0].name === cur0) curM = rk0[ri0].mult;
        if(top0.mult - curM >= 1){
          var etA = etaInfo(), fastT = 0;
          try{ fastT = (simSecAll() || {})[top0.name] || 0; }catch(e8){}
          if(!fastT && etA && etA.eta && curM > 0) fastT = Math.max(1, Math.round(etA.eta * curM / top0.mult));
          var tail = fastT ? (' · 预计 ≈' + fastT + 's（现在 ≈' + etA.eta + 's）') : ' 会快些';
          html += '<div style="font-size:10px;margin:0 0 5px;color:#8fb3ff">☛ 换 <b style="color:#cfe0ff">' + top0.name + '</b>（×' + top0.mult + '）' + tail + '</div>';
        }
      }
    }catch(e){}
    // 停摆提醒：超过 5 分钟没有战斗动作，多半是球空了/败了/卡章
    var sm0 = stallMin();
    if(sm0 >= 5){
      html += '<div style="font-size:10px;margin:0 0 5px;color:#ff8a8a;font-weight:700">⚠ 已 ' + sm0 + ' 分钟没动作，挂机可能停了</div>';
    }
    // 本段收获（自打开 App 起累计）：免看动画直接知道打了多少、转了多少经验
    try{
      var hv0 = window.__pcHarvest;
      if(hv0 && (hv0.battles || hv0.kills || hv0.exp)){
        var expT = hv0.exp >= 10000 ? (Math.round(hv0.exp / 1000) / 10) + '万' : String(hv0.exp || 0);
        html += '<div style="font-size:10px;margin:0 0 5px;color:#9fb0cf">'
          + '本段 ' + hv0.battles + ' 场 · 击倒 ' + hv0.kills + ' · 经验 +' + expT + '</div>';
      }
    }catch(e){}
    var bLine = '', bTy = domBossTypes(), bNm = domBossName();
    if(bTy.length || bNm){
      var tcn = [];
      for(var bi = 0; bi < bTy.length; bi++) tcn.push(TCN[bTy[bi]] || bTy[bi]);
      bLine = (bNm ? ' <span style="color:#8fb3ff;font-size:10px">' + bNm + '</span>' : '')
        + (tcn.length ? ' <span style="opacity:.65;font-size:9px">' + tcn.join('·') + '</span>' : '');
    } else if(bossNow && bossNow.name){
      var tcn2 = [];
      for(var bj = 0; bj < bossNow.types.length; bj++) tcn2.push(TCN[bossNow.types[bj]] || bossNow.types[bj]);
      bLine = ' <span style="color:#8fb3ff;font-size:10px">' + bossNow.name + '</span>'
        + ' <span style="opacity:.65;font-size:9px">' + tcn2.join('·') + '</span>';
    }
    html += '<div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:3px">'
      + '<span style="opacity:.6">① Boss 属性' + bLine + '</span>'
      + '<span data-a="auto" style="cursor:pointer;padding:1px 5px;border-radius:4px;font-size:9px;background:' + (autoMode() ? '#2b8a4a' : '#26304a') + '">' + (autoMode() ? '自动' : '手动') + '</span></div>';
    html += '<div style="display:flex;gap:4px;margin-bottom:5px">'
      + '<span data-s="type" style="cursor:pointer;padding:1px 6px;border-radius:5px;font-size:10px;background:' + (sm === 'type' ? '#4a7dff' : '#26304a') + '">按克制</span>'
      + '<span data-s="dps" style="cursor:pointer;padding:1px 6px;border-radius:5px;font-size:10px;background:' + (sm === 'dps' ? '#4a7dff' : '#26304a') + '">按输出</span>'
      + '<span data-s="sdps" style="cursor:pointer;padding:1px 6px;border-radius:5px;font-size:10px;background:' + (sm === 'sdps' ? '#4a7dff' : '#26304a') + '">按秒伤</span></div>';
    html += '<div style="display:flex;gap:4px;align-items:center;margin:0 0 5px;font-size:10px">'
      + '<span data-oo="1" style="cursor:pointer;padding:2px 7px;border-radius:5px;background:#2b8a4a;font-weight:700">⚡ 排阵</span>'
      + (raidPickerOpen() ? '<span data-af="1" style="cursor:pointer;padding:2px 7px;border-radius:5px;background:#c2410c;font-weight:700">⚡ 一键上阵</span>'
        + ('<span data-afr="1" style="cursor:pointer;padding:2px 6px;border-radius:5px;background:#7c2d12;font-weight:700">⇄ 换6只</span>')
        + '<span style="opacity:.55;font-size:9px">空' + (teamScreenRoot() ? teamFree() : freeSlots()) + '</span>' : '')
      + '<span data-o="1" style="cursor:pointer;padding:2px 6px;border-radius:5px;background:' + (orderOn() ? '#2b8a4a' : '#26304a') + '">自动' + (orderOn() ? '开' : '关') + '</span>'
      + '<span style="opacity:.6;flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">' + (planHead() ? ('计划 ' + planHead() + (simSecOf(planHead()) ? ' · ≈' + simSecOf(planHead()) + 's' : '')) : '') + '</span></div>';
    if(open){
      html += '<div style="display:flex;flex-wrap:wrap;gap:3px;margin-bottom:6px">';
      for(var i = 0; i < ORDER.length; i++){
        var t = ORDER[i], on = bt.indexOf(t) >= 0;
        html += '<span data-t="' + t + '" style="cursor:pointer;padding:1px 4px;border-radius:4px;font-size:10px;background:' + (on ? '#4a7dff' : '#26304a') + '">' + TCN[t] + '</span>';
      }
      html += '</div>';
      var r = rank();
      var fastName = '';
      try{
        var bestSec = 0, bestSec2 = 0, fastK = '';
        for(var q4 = 0; q4 < r.length; q4++){
          var s4 = r[q4].sec; if(!s4) continue;
          if(!bestSec || s4 < bestSec){ bestSec = s4; fastName = r[q4].name; }
          if(r[q4].known && (!bestSec2 || s4 < bestSec2)){ bestSec2 = s4; fastK = r[q4].name; }
        }
        fastName = fastK;   // 只认实测过的，别把「全是估的」那只标成最快
      }catch(e9){}
      if(sm === 'type' && !bt.length){ html += '<div style="opacity:.6">还没认到 Boss，点上面的属性手动选一个</div>'; }
      else if(!r.length){ html += '<div style="opacity:.6">没读到队伍数据</div>'; }
      else{
        var srcTxt = '';
        try { var oo = window.__pcOutput; srcTxt = oo && oo.live ? '本场 输出·秒伤' : '上场 输出·秒伤'; } catch(e){ srcTxt = ''; }
        html += '<div style="display:flex;justify-content:space-between;opacity:.6;margin-bottom:2px"><span>② 点名字 → 自动搜索</span><span style="font-size:9px;opacity:.8">' + srcTxt + '</span></div>';
        var hasDanger = false;
        for(var j = 0; j < Math.min(10, r.length); j++){
          var m = r[j];
          var col = m.mult > 1 ? '#7ce38b' : (m.mult < 1 ? '#ff8a8a' : '#c9d4ea');
          if(m.taken > 1) hasDanger = true;
          html += '<div data-n="' + m.name + '" style="cursor:pointer;display:flex;gap:4px;padding:2px 0;border-top:1px solid rgba(255,255,255,.06)">'
            + '<span style="opacity:.45;width:12px">' + (j + 1) + '</span>'
            + '<span style="flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">'
            + (fastName === m.name ? '<span style="color:#ffd54a">最快</span> ' : '')
            + (m.taken > 1 ? '<span style="color:#ff7b7b">⚠</span>' : '')
            + m.name
            + ' <span style="opacity:.5">Lv' + m.level + (m.cnt > 1 ? ' ×' + m.cnt + '只' : '') + '</span>'
            + (m.sec ? '<span style="color:#9fd8b0;opacity:.85;margin-left:3px">≈' + (m.secF && m.secF < 10 ? (Math.round(m.secF * 10) / 10) : m.sec) + 's</span>'
                     : (m.known ? '' : '<span style="color:#8a97b8;opacity:.6;margin-left:3px">估</span>'))
            + '</span>'
            + '<span style="opacity:.5;min-width:34px;text-align:right">' + (m.dmg ? m.dmg : '-') + '</span>'
            + '<span style="color:#63d9ff;min-width:30px;text-align:right">' + (m.dps ? m.dps : (m.estD ? '<span style="opacity:.55">≈' + m.estD + '</span>' : '-')) + '</span>'
            + '<span style="color:' + col + ';min-width:22px;text-align:right">×' + m.mult + '</span>'
            + '<span data-m="' + m.name + '" style="cursor:pointer;width:10px;text-align:right;color:#7b8db0;font-size:9px">' + (expandName === m.name ? '▾' : '▸') + '</span></div>';
          // 展开：这只宝可梦每招打了多少
          if(expandName === m.name){
            var mvs = movesOf(m.name), sumD = 0, mi;
            for(mi = 0; mi < mvs.length; mi++) sumD += mvs[mi][1];
            if(!mvs.length){
              html += '<div style="padding:2px 0 3px 16px;font-size:10px;opacity:.55">这场还没记到招式</div>';
            } else {
              html += '<div style="padding:1px 0 4px 16px">';
              for(mi = 0; mi < Math.min(5, mvs.length); mi++){
                var pc2 = sumD ? Math.round(mvs[mi][1] * 100 / sumD) : 0;
                html += '<div style="display:flex;gap:4px;font-size:10px;line-height:1.5;color:#a9bcdc">'
                  + '<span style="flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">· ' + mvs[mi][0] + '</span>'
                  + '<span style="opacity:.8">' + mvs[mi][1] + '</span>'
                  + '<span style="width:26px;text-align:right;opacity:.5">' + pc2 + '%</span></div>';
              }
              html += '</div>';
            }
          }
        }
        if(hasDanger) html += '<div style="opacity:.55;font-size:9px;margin-top:2px">⚠ 会被 Boss 克制，别先上</div>';
        html += '<div style="opacity:.5;font-size:9px;margin-top:2px">≈N = 按种族值+克制估的秒伤（有实测用实测）；≈Ns = 预计打完秒数；估 = 这只没实测过</div>';
        // 通关用时对比：本场已用 / 上一场 / 近 10 场平均
        var seg = [];
        try{
          var oe = window.__pcOutput || {};
          if(oe.live && oe.elapsed) seg.push('本场 ' + oe.elapsed + 's');
          if(oe.lastDur) seg.push('上场 ' + oe.lastDur + 's');
          if(oe.avgDur) seg.push('均 ' + oe.avgDur + 's');
        }catch(e5){}
        if(seg.length) html += '<div style="margin-top:3px;padding-top:3px;border-top:1px solid rgba(255,255,255,.12);font-size:10px;color:#9fd8b0">⏱ ' + seg.join(' · ') + '</div>';
        // 没能对上出招记录的伤害（持续伤害、反击、日志没抓到）
        var lz = 0;
        try { var ol = window.__pcOutput; lz = ol ? (ol.loose || 0) : 0; } catch(e2){ lz = 0; }
        if(lz > 0){
          html += '<div style="display:flex;gap:4px;padding:3px 0 0;margin-top:2px;border-top:1px solid rgba(255,255,255,.12);opacity:.85">'
            + '<span style="width:12px"></span>'
            + '<span style="flex:1;color:#ffcf7a">未归属（持续伤害/反击）</span>'
            + '<span style="color:#ffcf7a;min-width:34px;text-align:right">' + lz + '</span>'
            + '<span style="opacity:.5;min-width:30px;text-align:right">-</span>'
            + '<span style="min-width:24px"></span></div>';
        }
      }
    }
    var idle0 = lastIdle();
    if(idle0 && (idle0.won || idle0.money || idle0.rare)){
      var iTxt = [];
      if(idle0.away) iTxt.push(idle0.away);
      if(idle0.won) iTxt.push(idle0.won + ' 场');
      if(idle0.money) iTxt.push('+' + idle0.money + '₽');
      if(idle0.rare) iTxt.push('★' + idle0.rare);
      var rt0 = idleRate(idle0);
      if(rt0) iTxt.push(rt0);
      html += '<div style="font-size:10px;margin:0 0 4px;color:' + (idle0.rare ? '#ffd54a' : '#9fb0cf') + '">'
        + '⏱ 上次挂机 ' + iTxt.join(' · ') + '</div>';
    }
    // 今日待办：只列做没做，点几下自己去清，不代点
    try{
      var dt0 = dailyTodo();
      if(dt0.length){
        var seg = '', miss = 0;
        for(var di = 0; di < dt0.length; di++){
          if(!dt0[di].done) miss++;
          seg += '<span style="color:' + (dt0[di].done ? '#7f9a7f' : '#ffb454') + '">' + dt0[di].n + (dt0[di].done ? '✓' : '✗') + '</span>';
          if(di < dt0.length - 1) seg += ' ';
        }
        html += '<div style="font-size:10px;margin:0 0 4px;color:#9fb0cf">今日 ' + seg
          + (miss ? ' <span style="color:#ffb454">（还差 ' + miss + ' 项）</span>' : ' <span style="color:#7f9a7f">全清</span>') + '</div>';
      }
    }catch(e){}
    var unk = unknownList();
    var bi0 = bagInfo();
    var teamLine = '';
    // 球是无限的，那串 ×621/×4,048 是消耗品数量，别当球报给用户
    if(bi0){
      teamLine = '队 ' + bi0.team + '/6';
    }
    html += '<div style="margin-top:4px;padding-top:3px;border-top:1px solid rgba(255,255,255,.07);font-size:9px;opacity:.45;display:flex;justify-content:space-between;gap:4px">'
      + (teamLine ? '<span style="color:' + (bi0.team < 6 ? '#ffb454' : '#9fb0cf') + ';opacity:1">' + teamLine + '</span>' : '')
      + '<span>图鉴 ' + DEX_N + ' · ' + DATA_VER + '</span>'
      + (unk.length
          ? '<span data-u="1" style="color:#ff9c6b;opacity:1;cursor:pointer">未收录 ' + unk.length + ' 种 ◎</span>'
          : (bossUnknown ? '<span style="color:#ff9c6b;opacity:1">认不出 Boss</span>' : '<span></span>'))
      + '</div>';
    if(showUnknown && unk.length){
      html += '<div style="margin-top:3px;padding:3px 5px;background:#2a1f1a;border:1px solid #6b4530;border-radius:5px;font-size:9px;line-height:1.6;color:#ffb08a">'
        + '未收录：' + unk.slice(0, 5).join('、') + (unk.length > 5 ? ' 等 ' + unk.length + ' 种' : '')
        + '<div style="opacity:.65;margin-top:2px">把名字告诉我，我重新挖一次 bundle 补进图鉴</div></div>';
    }
    if(html !== lastHtml){ el.innerHTML = html; lastHtml = html; }
  }
  // 面板位置记忆 + 拖动（拖标题栏移动，松手存位置）
  function savedPos(){
    try { var p = JSON.parse(localStorage.getItem('pcAssistPos') || 'null'); if (p && isFinite(p.l) && isFinite(p.t)) return p; } catch(e){}
    return null;
  }
  function savePos(x, y){
    try { localStorage.setItem('pcAssistPos', JSON.stringify({l: Math.round(x), t: Math.round(y)})); } catch(e){}
  }
  function build(){
    el = document.createElement('div');
    el.id = 'pc-assist';
    el.style.cssText = 'position:fixed;z-index:2147483001;width:216px;font:11px/1.4 -apple-system,"PingFang SC",sans-serif;color:#e8eefc;background:rgba(14,20,34,.86);border:1px solid #3b4a6b;border-radius:10px;padding:6px 7px;box-shadow:0 6px 18px rgba(0,0,0,.45);touch-action:none;-webkit-user-select:none;user-select:none;-webkit-touch-callout:none';
    var pos = savedPos();
    if (pos) {
      el.style.left = Math.max(0, Math.min(pos.l, innerWidth - 205)) + 'px';
      el.style.top = Math.max(0, Math.min(pos.t, innerHeight - 120)) + 'px';
    } else {
      el.style.left = '8px';
      el.style.bottom = '86px';
    }
    // 拖动：手指按住标题栏移动。必须 touch-action:none，否则页面滚动会把手指抢走（一拖就停）
    dragOn = false;
    var dragOx = 0, dragOy = 0, dragX = 0, dragY = 0, dragRaf = 0;
    function applyPos(){
      dragRaf = 0;
      el.style.left = dragX + 'px';
      el.style.top = dragY + 'px';
    }
    function dragMove(ev){
      if (!dragOn) return;
      if (!passed){
        if (Math.abs(ev.clientX - downX) < 6 && Math.abs(ev.clientY - downY) < 6) return;
        passed = true;
      }
      ev.preventDefault();
      dragX = Math.max(0, Math.min(ev.clientX - dragOx, innerWidth - 60));
      dragY = Math.max(0, Math.min(ev.clientY - dragOy, innerHeight - 40));
      if (!dragRaf) dragRaf = requestAnimationFrame(applyPos);
    }
    function dragEnd(ev){
      if (!dragOn) return;
      dragOn = false;
      if (dragRaf) { cancelAnimationFrame(dragRaf); dragRaf = 0; }
      el.style.left = dragX + 'px';
      el.style.top = dragY + 'px';
      savePos(dragX, dragY);
      if (passed) dragMoved = true;
      el.removeEventListener('pointermove', dragMove, true);
      el.removeEventListener('pointerup', dragEnd, true);
      el.removeEventListener('pointercancel', dragEnd, true);
      try { if (ev && ev.pointerId != null && el.releasePointerCapture) el.releasePointerCapture(ev.pointerId); } catch(err){}
    }
    var downX = 0, downY = 0, passed = false;
    el.addEventListener('pointerdown', function(){ lastTouch = Date.now(); }, true);
    el.addEventListener('pointerdown', function(e){
      e.stopPropagation();
      if (e.target.closest('[data-tg]')) return;   // 收起/展开 按钮：不拖，交给 click
      var head = e.target.closest('[data-h]');
      if (!head) return;
      e.preventDefault();
      var r = el.getBoundingClientRect();
      downX = e.clientX; downY = e.clientY; passed = false;
      dragOx = e.clientX - r.left;
      dragOy = e.clientY - r.top;
      dragX = r.left;
      dragY = r.top;
      el.style.left = r.left + 'px';
      el.style.top = r.top + 'px';
      el.style.bottom = '';
      dragOn = true;
      try { if (e.pointerId != null && el.setPointerCapture) el.setPointerCapture(e.pointerId); } catch(err){}
      el.addEventListener('pointermove', dragMove, true);
      el.addEventListener('pointerup', dragEnd, true);
      el.addEventListener('pointercancel', dragEnd, true);
    }, true);
    var tgTime = 0;
    // 收起/展开：抬手就响应（不等 click），避免 WKWebView 里点击被吞
    el.addEventListener('pointerup', function(e){
      var tg = e.target.closest('[data-tg]');
      if(!tg) return;
      e.stopPropagation();
      tgTime = Date.now();
      if(open){ curMode = 'mini'; manualFull = false; userMin = true; }
      else { open = true; userMin = false; }
      lastHtml = ''; render();
    }, true);
    el.addEventListener('click', function(e){
      e.stopPropagation();
      if (dragMoved) { dragMoved = false; return; }
      // 收起/展开按钮：pointerup 已经切过了，这里必须吃掉这次 click，否则会立刻又切回去（表现为「点很多次才收起」）
      if (e.target.closest('[data-tg]')) {
        if (Date.now() - tgTime < 500) return;
        if (open) { curMode = 'mini'; manualFull = false; userMin = true; }
        else { open = true; userMin = false; }
        lastHtml = ''; render(); return;
      }
      // 迷你胶囊：点一下就展开成完整面板（但刚点完收起的这次 click 不算）
      if (curMode === 'mini') {
        if (Date.now() - tgTime < 500) return;
        curMode = 'full'; manualFull = true; userMin = false; lastHtml = '';
        el.style.width = '216px'; el.style.padding = '6px 7px';
        render(); return;
      }
      var autoBtn = e.target.closest('[data-a]');
      if (autoBtn) {
        if (autoMode()) { setBossTypes(activeBossTypes().slice()); setAutoMode(false); }
        else setAutoMode(true);
        lastHtml = ''; render(); return;
      }
      var head = e.target.closest('[data-h]');
      if(head){ return; }
      var ubtn = e.target.closest('[data-u]');
      if(ubtn){ showUnknown = !showUnknown; lastHtml = ''; render(); return; }
      var mbtn = e.target.closest('[data-m]');
      if(mbtn){
        var mn = mbtn.getAttribute('data-m');
        expandName = (expandName === mn) ? '' : mn;
        lastHtml = ''; render(); return;
      }
      var afb = e.target.closest('[data-af]');
      if(afb){ autoFill(); lastHtml = ''; render(); return; }
      var afr = e.target.closest('[data-afr]');
      if(afr){ if(teamScreenRoot()) syncTeamWrite(); else autoFillReplace(); lastHtml = ''; render(); return; }
      var oob = e.target.closest('[data-oo]');
      if(oob){ applyOrder(false); lastHtml = ''; render(); return; }
      var ob = e.target.closest('[data-o]');
      if(ob){
        setOrderOn(!orderOn());
        if(orderOn()) applyOrder(false); else flash('自动排阵已关');
        lastHtml = ''; render(); return;
      }
      var sbtn = e.target.closest('[data-s]');
      if(sbtn){ setSortMode(sbtn.getAttribute('data-s')); lastHtml = ''; render(); return; }
      var chip = e.target.closest('[data-t]');
      if(chip){
        var t = chip.getAttribute('data-t'), cur = activeBossTypes().slice(), k = cur.indexOf(t);
        if(k >= 0) cur.splice(k, 1); else { if(cur.length >= 2) cur.shift(); cur.push(t); }
        setAutoMode(false); setBossTypes(cur); lastHtml = ''; render(); return;
      }
      var row = e.target.closest('[data-n]');
      if(row) search(row.getAttribute('data-n'));
    }, true);
    document.body.appendChild(el);
  }
  function publishKnown(){
    try{
      var ms = myMons(), arr = [], seen = {}, i, nm;
      for(i = 0; i < ms.length; i++){
        nm = PCDEX[ms[i].id] ? PCDEX[ms[i].id][0] : '';
        if(nm && !seen[nm]){ seen[nm] = 1; arr.push(nm); }
      }
      window.__pcKnown = arr;
    }catch(e){}
  }
  function tick(){
    catchIdle();
    try{ if(Date.now() - (window.__pcBossDpsAt || 0) > 4000){ window.__pcBossDpsAt = Date.now(); saveBossDps(); } }catch(e){}
    publishKnown();
    refreshUidMap();
    try { bossNow = detectBoss(); } catch(e){}
    watchBossRound();
    var picker = document.querySelector('#evt-pc') || document.querySelector('.evt-pc');
    if(!picker){
      var ts0 = document.querySelector('#screen-team');
      if(ts0){
        // #screen-team 是 fixed 定位，offsetParent 恒为 null，只能用计算样式+尺寸判断
        var cs0 = getComputedStyle(ts0), rc0 = ts0.getBoundingClientRect();
        if(cs0.display !== 'none' && cs0.visibility !== 'hidden' && rc0.width > 0) picker = ts0;
      }
    }
    // 队伍弹窗打开 -> 完整面板（顺手重置手动展开标记）；战斗中/平时 -> 迷你胶囊
    var np = !!picker;
    if(np && !wasPicker){ curMode = 'full'; manualFull = false; userMin = false; }   // 刚打开界面：默认展开
    if(!np) userMin = false;                                                        // 离开界面后清掉"主动收起"
    wasPicker = np;
    if(userMin) curMode = 'mini';
    else if(np) curMode = 'full';
    else if(!manualFull) curMode = 'mini';
    else if(manualFull && !expandName && !dragOn && (Date.now() - lastTouch) > 15000){
      // 手点开的完整面板：15 秒没碰就自动收回，避免一直挡着战斗画面
      manualFull = false; curMode = 'mini'; lastHtml = '';
    }
    // 自动排阵：认到 Boss 就把计划写好（不打断当前这局，下次启动生效）
    try{
      if(orderOn() && bossNow && bossNow.types && bossNow.types.length && (Date.now() - orderCheckAt) > 20000){
        orderCheckAt = Date.now();
        var curT = (saveGet() || {}).team || [];
        var arrT = bestOrder(null);
        if(arrT && !sameOrder(curT, arrT.map(function(a){ return a.uid; }))) applyOrder(true);
      }
    }catch(e){}
    if(!el || !el.isConnected) build();
    el.style.display = '';
    // 手指刚按下面板时先别重写 innerHTML，否则点击会落空
    if(!dragOn && (Date.now() - lastTouch) > 1200) render();
  }
  var orderCheckAt = 0;
  setInterval(tick, 800);
  tick();

  try{window.__pcAFProbe={teamScreenRoot:teamScreenRoot,bestSix:bestSix,teamFree:teamFree,pickRoot:pickRoot,freeSlots:freeSlots,slotEls:slotEls,autoFill:autoFill,rank:rank,sortMode:sortMode,clearModal:clearGameModal,hasModal:hasGameModal,syncTeam:syncTeamWrite};}catch(e){}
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

      // 把「本场 / 上一场」每只宝可梦的输出暴露给克制助手面板，让它在排序时也能一起看
      var lastRunOutput = {}, lastDpsMap = {}, lastLoose = 0;
      function lastRunFrom(list){
        var m = {}, i;
        for (i = 0; i < list.length; i++) m[list[i][0]] = list[i][1];
        return m;
      }
      function publishOutput(last){
        try {
          if (last && Object.keys(last).length) lastRunOutput = last;
          var cur = lastRunFrom(monTotals());
          var live = !!(lastActivity && (now() - lastActivity) <= 12000 && Object.keys(cur).length);
          var dmap = {};
          try {
            for (var kk in cur) {
              if (!Object.prototype.hasOwnProperty.call(cur, kk)) continue;
              var sp = monSpan[kk];
              var span = sp ? (sp.l - sp.f + 600) : 0;
              if (span < 800) span = 800;
              dmap[kk] = Math.round(cur[kk] * 1000 / span);
            }
            if (live) { lastDpsMap = dmap; lastLoose = loose; }
          } catch (e2) {}
          var el = 0, lDur = 0, avgDur = 0, dn = 0, dsum = 0;
          try { el = levelStart ? Math.max(1, Math.round((now() - levelStart) / 1000)) : 0; } catch (e3) {}
          try {
            if (history.length && history[0].dur) lDur = history[0].dur;
            for (var hi = 0; hi < history.length; hi++) {
              var hd = history[hi].dur || 0;
              if (hd > 0) { dsum += hd; dn++; }
            }
            if (dn) avgDur = Math.round(dsum / dn);
          } catch (e4) {}
          var tot = 0, dpsNow = 0, ep = -1, mv = {};
          try {
            tot = total || 0;
            var cut3 = now() - WINDOW_MS, s3 = 0;
            for (var ei = events.length - 1; ei >= 0; ei--) {
              if (events[ei].t >= cut3) s3 += events[ei].d; else break;
            }
            var sp3 = WINDOW_MS;
            if (levelStart && (now() - levelStart) < WINDOW_MS) sp3 = Math.max(1000, now() - levelStart);
            dpsNow = Math.round(s3 / (sp3 / 1000));
            ep = enemyPct();
            mv = moveBreakdown();
          } catch (e6) {}
          window.__pcOutput = { cur: cur, last: lastRunOutput, live: live, elapsed: el, loose: live ? loose : lastLoose,
            lastDur: lDur, avgDur: avgDur, total: tot, dpsNow: dpsNow, enemyPct: ep, moves: mv,
            dps: live ? dmap : lastDpsMap, lastDps: lastDpsMap };
        } catch (err) {}
      }
      // 本场每只宝可梦的输出合计（同一只的多个招式合并），用于打完给个排名
      function monTotals(){
        var map = {}, out = [], k, n;
        for (k in levelRecords){
          if (!Object.prototype.hasOwnProperty.call(levelRecords, k)) continue;
          var r = levelRecords[k];
          if (!r) continue;
          n = r.n || '';
          if (!n) continue;
          map[n] = (map[n] || 0) + (r.d || 0);
        }
        for (n in map){
          if (!Object.prototype.hasOwnProperty.call(map, n)) continue;
          out.push([n, map[n]]);
        }
        out.sort(function(a, b){ return b[1] - a[1]; });
        return out;
      }

      var summaryEl = null, summaryTimer = 0;
      function closeRunSummary(){
        if (summaryTimer) { clearTimeout(summaryTimer); summaryTimer = 0; }
        if (summaryEl && summaryEl.parentNode) summaryEl.parentNode.removeChild(summaryEl);
        summaryEl = null;
      }
      // 打完一场：屏幕上方弹一张「本场输出排名」，输出最高的排第一
      function showRunSummary(){
        try {
          var list = monTotals();
          if (!list.length) return;
          closeRunSummary();
          var total = 0, i;
          for (i = 0; i < list.length; i++) total += list[i][1];
          if (!total) return;
          var wrap = document.createElement('div');
          wrap.id = 'pc-run-sum';
          wrap.style.cssText = 'position:fixed;left:50%;top:64px;transform:translateX(-50%);z-index:2147483002;min-width:212px;max-width:84vw;background:rgba(14,20,34,.95);border:1px solid #3b4a6b;border-radius:12px;padding:9px 11px;color:#e8eefc;font:12px/1.5 -apple-system,"PingFang SC",sans-serif;box-shadow:0 10px 26px rgba(0,0,0,.5)';
          var html = '<div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px"><b>本场输出排名</b><span style="opacity:.55;font-size:11px">合计 ' + total + '</span></div>';
          for (i = 0; i < Math.min(list.length, 6); i++){
            var pct = Math.round(list[i][1] * 100 / total);
            var col = i === 0 ? '#ffd54a' : '#9fb4dc';
            html += '<div style="display:flex;gap:6px;align-items:center;padding:2px 0">'
              + '<span style="width:14px;color:' + col + '">' + (i + 1) + '</span>'
              + '<span style="flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">' + list[i][0] + '</span>'
              + '<span style="color:' + col + '">' + list[i][1] + '</span>'
              + '<span style="width:34px;text-align:right;opacity:.5">' + pct + '%</span></div>';
          }
          html += '<div style="margin-top:6px;opacity:.45;font-size:10px;text-align:center">点一下关闭</div>';
          wrap.innerHTML = html;
          wrap.addEventListener('click', function(e){ e.stopPropagation(); closeRunSummary(); }, true);
          wrap.addEventListener('pointerdown', function(e){ e.stopPropagation(); }, true);
          document.body.appendChild(wrap);
          summaryEl = wrap;
          summaryTimer = setTimeout(closeRunSummary, 12000);
        } catch (err) {}
      }

      function archiveRun(){
        try {
          if (runArchived) return;
          var rec = recordsSummary();
          if (!rec.total) return;
          var top = rec.list.length ? rec.list[0] : null;
          var dur = levelStart ? Math.max(1, Math.round((now() - levelStart) / 1000)) : 0;
          history.unshift({
            t: now(), total: rec.total, peak: peakDps, casts: castCount,
            n: top ? top[0] : '', d: top ? top[1] : 0, cnt: rec.count, dur: dur
          });
          if (history.length > HISTORY_MAX) history = history.slice(0, HISTORY_MAX);
          runArchived = true;
          saveHistory();
          publishOutput(lastRunFrom(monTotals()));
          showRunSummary();
        } catch (err) {}
      }

      function resetLevelAll(){
        runArchived = false;
        levelRecords = {};
        monSpan = {};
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

      // 敌方剩余血量百分比（读敌方血条宽度，只读）
      function enemyPct(){
        try {
          var e = document.querySelector('#enemy-slot .enemy:not(.fxclone)');
          if (!e) return -1;
          var bar = e.querySelector('.hp > div');
          if (!bar) return -1;
          var w = parseFloat(bar.style.width);
          if (!isFinite(w)) return -1;
          return Math.max(0, Math.min(100, w));
        } catch (err) { return -1; }
      }
      // 每只宝可梦的招式拆分 [[招式, 伤害], ...]（按伤害降序）
      function moveBreakdown(){
        var by = {}, k;
        try {
          for (k in levelRecords) {
            if (!Object.prototype.hasOwnProperty.call(levelRecords, k)) continue;
            var r = levelRecords[k];
            if (!r || !r.n) continue;
            if (!by[r.n]) by[r.n] = [];
            by[r.n].push([r.m, r.d]);
          }
          for (k in by) {
            if (!Object.prototype.hasOwnProperty.call(by, k)) continue;
            by[k].sort(function(a, b){ return b[1] - a[1]; });
          }
        } catch (err) {}
        return by;
      }
      var monSpan = {};   // 宝可梦名 -> {f: 首次伤害时间, l: 最近伤害时间}，用于算秒伤
      function addToRecords(n, m, v){
        var key = n + '\u0001' + m;
        var r = levelRecords[key];
        if (!r) r = levelRecords[key] = { n: n, m: m, d: 0 };
        r.d += v;
        var t = now();
        var sp = monSpan[n];
        if (!sp) monSpan[n] = { f: t, l: t };
        else { if (t < sp.f) sp.f = t; if (t > sp.l) sp.l = t; }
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

      // 战斗日志里的名字可能带「Lv100」「野生的」「空格」等前缀，先归一化，尽量对上队伍里的名字，
      // 否则伤害会归不上去（面板上就显示成「-」）
      function normName(n){
        try {
          if (!n) return '';
          var t = String(n).replace(/\s+/g, '').replace(/^野生的|^对手的|^敌方的/g, '').replace(/Lv\d+/gi, '').replace(/等级\d+/g, '');
          if (!t) return '';
          // 英文界面：先把 "Chesnaught" 这类英文名换成中文名，才能和队伍名单对上
          var al = window.__pcAlias;
          if (al) {
            var t2 = String(n).replace(/\s+/g, '').replace(/^野生的|^对手的|^敌方的/i, '');
            if (al[t2]) return al[t2];
            var bk = '';
            for (var ak in al) { if (ak && t2.indexOf(ak) >= 0 && ak.length > bk.length) bk = ak; }
            if (bk) return al[bk];
          }
          var known = window.__pcKnown;
          if (known && known.length) {
            for (var i = 0; i < known.length; i++) if (known[i] === t) return t;
            var best = '';
            for (var j = 0; j < known.length; j++) {
              var k2 = known[j];
              if (k2 && t.indexOf(k2) >= 0 && k2.length > best.length) best = k2;
            }
            if (best) return best;
          }
          return t;
        } catch (e) { return n || ''; }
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
        latestCast = { n: normName(attacker), m: moveName, t: t };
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
          try { window.__pcLastAct = Date.now(); } catch (e0) {}
          // 收获流水：开战数、击倒数、重复宠转的经验（挂机时不用盯着动画看结果）
          try {
            var hv = window.__pcHarvest;
            if (!hv) { hv = { battles: 0, kills: 0, exp: 0 }; window.__pcHarvest = hv; }
            var t0 = stripTags(html);
            var me = t0.match(/([\d,]{2,})\s*(?:EXP|经验)/i);
            if (me) { var ev = parseInt(me[1].replace(/,/g, ''), 10); if (ev > 0) hv.exp += ev; }
            if (/wants to battle|appeared|想要对战|出现了/i.test(t0)) hv.battles++;
            if (/fainted|倒下了/i.test(t0)) hv.kills++;
          } catch (e1) {}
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
          if (/野生的|野生|对手的|敌方|敌人|sauvage|ennemi|\bwild\b|\bfoe\b/i.test(txt)) return;
          var attacker = '';
          var moveName = '';
          // 招式名是这句里最后一段加粗（有的版本会把宝可梦名字也加粗）
          var bolds = html.match(/<b[^>]*>([^<]{1,40})<\/b>/gi) || [];
          if (bolds.length) {
            var lastBold = bolds[bolds.length - 1];
            var lastAt = html.lastIndexOf(lastBold);
            moveName = stripTags(lastBold).trim();
            var head = stripTags(html.slice(0, lastAt < 0 ? 0 : lastAt)).trim();
            var hm = head.match(/^(.{1,28}?)\s*(?:使出了|使用了|utilise|used)\s*$/i);
            if (hm) attacker = hm[1].trim();
            else attacker = head.replace(/(使出了|使用了|utilise|\bused\b)/gi, '').trim();
          }
          if (!attacker || !moveName) {
            var fm = txt.match(/^\s*(.{1,28}?)\s*(?:使出了|使用了|utilise|used)\s*(.{1,40}?)\s*[！!]/i);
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
        publishOutput(null);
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
        // 战斗停了很久：结算这一场并清零，防止「本场输出」跨关一直累加
        try {
          var t2 = now();
          if (lastActivity && (t2 - lastActivity) > 25000 && Object.keys(levelRecords).length) {
            flushPending();
            archiveRun();
            resetLevelAll();
            resetDpsWindow();
            battleOver = false;
            lastActivity = 0;
          }
        } catch (err) {}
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
