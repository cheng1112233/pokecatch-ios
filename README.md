# Poke'Catch iOS 自用版（Xcode 工程）

把网页游戏 <https://pokecatch-online.app> 装进 iPhone 的一个极简 WKWebView 套壳 App，**仅供自己自用**。

- 原生 Swift / UIKit，零第三方依赖，不用 CocoaPods、不用 Node
- 自动持久化本地存档（未登录时游戏进度保存在 App 内，不会随浏览器清理而丢失）
- 深色主题 `#12141C`，自带 App 图标（Poke'Catch 像素球）和启动画面
- 站内链接留在 App 内；**Discord 登录（含 discord.com / supabase.co 登录回调）也在 App 内完成**，登录态留在 App 自己的存储里；其余站外链接（赞助页、Google 登录等）用应用内 Safari 打开
- 加载失败显示重试页；**摇一摇手机**弹出快捷菜单：刷新页面 / 保存存档快照 / 恢复存档快照 / **导入存档（从文件）** / **导出存档到文件**
- **存档导入 / 导出**：摇一摇 →「导出存档到文件…」把当前 localStorage 存档导出成 `PokeCatch存档_时间.json`（可存到「文件」、发微信/电脑）；换机或别人给存档时摇一摇 →「导入存档（从文件）…」选这个 JSON 即可覆盖导入（导入前自动把当前进度备份成快照）；兼容本 App 导出文件、快照记录、纯 localStorage 键值字典三种格式
- **屏幕常亮**：玩的时候不自动锁屏；**防误触**：已关闭屏幕左边缘右滑返回（战斗里不会滑一下就退出）
- **存档快照（时间机器）**：摇一摇 →「保存存档快照」，最多保留 10 个时间点；在游戏里操作失误时可以一键恢复（恢复前会先把当前进度自动备份一条），用来回档保命
- **实时 DPS 悬浮窗**：战斗时左上角出现一个可拖动的小胶囊，两行显示：①「最近 10 秒 DPS · 本关累计伤害」（开局不足 10 秒按实际经过时长归一，不会被窗口稀释）②「我方最近使用的招式名」（如 `招式 喷射火焰 · 电光一闪 · 火焰牙`）；只统计战斗飘字和战斗日志里的文字，只读不改游戏数据；没在战斗时自动隐藏，拖到哪会记住位置；**轻点胶囊**会展开「本关输出 TOP 10」毛玻璃面板（右上角 ✕ 或再点胶囊收起）：每条 = 我方宝可梦名 · 招式名 + 本关累计输出（数字右对齐），底部显示「本关合计」并注明总条数；**每过一关自动清零**（DPS、累计伤害、招式、明细全部一起归零；识别到「通过了第N层/你打败了X/挑战结束」等过关提示，或敌人消失一段时间后下一关第一招时）
- **本段收获流水（v1.7.2）**：面板直接显示「本段 58 场 · 击倒 197 · 经验 +261.6万」，不用盯战斗动画也能知道这段时间打了多少、重复宠转了多少经验（只读日志，不改游戏）
- **挂机效率（v1.7.1）**：停摆检测——超过 5 分钟没有任何战斗动作，迷你胶囊显示红色「停 7m」、面板显示「⚠ 挂机可能停了」（球空/败北/卡章时不再白挂几小时）；上次挂机结算补上效率「7.1 场/分 · 4801₽/分」
- **挂机向（v1.7.0）**：「Welcome back」结算卡自动存档，面板显示「⏱ 上次挂机 19 min · 135 场 · +91,211₽ · ★Keldeo」；面板底部常驻「队 6/6 · 图鉴 721」，队伍不满 6 只时橙色提醒（挂机效率前提）
- **实战体验优化（v1.6.1）**：敌方中毒/睡眠等异常直接在面板标出（「敌 中毒 · 状态在掉血」）；下一只自动上场的被 Boss 克时提前提示「↓ 下一只 X 会被克，可先换顺序」；场上只剩 1-2 只时迷你胶囊变红显示「剩 N 只」；新一场刚开打不再把上一场 DPS 当本场（显示「刚开打 · —」）
- **真机实战适配（v1.6.0）**：真实页面上 #enemy-slot 里没有 Boss 名字，改为从敌方小图路径取图鉴编号（assets/pokemon/art/…/647.gif），中英界面都准；内置 721 条英文名别名，英文日志 "X used Y" 也能对上中文名；未收录名单过滤「睡眠/中毒」等状态词；迷你胶囊直接显示「≈62s 打完」；完整面板 15 秒没碰自动收回不挡屏；新增一句「☛ 换 烈空坐（×2）会快些」的换人建议
- **稳定性修复（v1.5.4）**：Boss 识别结果缓存 2 分钟（开队伍弹窗时敌方区域被遮挡也不会丢）；手指刚按下面板 1.2 秒内不重写 innerHTML（避免刷新吞点击）；未收录列表最多列 5 个；敌方血条打空显示「已击倒」
- **数据自检升级（v1.5.3）**：面板底部显示「图鉴 721 · v1.2 · 12/27」；认不出 Boss 时把名字记到 `pcUnknownBoss`，底部显示可点的「未收录 N 种 ◎」，点开列出具体名字（反馈给我就能补数据）；名字匹配加全角/半角与间隔点（· ・）规范化，修掉「多边兽2型 / 多边兽２型」对不上的问题
- **预计击杀时间 + 招式拆分（v1.5.2）**：dps 脚本读敌方 `.hp > div` 宽度发布 `enemyPct`，面板按「已造成伤害 ÷ 已打掉比例」估出整条血，再除以当前 DPS 显示「敌血 60% · 500/s · ≈15 秒打完」；每行右侧加 ▸ 箭头，点开显示该只每招伤害与占比（数据来自 levelRecords，按伤害降序）
- **血线总览 + 数据自检（v1.5.1）**：读 `#team-rail .tr-row .tr-hp i` 的宽度百分比，完整面板顶部显示 6 只小血条（名字+血量，倒下的标「倒」），迷你胶囊也显示 6 段迷你血条；面板底部显示「图鉴 721 · 数据 v1.1」，敌方有内容但名字不在图鉴里时提示「认不出 Boss，需更新数据」
- **克制助手四项升级（v1.5.0）**：①Boss 属性自动识别（读 `#enemy-slot`/战斗日志名字 + 721 条图鉴，自动预选属性，可切「自动/手动」）；②反向危险标记（会被 Boss 克制 ×>1 的行前加 ⚠）；③通关用时对比（本场/上场/近 10 场平均）；④常驻迷你胶囊（队伍弹窗外自动缩成小条，点一下展开）。图鉴数据从 416 条补全到 721 条（1-6 世代全）
- **归属补强（v1.4.8）**：战斗日志里的名字先归一化（去「Lv100/野生的/空格」并按队伍名单最长匹配），减少伤害归不上；面板底部新增「未归属（持续伤害/反击）」一行，把对不上的伤害明示出来
- **秒伤口径修正 + 同名去重（v1.4.7）**：秒伤改为「本场总伤害 ÷ 本关已用时长」，与顶部 DPS 面板同口径（各行相加≈本关 DPS）；同种宝可梦按名字合并成一行并标「×N只」（游戏战斗日志只给名字，同名个体无法区分）
- **克制助手显示秒伤（v1.4.6）**：dps 脚本记录每只宝可梦的出手时间窗并按 `伤害/窗口` 算秒伤，面板每行右侧多一列青色秒伤数字，新增「按秒伤」排序；「按输出/按秒伤」不选 Boss 属性也能直接看
- **输出不再跨场叠加（v1.4.5）**：`__pcOutput` 增加 `live` 标记；战斗中用本场数据、非战斗用上一场最终数据，两者不再混合；战斗停顿超 25 秒自动结算并清零本场记录，面板右上角标注「本场输出/上场输出」
- **克制助手收起/展开按钮（v1.4.4）**：标题栏右侧改成 24px 高、52px 宽的实心底色按钮，抬手（pointerup）立即响应不等 click；点该按钮不再触发拖动；拖动加 6px 阈值，微动不会再吃掉点击
- **克制助手拖动修复（v1.4.3）**：面板加 `touch-action:none` 并用 pointer capture + rAF 节流，拖动不再被页面滚动抢走手指（原来一拖就停），拖动过程暂停重渲染，松手才落位保存
- **克制助手看输出（v1.4.2）**：面板顶部加「按克制 / 按输出」切换；每行右侧显示该宝可梦的输出数字（战斗中是本场实时累计，战斗外显示上一场），按输出排序时输出最高的排第一
- **本场输出排名（v1.4.1）**：一场打完（过关/清场）自动在屏幕上方弹「本场输出排名」，按每只宝可梦的累计伤害从高到低排前 6，带占比，输出最高的金色标出，12 秒后自动消失或点一下关闭
- **克制助手（v1.4）**：队伍选择弹窗左下角出现小面板。先点选 Boss 属性（最多 2 个），面板按内置属性表（从游戏 bundle 提取的 TYPE_CHART + 416 只图鉴属性）把箱子里的宝可梦按克制倍率排序，第一名标「最快」；点任意名字会把游戏搜索框填成该宝可梦的中文名，只筛出它，你自己点一下上阵；面板可拖标题栏移动，位置会记住。只读存档 + 填搜索框，不点选、不改数据
- **存档守卫（v1.3.1）**：除清档/旧档覆盖外，App 每 30 秒采样 `adv.chapter`，发现章节在页面内被退回去（如第 6 章打着打着变第 1 章）立刻弹窗询问是否用壳内备份恢复
- **存档守卫（v1.3）**：在最前面注入 localStorage 钩子，游戏云同步要**删档**（`removeItem`）或用**更旧的档覆盖**（`setItem`，章节更靠前）时，先把原档存进 `pcShellBak`（只留章节最高的 6 份）；启动后比对当前章节与备份，备份更靠后就弹窗「用备份恢复 / 先不用」；摇一摇菜单也有「用壳内备份恢复（存档守卫）」
- **掉线重连保护**：每 3 分钟自动存一份 localStorage 快照（和上一份相同就跳过，不占位），刷新页面 / 错误页重试 / 网页进程被系统回收前都会先自动备份；页面加载后比对「第 N 章」，发现章节比之前更早会提示「摇一摇 → 恢复存档快照」捞回进度
- **最近 10 关对比**：面板底部新增历史战绩区，每过一关自动存一条（时间、本关合计、峰值 DPS、输出第一的宝可梦），并与上一关显示 ▲/▼ 差值；最多保留 10 条，存在本地（键 `pcDpsHistory`），重开 App 也在
- **v1.2 招式统计修复**：直接接管 `#battle-log` 的 innerHTML 写入（原来靠 MutationObserver 会被连击合并、漏掉中间几句日志）；飘字先排队 240ms 等日志写下「谁使出了什么」再归属伤害，伤害不再因为日志没跟上而丢掉；同一只宝可梦换招式后会各自成条；兼容带加粗/不带加粗、中文/法语两种日志模板；敌人（野生/对手的）日志明确排除；不再因为 20 秒没输出就清空本关明细；面板底部新增「出招 N 次」和「未归属伤害」提示
- **沉浸模式**：默认隐藏顶部状态栏（时间/电量那行），真正全屏玩；摇一摇菜单里可随时切换显示/隐藏
- 支持横竖屏
- 自带 **未签名 IPA 构建流水线**（GitHub Actions + 本地脚本），方便自己自签

