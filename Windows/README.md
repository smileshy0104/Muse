# Muse Windows 客户端

Windows 端采用 Electron 外壳，界面复用 Prototypes/Muse.html，不影响现有 macOS 和 iPhone 目标。prepare.cjs 会在启动或打包前从原型目录复制最新界面。

## 开发运行

需要 Windows 10 或更高版本、Node.js 20 或更高版本。

    cd Windows
    npm install
    npm start

## 打包

    cd Windows
    npm run dist

安装包和免安装包会输出到 Windows/dist。

当前 Windows 外壳已经提供窗口生命周期、外部链接交给系统浏览器，以及原生音频文件选择和受限读取接口。现有原型中的示例数据仍属于演示数据，真实资料库、Windows 本地音频持久化、系统媒体键和 B 站内嵌播放需要继续把 MusicLibrary 的 Apple 实现迁移到 Windows 播放服务后接入。迁移会保持 library-v1.json 的备份格式，便于 Mac 与 Windows 之间通过 Muse 备份文件传递资料库。
