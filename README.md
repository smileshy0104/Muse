<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="96" alt="Muse 应用图标">
</p>

<h1 align="center">Muse</h1>

<p align="center">
  把 B 站演唱会和音乐合集拆成歌单，也能离线听自己的本地音乐。
</p>

<p align="center">
  <a href="#下载安装"><strong>下载 Muse</strong></a> ·
  <a href="https://smileshy0104.github.io/Muse/">在线试听</a> ·
  <a href="#导入音乐">快速上手</a> ·
  <a href="#常见问题">常见问题</a> ·
  <a href="#从源码运行">从源码运行</a>
</p>

<p align="center">
  <a href="https://smileshy0104.github.io/Muse/">
    <img src="Site/assets/player.png" width="650" alt="Muse 沉浸式播放界面，正在播放林屿的《暮色列车》">
  </a>
</p>

## 下载安装

[v1.0.0-rc.4 发布说明与 SHA-256 校验文件](https://github.com/smileshy0104/Muse/releases/tag/v1.0.0-rc.4) · 本版修复了 Mac 隐藏窗口后自动切歌停在 0:00 或静音的问题。

| 平台 | 下载 | 安装方式 |
| --- | --- | --- |
| macOS 14+ · Apple 芯片 | [下载 DMG][mac] | 打开镜像，将 `Muse.app` 拖入「应用程序」 |
| Windows 10 / 11 · x64 预览版 | [安装版][setup] · [免安装版][portable] | 运行 Setup 安装，或直接打开 Portable |
| iPhone · iOS 17+ | [从源码运行](#mac-与-iphone) | 在 Mac 上使用 Xcode 构建，真机体验待验证 |

[mac]: https://github.com/smileshy0104/Muse/releases/download/v1.0.0-rc.4/Muse-1.0.0-rc.4-macOS-arm64.dmg
[setup]: https://github.com/smileshy0104/Muse/releases/download/v1.0.0-rc.4/Muse-1.0.0-rc.4-Windows-x64-Setup.exe
[portable]: https://github.com/smileshy0104/Muse/releases/download/v1.0.0-rc.4/Muse-1.0.0-rc.4-Windows-x64-Portable.exe

**升级前**请先[导出资料库](#备份与恢复)，单独保存原音频，再退出旧版。Mac 上按 `⌘Q` 可完全退出。

Mac 版使用临时签名，尚未公证。Windows 预览版尚未签名，安装、升级、媒体键和播放待实机验证。

## 主要功能

- **[演唱会分曲](#听-b-站音乐)** · 按时间戳把长视频拆成单曲。Mac 还可读取视频简介里的曲目目录，或选择指定分 P。
- **[本地音乐](#听本地音乐)** · 批量添加音频，按歌名或歌手搜索。Mac 还支持按专辑搜索、恢复上次的播放队列和进度。
- **[后台播放](#播放与省流)** · 听 B 站音乐时优先加载音轨。隐藏窗口后，可用 Mac 刘海播放器或 Windows 系统托盘切歌。
- **[同步歌词](#同步歌词)** · 批量匹配 LRC 文件，逐行高亮，点歌词跳转。B 站曲目还可读取当前分 P 的字幕。

## 导入音乐

### 听 B 站音乐

1. Mac 点右上角「＋ → B 站链接」，Windows 点「导入音乐 → B 站链接」。
2. 粘贴视频链接或 BV 号。要手动分曲，先填入下方的曲目目录，再点「预览」或「预览曲目」。
3. 核对歌名、歌手和起点，勾选想保留的曲目并确认导入。打开新歌单，点歌名播放。

**试着把一场演唱会拆成三首歌。** 把每首歌的起点和歌名按时间顺序写入 Mac 的「手动目录」或 Windows 的「曲目时间戳」。请按实际视频调整时间和歌名。

```text
00:00 暮色列车 - 林屿
04:06 松林深处 - 弥山
07:44 微醺星期五 - 橘子电台
```

点击《松林深处》，Muse 会从原视频的 **04:06** 开始播放，单曲进度从 **0:00** 计时。开启连播后，视频播到 **07:44** 会自动切到《微醺星期五》。

Mac 可用「填入示例目录 → 时间戳」试填。Windows 按时间分曲时，请使用 BV 号或带 BV 号的完整链接。

<details>
<summary>Mac 如何自动分曲、保留整段视频或调整分 P 顺序？</summary>

- **自动分曲**。对从头播放的单段视频，开启「联网读取标题、封面和目录」和「按简介时间戳分曲」。简介至少要有两个递增的起点，第一个位于前 30 秒内，所有起点都在视频时长内。手动目录优先。
- **保留整段**。清空手动目录，关闭「按简介时间戳分曲」。关闭联网预览时，Muse 只解析粘贴的内容。短链接无法展开时，请改用带 BV 号的完整网址。
- **选择分 P**。分 P 是同一视频下的独立片段。普通链接默认勾选尚未入库的分 P。链接带有 `?p=2&t=15` 时，默认只选第 2 P，从第 15 秒开始。
- **调整顺序**。在「手动目录」中按想听的顺序填写分 P。每个分 P 从头播放，覆盖链接里的起点。分 P 和时间戳需分批导入。

```text
P1 暮色列车 - 林屿
P3 松林深处 - 弥山
P2 微醺星期五 - 橘子电台
```

</details>

### 听本地音乐

准备好电脑上的 MP3、M4A、WAV 等音频文件。可以使用自己的录音，或从音乐人提供的下载页保存有权使用的歌曲。一次可以选择多首。

| 平台 | 导入入口 | 文件保存在何处 |
| --- | --- | --- |
| Mac | 「＋ → 复制本地音频到资料库」 | Muse 保存副本，并尝试读取歌名、歌手、专辑和封面 |
| Windows | 「导入音乐 → 本地文件 → 选择本地音频」 | Muse 按原路径播放，移动原文件后需重新导入 |

## 播放与省流

B 站曲目需要联网。Mac 按 `⌘,` 打开设置，选择「B 站」。Windows 打开「关于与设置 → 播放与资料库」。切歌或重新加载后，新设置生效。

| 使用场景 | 播放设置 | 播放行为 |
| --- | --- | --- |
| 日常听歌 | **优先纯音频**（默认） | 先加载音轨，开播前获取失败时自动切换到视频 |
| 节省流量 | **仅纯音频** ＋ **省流音质** | 请求最低可用码率的音频，音轨不可用时提示重试 |
| 看 MV 或演唱会 | **官方视频** | 加载 B 站内嵌播放器 |

<details>
<summary>关闭主窗口后，如何切歌或回到播放器？</summary>

- **Mac** 点红色关闭按钮或按 `⌘W` 隐藏窗口。点菜单栏音符或 Dock 图标返回。
- **带刘海的 Mac** 将鼠标停在刘海中央，展开后可切歌、暂停、调节音量和拖动进度。点封面或歌名返回主窗口。
- **Windows** 右键点系统托盘中的 Muse 图标，可暂停、切歌、显示窗口或退出应用。

</details>

## 同步歌词

Muse 优先显示本地歌词。缺少本地歌词时，打开 B 站歌词面板会查询当前分 P 的独立字幕。部分字幕需要登录，按提示在 B 站官方页面登录后重试。在线字幕仅保存在内存中，退出应用后清除登录状态。

| 操作 | Mac | Windows |
| --- | --- | --- |
| 查看 B 站字幕 | 点底部播放条的引号气泡 | 点播放条封面展开播放器 |
| 查看本地歌词 | 点播放条的封面或歌名，再点顶部引号气泡 | 点播放条封面展开播放器 |
| 导入单首歌词 | 歌曲旁「… → 歌曲信息」 | 歌曲菜单 →「导入 LRC 歌词」 |
| 批量匹配 | 「＋ → 批量匹配 LRC 歌词」 | 「关于与设置 → 批量匹配 LRC 歌词」 |

<details>
<summary>如何命名和编写 LRC 文件？</summary>

批量匹配时优先读取 `[ti:]` 和 `[ar:]` 标签。也可将文件命名为 `歌名.lrc`、`歌手 - 歌名.lrc` 或 `歌名 - 歌手.lrc`。已有歌词或匹配结果不唯一的歌曲会跳过，可单独指定文件。

```text
[ti:暮色列车]
[ar:林屿]
[00:01.50]列车穿过清晨
[00:05.25][00:14.30]远处的灯慢慢亮起
[00:09.00]湖面落下一片云
```

建议使用 UTF-8 编码。单个文件上限为 512 KB，最多 5000 个时间标记。同一时间的原文和译文合并显示。播放时点击歌词行即可跳转。

</details>

## 备份与恢复

**换电脑时，请同时带上 JSON 备份和原音频文件。** JSON 保存歌单、曲目信息、收藏、本地歌词、B 站链接和分曲起点。音频文件、播放历史和在线字幕不随备份迁移。备份为明文，请只分享给可信设备。

| 平台 | 导出 | 恢复 |
| --- | --- | --- |
| Mac / iPhone | 「＋ → 备份与迁移 → 导出资料库备份」 | 在「备份与迁移」中选择备份，预览后点「确认合并」 |
| Windows | 「关于与设置 → 播放与资料库 → 导出资料库」 | 同一页面点「导入 Muse 备份」，当前仅导入 B 站曲目 |

**Mac 误删歌曲后**，请在下一次编辑、收藏或导入前打开「＋ → 备份与迁移 → 预览上一版资料库」。自动备份只保留上一版清单。恢复后若显示「待关联音频」，打开「歌曲信息 → 关联本地音频」并选择原文件。

<details>
<summary>Mac 和 iPhone 如何合并备份、处理重复项？</summary>

- 只导出一个歌单时，选择歌单的「… → 导出歌单」。备份上限为 128 MB、10000 首，关闭「包含封面」可减小文件。
- 导入时按歌单和歌曲 ID 合并，默认保留本机修改。选用文件信息会覆盖匹配项的名称、收藏、封面和歌词，包括清空已有值。相同 ID 但音源或归属不同的歌曲会跳过。
- 同一歌单里已存在的视频位置会跳过。不同设备独立导入的同名歌单或本地音频各自保留。
- 新版封面单独保存在 Artwork 目录。迁移或回退版本前请通过应用导出备份，直接复制内部的 `library-v1.json` 会遗漏封面和音频。
- 主清单损坏时，应用暂停写入。若上一版可读，预览后点「确认恢复上一版」，Muse 会另存损坏文件。

</details>

## 常见问题

<details>
<summary>可以离线听 B 站曲目吗？</summary>

Muse 保存视频链接和曲目起点，播放时从 B 站加载音频或视频。需要离线听歌时，请[导入本地音频](#听本地音乐)。

</details>

<details>
<summary>如何把本地歌曲排到下一首，或在重启后续播？</summary>

在 Mac 上点歌曲旁的「… → 下一首播放」。点播放条的列表按钮可查看队列。启用本地续播后，重启 Muse 时点播放即可从上次的位置继续。

</details>

<details>
<summary>为什么 Mac 播完一首就停了？</summary>

在「设置 → B 站」同时打开「加载后尝试自动播放」和「曲目结束后自动连播」。查看视频队列里是否还有下一首。Mac 的本地音乐和 B 站曲目分别排队，顺序播放到队尾会停止。

</details>

<details>
<summary>为什么 B 站歌曲一直停在 0:00？</summary>

先检查网络。使用「仅纯音频」时，如果该分 P 缺少兼容音轨，可改成「优先纯音频」并重新加载。Mac 可在视频队列点「重新加载当前视频」，或从歌曲菜单打开原视频检查播放权限。

</details>

<details>
<summary>为什么视频画面有歌词，歌词面板却是空的？</summary>

Muse 只能读取独立字幕。直接压在画面上的文字无法提取，有些独立字幕也只包含对白。可[导入带时间戳的 LRC 文件](#同步歌词)，或复用资料库里同歌名、同歌手的歌词。

</details>

<details>
<summary>删除歌曲会影响原文件吗？</summary>

点歌曲旁的「… → 从资料库删除」，核对歌名后点「删除歌曲」。Muse 会保留原始音频文件，清理对应的收藏、最近播放和队列记录。Mac 和 iPhone 还会清理应用内不再使用的音频副本。

</details>

[Mac 使用指南](Docs/QuickStart.txt) · [Windows 客户端说明](Windows/README.md) · [隐私与联网说明](Docs/Privacy.txt)

如需[反馈问题](https://github.com/smileshy0104/Muse/issues)，请提供系统版本、Muse 版本、复现步骤和实际结果。请勿附上个人资料库备份。

## 从源码运行

**源码版新增功能**

- **批量导入**。Mac 和 Windows 可以把音频或文件夹拖进窗口。Mac 和 iPhone 也可点「＋ → 导入文件夹」，Windows 可点「导入音乐 → 本地文件 → 选择文件夹」。Muse 会扫描子文件夹并跳过重复文件。扫描时可取消，部分文件失败时可点「重试失败项」。
- **睡眠定时**。Mac 和 iPhone 点工具栏的月亮，Windows 打开「关于与设置 → 睡眠定时」。可选 15、30、60 分钟或本曲结束后停止。
- **Windows 资料库恢复**。误删歌曲后，在下一次编辑前点「关于与设置 → 恢复上一版资料库」。移动音频后，重新扫描新文件夹，在扫描结果中勾选匹配的歌曲并点「更新所选路径」。旧版导入的歌曲仅按文件路径识别。

### Mac 与 iPhone

在 Mac 上安装 Xcode 命令行工具后，从仓库根目录运行以下命令。若 Muse 已在运行，先按 `⌘Q` 退出。

```bash
bash Scripts/build-mac.sh
open .build/Muse.app
```

命令行构建与预发布 DMG 共用 `local.muse.personal.dev` 沙盒。Xcode 默认构建使用独立资料库。

使用 Xcode 15 及以上版本打开 [Muse.xcodeproj](Muse.xcodeproj)，选择 `Muse` 方案和 My Mac 或 iPhone 模拟器，按 `⌘R`。真机运行需在 Signing & Capabilities 中选择 Team，按需修改 [Muse.xcconfig](Muse.xcconfig) 中的 `PRODUCT_BUNDLE_IDENTIFIER`。

### Windows

在 Windows 上安装 Node.js 20 及以上版本，从仓库根目录打开 PowerShell。

```powershell
cd Windows
npm ci
npm start
```

在 `Windows` 目录执行 `npm run dist`，可在 `Windows/dist` 生成 x64 安装包和免安装包。

<details>
<summary>项目结构</summary>

| 位置 | 内容 |
| --- | --- |
| [App](App/) | SwiftUI 界面、资料库、系统媒体控制和刘海播放器 |
| [Sources/MuseCore](Sources/MuseCore/) | 导入解析、队列、备份合并、歌词与字幕 |
| [App/BiliAudio.js](App/BiliAudio.js) | Apple 和 Windows 共用的音轨选择、分段缓冲与分曲控制 |
| [Windows](Windows/) | Electron 主进程、预加载脚本和运行逻辑。构建时合并[界面原型](Prototypes/Muse.html)与播放器脚本 |
| [Scripts](Scripts/) · [Tests](Tests/) | 独立检查、打包脚本和 XCTest |

</details>

<details>
<summary>自动检查与 Mac 打包</summary>

在 Mac 的仓库根目录执行 `bash Scripts/check.sh`，查看 `.build/muse-checks/summary.txt`。退出码 `0` 表示完整通过，`1` 表示检查失败，`2` 表示已执行项通过但有跳过项。

- 只有命令行工具时，脚本执行独立检查、核心冒烟测试和 Mac 源码类型检查。完整验证需要 Xcode 和 iOS 平台支持。可用 `swift test` 单独运行核心 XCTest。
- 自定义 Xcode 路径可运行 `DEVELOPER_DIR="/实际路径/Xcode.app/Contents/Developer" bash Scripts/check.sh`。
- 无音频输出设备时使用 `MUSE_NO_AUDIO_OUTPUT=1 bash Scripts/check.sh`。有图形界面和音频输出时，使用 `MUSE_RENDER_STAGE=1 bash Scripts/check.sh` 额外验证沉浸页渲染，截图保存在 `.build/muse-checks/`。
- 执行 `bash Scripts/package-mac.sh` 生成本机架构的临时签名 DMG 和 SHA-256 文件。脚本会挂载镜像并校验签名和说明文件，产物位于 `.build/releases/`。

</details>

<details>
<summary>手动验收</summary>

1. 关闭联网预览，使用[时间戳示例](#听-b-站音乐)，确认三首歌分别从 0、246、464 秒开始。倒序时间戳和重复分 P 应提示错误。
2. 分别在窗口可见和隐藏时，让一首 B 站歌曲自然结束，核对下一首的进度、音量和静音状态。再检查手动切歌、关闭连播和播放到队尾。
3. 导入本地音频，测试播放、暂停、系统媒体键和歌词跳转。重启后检查歌单、收藏、音频及续播位置。
4. 正式分发前还需验证 iPhone 真机后台与中断恢复、Windows 安装升级和媒体键、各平台分发签名及隐私与授权范围。

</details>