---

## 一、三条路，按你的情况选

| 你的情况 | 推荐做法 |
|---|---|
| **想自己自签**，但没有 Mac | 用 **GitHub Actions** 在线编译出未签名 IPA（免费），再导入自签工具 → 看 **第二节 · 路线 A** |
| **想自己自签**，有 Mac（或朋友的 Mac） | 用一行脚本生成未签名 IPA → 看 **第二节 · 路线 B** |
| 有 Mac，且不介意 7 天重新 Run 一次 | 直接用 Xcode 装到手机，最省事 → 看 **第三节** |

自签工具（任选你顺手的）：爱思助手（工具箱 → IPA 签名）、Sideloadly、AltStore / SideStore、轻松签 / ESign、TrollStore（仅特定 iOS 版本支持，装了不过期）等。它们都只需要一个 **未签名 IPA** + 你自己的 Apple ID。

---

## 二、自己自签：先拿到未签名 IPA

### 路线 A：GitHub Actions 在线编译（不需要 Mac，免费）

> 原理：把工程推到你的 GitHub 仓库，GitHub 提供免费 macOS 构建机，自动跑 `xcodebuild`（不签名）并打包出 `PokeCatch-unsigned.ipa`，在 Actions 页面下载即可。仓库里已经写好了流水线 `.github/workflows/build-unsigned-ipa.yml`。

