# Poke'Catch iOS 自用版（Xcode 工程 · Safari 内核版）

把网页游戏 <https://pokecatch-online.app> 装进 iPhone 的套壳 App，**仅供自己自用**。

- **Safari 内核**：主界面用系统的 `SFSafariViewController` 承载网页，与 Safari 共享 Cookie 和本地存储
  - Google / Discord 登录都能在 App 内正常完成（Google 的 OAuth 政策禁止 WKWebView 内嵌登录，但允许 SFSafariViewController）
  - 在线存档、本地存档都会在 App 内生效
  - 不再有安全区遮挡问题（Safari 自己处理状态栏 / 刘海 / 底部工具栏）
- 原生 Swift / UIKit，零第三方依赖
- 深色主题 `#12141C`，自带 App 图标（Poke'Catch 像素球）和启动画面
- 每次启动自动全屏打开游戏；点了 Safari 的「完成」关掉后，会停在「进入游戏」页，点一下即可重开
- 自带 **未签名 IPA 构建流水线**（GitHub Actions + 本地脚本），方便自己自签

> 早期版本用的是 WKWebView（界面更“全屏无地址栏”，但 Google 登录在 WKWebView 里会被 Google 拒绝，只会跳到应用内 Safari、登录状态进不了 App 本体），已替换为现在的 Safari 内核版。

---

## 一、三条路，按你的情况选

| 你的情况 | 推荐做法 |
|---|---|
| **想自己自签**，但没有 Mac | 用 **GitHub Actions** 在线编译出未签名 IPA（免费），再导入自签工具 → 看 **第二节 · 路线 A** |
| **想自己自签**，有 Mac（或朋友的 Mac） | 用一行脚本生成未签名 IPA → 看 **第二节 · 路线 B** |
| 有 Mac，且不介意 7 天重新 Run 一次 | 直接用 Xcode 装到手机，最省事 → 看 **第三节** |

自签工具（任选你顺手的）：爱思助手（工具箱 → IPA 签名）、Sideloadly、AltStore / SideStore、轻松签 / ESign、TrollStore（仅特定 iOS 版本支持）等。它们都只需要一个 **未签名 IPA** + 你自己的 Apple ID。

---

## 二、自己自签：先拿到未签名 IPA

### 路线 A：GitHub Actions 在线编译（不需要 Mac，免费）

> 原理：把工程推到你的 GitHub 仓库，GitHub 提供免费 macOS 构建机，自动跑 `xcodebuild`（不签名）并打包出 `PokeCatch-unsigned.ipa`，在 Actions 页面下载即可。仓库里已经写好了流水线 `.github/workflows/build-unsigned-ipa.yml`。

1. 在 **github.com** 新建一个 **Public** 仓库（比如 `pokecatch-ios`）。
2. **把工程传到仓库**：
   - **命令行（推荐）**：在解压后的 `PokeCatch-iOS` 文件夹里执行（把 `<你的用户名>` 换成你的 GitHub 用户名）：
     ```bash
     git init -b main
     git add .
     git commit -m "init"
     git remote add origin https://github.com/<你的用户名>/pokecatch-ios.git
     git push -u origin main
     ```
   - **网页上传**：新建空仓库页面点 **uploading an existing file**，把解压后文件夹里的**全部内容**（含隐藏目录 `.github`、`.gitignore`）拖进去，点 **Commit changes**。
3. 打开仓库顶部的 **Actions** → 等 **Build unsigned IPA** 跑完（约 1~3 分钟，变绿 ✅）；没自动跑就点进去点 **Run workflow**。
   - 注意：`runs-on` 用的是 `macos-15-intel`。`macos-latest` 目前是 arm64 小规格机器，排队很慢（实测 15 分钟分不到机器会被取消）。
4. 点进这次运行 → 页面底部 **Artifacts** → 下载 **PokeCatch-unsigned-ipa**（下载下来是个 zip）→ 解压出里面的 **`PokeCatch-unsigned.ipa`**。
5. 用你的自签工具导入这个 IPA，用你的 Apple ID 签名安装到手机。

**费用与额度**：公开仓库用 macOS 构建机免费；私有仓库每月有 2000 分钟免费额度（macOS 按 10 倍折算，约 200 分钟），一次构建 1~3 分钟，够用。

**如果 Actions 里是红色 ❌**：点进失败的步骤，把报错日志复制或截图发我。

### 路线 B：有 Mac，本地一行命令生成

前提：Mac 上装了 Xcode（App Store 免费下载，只需安装，**不用登录 Apple ID**）。

在解压后的 `PokeCatch-iOS` 文件夹里打开「终端」执行：

```bash
bash scripts/build-unsigned-ipa.sh
```

等 1~2 分钟，文件夹里会出现 **`PokeCatch-unsigned.ipa`**，拿去自签即可。

### 拿到 IPA 之后

- 用自签工具（爱思助手 / Sideloadly / AltStore / 轻松签 等）选「IPA 签名 / 自签」，导入 `PokeCatch-unsigned.ipa`，填你自己的 Apple ID，签完安装到手机。
- 首次安装后，如果手机提示「不受信任的开发者」：**设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID**。
- 免费 Apple ID 签的 App **7 天过期**，到期前在自签工具里重新签名**覆盖安装**一次即可续期（**别先卸载 App**）。

---

## 三、用 Xcode 直接装到手机（有 Mac 时，最省事）

