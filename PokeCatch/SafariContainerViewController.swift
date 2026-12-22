import UIKit
import SafariServices

/// 主界面：用系统的 SFSafariViewController 承载 https://pokecatch-online.app
///
/// 为什么用 Safari 内核而不是 WKWebView：
/// - SFSafariViewController 与 Safari 共享 Cookie / 本地存储（同一个存储池）
/// - Google 的 OAuth 政策明确禁止在 WKWebView 这类内嵌浏览器里登录，但允许 SFSafariViewController
/// - 所以 Google / Discord 登录、在线存档、本地存档都能在 App 内正常生效
///
/// 交互：
/// - 进入 App 自动全屏打开游戏页面（Safari 自带地址栏与底部工具栏，可正常返回/刷新/分享）
/// - 如果在游戏里点了「完成」把 Safari 关掉，会回到一个「进入游戏」页面，点一下即可重新进入
final class SafariContainerViewController: UIViewController, SFSafariViewControllerDelegate {

    // MARK: - 配置

    /// 游戏入口地址
    private let homeURL = URL(string: "https://pokecatch-online.app/")!

    /// 主题色 #12141C（与网页 background_color 一致）
    private let themeColor = UIColor(red: 0x12 / 255.0, green: 0x14 / 255.0, blue: 0x1C / 255.0, alpha: 1)

    /// 强调色（橙色）
    private let accentColor = UIColor(red: 0.96, green: 0.45, blue: 0.16, alpha: 1)

    // MARK: - 状态与子视图

    private var safari: SFSafariViewController?
    private var isPresenting = false

    private let logoView = UIImageView(image: UIImage(named: "LaunchLogo"))
    private let titleLabel = UILabel()
    private let hintLabel = UILabel()
    private let enterButton = UIButton(type: .system)

    // MARK: - 生命周期

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = themeColor
        setupContinueScreen()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 首次进入自动打开游戏
        presentSafariIfNeeded()
    }

    // MARK: - 「继续游戏」页（Safari 被关掉后显示）

    private func setupContinueScreen() {
        logoView.translatesAutoresizingMaskIntoConstraints = false
        logoView.contentMode = .scaleAspectFit

        titleLabel.text = "Poke'Catch"
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.textAlignment = .center

        hintLabel.text = "进度保存在 Safari 的存储里，不会丢。\n点下面按钮重新进入游戏。"
        hintLabel.textColor = UIColor(white: 1, alpha: 0.7)
        hintLabel.font = .systemFont(ofSize: 14)
        hintLabel.numberOfLines = 0
        hintLabel.textAlignment = .center

        if #available(iOS 15.0, *) {
            var config = UIButton.Configuration.filled()
            config.baseBackgroundColor = accentColor
            config.baseForegroundColor = .white
            config.cornerStyle = .large
            config.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 40, bottom: 14, trailing: 40)
            config.title = "进入游戏"
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFont.systemFont(ofSize: 18, weight: .semibold)
                return outgoing
            }
            enterButton.configuration = config
        } else {
            enterButton.setTitle("进入游戏", for: .normal)
            enterButton.setTitleColor(.white, for: .normal)
            enterButton.titleLabel?.font = .systemFont(ofSize: 18, weight: .semibold)
            enterButton.backgroundColor = accentColor
            enterButton.layer.cornerRadius = 14
            enterButton.contentEdgeInsets = UIEdgeInsets(top: 14, left: 40, bottom: 14, right: 40)
        }
        enterButton.addTarget(self, action: #selector(enterTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [logoView, titleLabel, hintLabel, enterButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            logoView.widthAnchor.constraint(equalToConstant: 108),
            logoView.heightAnchor.constraint(equalToConstant: 108),

            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 36),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -36),
        ])
    }

    // MARK: - 打开 / 重开 Safari 视图

    private func makeSafari() -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        configuration.barCollapsingEnabled = false

        let vc = SFSafariViewController(url: homeURL, configuration: configuration)
        vc.delegate = self
        vc.dismissButtonStyle = .done
        vc.preferredBarTintColor = themeColor
        vc.preferredControlTintColor = accentColor
        vc.modalPresentationStyle = .fullScreen
        return vc
    }

    private func presentSafariIfNeeded() {
        guard safari == nil, !isPresenting, presentedViewController == nil else { return }
        isPresenting = true
        let vc = makeSafari()
        safari = vc
        present(vc, animated: false) { [weak self] in
            self?.isPresenting = false
        }
    }

    @objc private func enterTapped() {
        presentSafariIfNeeded()
    }

    // MARK: - SFSafariViewControllerDelegate

    /// 用户点了 Safari 的「完成」把页面关掉：回到「进入游戏」页，点击可重新打开
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        safari = nil
        isPresenting = false
    }

    /// 首次加载完成回调（预留：加载失败时 Safari 会显示自己的错误页，可下拉刷新）
    func safariViewController(_ controller: SFSafariViewController, didCompleteInitialLoad didLoadSuccessfully: Bool) {
    }
}