1. **注册/登录 GitHub**（github.com），点右上角 **+ → New repository**，仓库名随便，比如 `pokecatch-ios`，选 **Public**（公开仓库的 macOS 构建完全免费），点 Create repository。
2. **把工程传到仓库**（两种方式任选其一）：
   - **命令行（推荐，最稳）**：在解压后的 `PokeCatch-iOS` 文件夹里打开终端，依次执行（把 `<你的用户名>` 换成你的 GitHub 用户名）：
     ```bash
     git init -b main
     git add .
     git commit -m "init"
     git remote add origin https://github.com/<你的用户名>/pokecatch-ios.git
     git push -u origin main
     ```
     推送时会要求登录 GitHub（浏览器授权或 Personal Access Token）。
   - **网页上传**：在新建的空仓库页面点 **uploading an existing file**，把解压后的文件夹里**所有内容**（含隐藏文件夹 `.github`、`PokeCatch.xcodeproj`、`PokeCatch`、`scripts`）一起拖进去，点 **Commit changes**。
     - Mac 访达里按 `⌘ + Shift + .` 可以显示 `.github` 这类隐藏文件夹；Windows 资源管理器里打开「显示隐藏的项目」。
     - 如果网页上传没带上 `.github` 目录，也可以进仓库的 **Actions → New workflow → set up a workflow yourself**，把本工程 `.github/workflows/build-unsigned-ipa.yml` 的全文粘贴进去，改名 `build-unsigned-ipa.yml` 后提交。
