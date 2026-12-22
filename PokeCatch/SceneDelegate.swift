import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)
        // 与网页主题色 #12141C 保持一致，避免启动/转场时闪白
        window.backgroundColor = UIColor(red: 0x12 / 255.0, green: 0x14 / 255.0, blue: 0x1C / 255.0, alpha: 1)
        window.rootViewController = SafariContainerViewController()
        self.window = window
        window.makeKeyAndVisible()
    }
}