| 项目 | 要求 |
|---|---|
| 电脑 | 一台 **Mac**（macOS 13 或更新），安装 **Xcode 14 或更新**（建议 15+） |
| 手机 | iPhone，iOS 15 及以上 |
| 数据线 | 连接 iPhone 和 Mac（首次必须用线） |
| 账号 | 普通 Apple ID 即可（免费「个人团队」签名，7 天有效） |

1. 解压后**双击 `PokeCatch.xcodeproj`** 打开工程。
2. **配置签名**：左侧点蓝色工程图标 **PokeCatch** → TARGETS **PokeCatch** → **Signing & Capabilities** → 勾选 **Automatically manage signing** → **Team** 选你的 Apple ID（列表为空就点 `Add an Account…` 登录）→ **Bundle Identifier** 建议改成 `com.你的名字.pokecatch`。
3. **连接 iPhone**：数据线连 Mac，手机点 **信任**；**设置 → 通用 → VPN 与设备管理** 里信任你的开发者证书；iOS 16+ 还要在 **设置 → 隐私与安全性 → 开发者模式** 打开并重启。
4. Xcode 顶部选你的 iPhone → 点 **▶ Run**（⌘R），装完桌面出现 **Poke'Catch** 图标。
5. 免费签名 7 天过期后，连 Mac 重新 **▶ Run** 一次覆盖安装即可续期；**不要手动删除 App**。

---

## 四、存档与登录说明

- **存储在哪**：Safari 内核版和 Safari 浏览器共用同一个存储池（Cookie / localStorage）。也就是说：
  - 之前在 Safari（或应用内 Safari 页面）里登录的账号，打开这个 App 直接就是已登录状态；
  - 在 App 里登录 Google / Discord、开新游戏、玩出来的进度，也都写在这份存储里。
- 和 Safari **互通**：在 App 里玩完，用 Safari 打开 `pokecatch-online.app` 也能接着玩；反之亦然。
- 早期 WKWebView 版 App 里的那份本地存档**不在**这个存储池里，Safari 内核版看不到它（这是之前说明过的取舍）。
- 删除 App 不会清掉 Safari 的数据，想彻底清除要在 **设置 → Safari 浏览器 → 清除历史记录与网站数据**。
- 登录后在线存档会跟着账号走（换设备登录同一账号即可找回）；不登录时进度保存在本机 Safari 存储中。

## 五、常见问题

| 现象 | 处理 |
|---|---|
| 打开 App 直接进游戏，顶部有 Safari 地址栏/底部工具栏 | 正常，这就是 Safari 内核版 |
| 点了左上角「完成」 | 会回到「进入游戏」页，点按钮即可重新打开 |
| 想在 App 里换账号 / 退出登录 | 游戏内「设置 → 账号 → 退出登录」 |
| GitHub Actions 报错 ❌ | 点进失败步骤看日志，发我修 |
| 自签后提示「不受信任的开发者」 | 设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID |
| 7 天后打不开 | 免费签名到期，用自签工具重新签名**覆盖安装** |
| Xcode 报 `Signing ... requires a development team` | 见第三节第 2 步，选 Team |
| Xcode 报 `Failed to register bundle identifier` | Bundle Identifier 重名，改成 `com.你的名字.pokecatch` |
| Xcode 报 `Developer Mode disabled` | 设置 → 隐私与安全性 → 开发者模式 → 打开并重启 |

## 六、想改点什么

| 需求 | 改哪里 |
|---|---|
| 换入口网址 | `PokeCatch/SafariContainerViewController.swift` 里的 `homeURL` |
| 顶部栏 / 按钮配色 | 同文件 `themeColor`、`accentColor` 及 `preferredBarTintColor` / `preferredControlTintColor` |
| 桌面显示的名字 | `PokeCatch/Info.plist` 的 `CFBundleDisplayName` |
| App 图标 | 替换 `Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`（1024×1024，不能带透明通道） |

## 七、文件结构

```
PokeCatch-iOS/
├── .github/workflows/build-unsigned-ipa.yml   # GitHub Actions：自动编译未签名 IPA
├── scripts/build-unsigned-ipa.sh              # Mac 本地脚本：生成未签名 IPA
├── .gitignore
├── PokeCatch.xcodeproj/
│   ├── project.pbxproj                        # 工程文件
│   ├── project.xcworkspace/
│   └── xcshareddata/xcschemes/PokeCatch.xcscheme
├── PokeCatch/
│   ├── AppDelegate.swift                      # 应用入口，配置 SceneDelegate
│   ├── SceneDelegate.swift                    # 创建窗口，挂载 SafariContainerViewController
│   ├── SafariContainerViewController.swift    # 核心：SFSafariViewController 全屏承载游戏
│   ├── Info.plist                             # 场景、启动屏、状态栏、方向等配置
│   └── Assets.xcassets/
│       ├── AppIcon.appiconset/AppIcon-1024.png
│       ├── LaunchLogo.imageset/               # 启动画面中央的像素球
│       ├── LaunchBackground.colorset/         # #12141C 启动背景
│       └── AccentColor.colorset/
└── README.md
```

## 八、说明

- 本工程只是把公开网页包装成个人自用的 App 外壳，游戏内容、账号系统、版权均归 Poke'Catch 作者及相应权利人所有，**请不要公开分发或上架 App Store**（他人网站授权 + 宝可梦 IP + 网页套壳过不了审核）。
- Google 的 OAuth 不允许在 WKWebView 里登录（会返回 403 `disallowed_useragent`），官方推荐的替代就是 SFSafariViewController / 系统浏览器，本工程用的正是这个方案。