3. 打开仓库顶部的 **Actions** 标签 → 等几秒会出现 **Build unsigned IPA**（没自动跑就点进去点 **Run workflow**）→ 等 3~5 分钟变成绿色 ✅。
4. 点进这次运行记录 → 页面底部 **Artifacts** → 下载 **PokeCatch-unsigned-ipa**（下载下来是个 zip）→ 解压出里面的 **`PokeCatch-unsigned.ipa`**。
5. 用你的自签工具导入这个 IPA，用你的 Apple ID 签名安装到手机。

**费用与额度**：公开仓库用 macOS 构建机免费；私有仓库每月有 2000 分钟免费额度（macOS 按 10 倍折算，约 200 分钟），一次构建 3~5 分钟，完全够用。

**如果 Actions 里是红色 ❌**：点进失败的步骤，把报错日志复制或截图发我，我来改工程。

### 路线 B：有 Mac，本地一行命令生成

前提：Mac 上装了 Xcode（App Store 免费下载，只需安装，**不用登录 Apple ID**）。

在解压后的 `PokeCatch-iOS` 文件夹里打开「终端」执行：

```bash
bash scripts/build-unsigned-ipa.sh
```

等 1~2 分钟，文件夹里会出现 **`PokeCatch-unsigned.ipa`**，拿去自签即可。

（脚本本质：`xcodebuild -configuration Release -sdk iphoneos CODE_SIGNING_ALLOWED=NO ... build`，再把 `PokeCatch.app` 放进 `Payload/` 压缩成 IPA。）

### 拿到 IPA 之后

- 用自签工具（爱思助手 / Sideloadly / AltStore / 轻松签 等）选「IPA 签名 / 自签」，导入 `PokeCatch-unsigned.ipa`，填你自己的 Apple ID，签完安装到手机。
- 首次安装后，如果手机提示「不受信任的开发者」：**设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID**。
- 免费 Apple ID 签的 App **7 天过期**，到期前在自签工具里重新签名安装一次即可（覆盖安装，存档保留，**别手动删除 App**）。
- 自签工具一般支持改显示名 / Bundle ID，按它默认即可，不需要改。

---

## 三、用 Xcode 直接装到手机（有 Mac 时，最省事）

| 项目 | 要求 |
|---|---|
| 电脑 | 一台 **Mac**（macOS 13 或更新），安装 **Xcode 14 或更新**（建议 15+） |
| 手机 | iPhone，iOS 15 及以上 |
| 数据线 | 连接 iPhone 和 Mac（首次必须用线） |
| 账号 | 普通 Apple ID 即可（免费「个人团队」签名，7 天有效） |

