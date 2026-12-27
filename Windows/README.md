# Muse Windows 客户端

Windows 端采用 Electron 外壳。prepare.cjs 在启动或打包前将 Prototypes/Muse.html、App/BiliAudio.js、Windows/library.js 和 Windows/windows-runtime.js 合并到 renderer/Muse.html。主进程通过 audio-import.cjs 扫描本地音频。

## 开发运行

需要 Windows 10 或更高版本、Node.js 20 或更高版本。

    cd Windows
    npm install
    npm start

在仓库根目录运行 `node --test Scripts/WindowsChecks.cjs` 可检查资料库恢复、备份合并、音频扫描和播放重试。

## 资料库与恢复

Muse 兼容旧版 localStorage 资料库。新写入的资料库、最近 3 版自动备份和续播记录保存在 Electron 用户数据目录下的 MuseLibrary 文件夹内。主清单损坏时，打开「关于与设置」可选择有效的自动备份恢复、导入外部备份或新建资料库。恢复时会单独保存损坏清单。

JSON 备份保留跨歌单的歌曲关联、收藏、歌词和可用的本地文件 SHA-256 摘要，音频和原路径需另行保管。迁移后点待关联歌曲，选择原文件。也可导入音乐文件夹，核对扫描结果后点「更新所选音频」。已记录文件摘要时优先按内容匹配。旧备份仅在歌名和候选文件均唯一时建议关联。同名冲突需手动确认原文件。检查更新时会访问 GitHub Releases，启动时自动检查默认关闭。

## 打包

    cd Windows
    npm run dist

安装包和免安装包会输出到 Windows/dist。

在左下角「关于与设置 → 播放与资料库」选择 B 站播放来源和音质，下一次加载生效。默认优先纯音频，开播前音轨不可用时会切换到官方视频。选择「仅纯音频」和「省流音质」可避免加载视频并使用最低可用码率。在同一页开启「本地音乐与 B 站混合连播」，重新选歌即可保留两种来源。纯音频支持分 P、分曲、进度拖动和连播。视频模式使用官方内嵌播放器。Windows 10 和 11 上的安装、媒体键和真实播放仍待实机验证。

在「关于与设置 → 批量匹配 LRC 歌词」选择文件，或在单曲菜单手动导入。点播放条的封面展开播放器。B 站曲目缺少本地歌词时会自动获取当前分 P 的独立字幕。需要登录时，在 B 站官方页面完成登录后关闭登录窗口，Muse 会重新获取。在线字幕仅在内存中显示，退出 Muse 后清除本次登录。B 站纯音频按分曲时间高亮，点行可跳转。资料库中同名同歌手的唯一版本可直接复用。