1. 解压后**双击 `PokeCatch.xcodeproj`** 打开工程。
2. **配置签名**：左侧点蓝色工程图标 **PokeCatch** → TARGETS **PokeCatch** → **Signing & Capabilities** → 勾选 **Automatically manage signing** → **Team** 选你的 Apple ID（列表为空就点 `Add an Account…` 登录）→ **Bundle Identifier** 建议改成 `com.你的名字.pokecatch`（默认 `com.example.pokecatch` 若提示重名就换一个）。
3. **连接 iPhone**：数据线连 Mac，手机点 **信任**；**设置 → 通用 → VPN 与设备管理** 里信任你的开发者证书；iOS 16+ 还要在 **设置 → 隐私与安全性 → 开发者模式** 打开并重启。
4. Xcode 顶部选你的 iPhone → 点 **▶ Run**（⌘R），装完桌面出现 **Poke'Catch** 图标。
5. 免费签名 7 天过期后，连 Mac 重新 **▶ Run** 一次覆盖安装即可续期；**不要手动删除 App**（会清掉 App 内的本地存档）。

---

## 四、存档说明

- 游戏不登录也能玩，进度自动保存在 App 自己的 `WKWebsiteDataStore`（localStorage）里。
- 这个 App、Safari、主屏幕网页图标（PWA）的存档**互相独立**，不会自动互通；只有登录游戏账号走在线存档才能跨端。
- 不登录时不可用的功能：在线存档（跨设备）、好友、交换、团体战、异色团体战、每周首领、黑市、排行榜。
- 删除 App、或在自签工具里「卸载后重装」若选择了清除数据，会丢失本地存档；覆盖安装（同 Bundle ID）不会。
- **存档快照**：摇一摇 →「保存存档快照」会把当时页面 localStorage 里的存档完整备份到 App 内（最多 10 条，超出删最旧的）；摇一摇 →「恢复存档快照」可回档，恢复前会自动把当前进度再备份一条。注意：已登录时会和云存档同步，回档后如果云存档又自动同步上去，以服务器为准，本地快照主要用来救「本地误操作/没同步上去」的进度。

## 五、常见问题

| 现象 | 处理 |
|---|---|
| GitHub Actions 报错 ❌ | 点进失败步骤看日志，发我修 |
| 自签后提示「不受信任的开发者」 | 设置 → 通用 → VPN 与设备管理 → 信任你的 Apple ID |
| 7 天后打不开 | 免费签名到期，用自签工具重新签名安装（覆盖安装，存档还在） |
| App 打开后白屏 / 无法连接 | 检查网络，点页面上的「重试」；或摇一摇手机 →「刷新页面」 |
| 想给存档留个后悔药 | 摇一摇手机 →「保存存档快照」；要回档就摇一摇 →「恢复存档快照」 |
| 桌面找不到图标 | 从主屏幕左滑到「App 资源库」搜 Poke'Catch |
| Xcode 报 `Signing ... requires a development team` | 见第三节第 2 步，选 Team |
| Xcode 报 `Failed to register bundle identifier` | Bundle Identifier 重名，改成 `com.你的名字.pokecatch` |
| Xcode 报 `Developer Mode disabled` | 设置 → 隐私与安全性 → 开发者模式 → 打开并重启 |

## 六、想改点什么

| 需求 | 改哪里 |
|---|---|
| 换入口网址 | `PokeCatch/WebViewController.swift` 里的 `homeURL` |
| 允许 App 内直接打开的域名 | 同文件 `inAppHostSuffixes` 数组（后缀匹配；已含 Discord / Supabase 登录所需域名） |
| 桌面显示的名字 | `PokeCatch/Info.plist` 的 `CFBundleDisplayName` |
| App 图标 | 替换 `Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`（1024×1024，不能带透明通道） |
| 最低系统版本 | 工程里 `IPHONEOS_DEPLOYMENT_TARGET`（当前 15.0，改为两处） |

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
│   ├── SceneDelegate.swift                    # 创建窗口，挂载 WebViewController
│   ├── WebViewController.swift                # 核心：WKWebView、导航策略、弹窗、错误页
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
- 登录按钮走的是网页自带的 Google / Discord OAuth。Discord 允许在 WKWebView 内登录（相关域名已加入 App 内白名单）；Google 的 OAuth 政策禁止 WKWebView 内登录，点 Google 登录会转到应用内 Safari，登录态进不了 App 本体。不登录的本地存档玩法不受影响。