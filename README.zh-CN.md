# GitDot

[English](README.md) · [简体中文](README.zh-CN.md)

<img src="Resources/AppIcon.svg" alt="GitDot 应用图标" width="104">

**See what changed.**

GitDot 是一款轻量的 macOS 原生工具，在 Finder 的文件和文件夹上直接显示 Git 状态角标。它常驻菜单栏，以只读方式获取 Git 状态。使用时无需账号或网络连接，应用不收集遥测数据。

## 核心功能

- 在 Finder 中显示未修改、已修改、已暂存、未跟踪、冲突及忽略状态。文件夹角标汇总其内容的变更。
- 工作区或 Git 元数据变化时自动刷新角标。
- 可添加单个仓库，也可从选定的项目父目录发现仓库。支持嵌套仓库和 Git worktree。
- 支持暂停监控、选择要显示的角标以及登录时启动。

## 效果截图

![Finder 实拍：未跟踪、已暂存、已修改和未修改的文件，以及汇总内部变更的文件夹角标](Resources/Screenshots/finder-git-status.png)

![GitDot 实拍：状态检查显示仓库正在受监控，Finder 扩展已启用并收到角标请求](Resources/Screenshots/gitdot-checklist.png)

## 系统要求

- macOS 15 或更高版本。
- 系统 Git，路径为 `/usr/bin/git`。如不可用，可执行 `xcode-select --install` 安装 Apple 命令行开发工具。
- 显示角标需要启用 GitDot Finder 扩展。

## 安装与使用

1. 首发仅提供源码。请[从源码构建](#从源码构建) GitDot，生成 `GitDot.app`。
2. 将 `GitDot.app` 移到「应用程序」并启动。在「系统设置 → 通用 → 登录项与扩展 → Finder」中启用 **GitDot Finder**。
3. 从菜单栏打开 GitDot，在「仓库管理」中添加单个仓库或项目父目录。
4. 在 Finder 浏览受监控的仓库。可在「状态检查」中查看 Finder 扩展状态，在「通用」中设置要显示的角标。

如果角标未显示，可以检查其他已启用的 Finder 扩展是否也覆盖了这些文件夹。GitDot 能检测角标请求是否到达，macOS 未提供查询角标实际绘制结果的接口。

仓库设置和快照保存在本机。诊断日志可能包含本地文件路径，分享前请检查内容。

## 从源码构建

使用包含 macOS SDK 且支持 Swift 6 的 Xcode。打开 `GitDot.xcodeproj`，其中的 **GitDot** scheme 会构建主程序并嵌入 Finder 扩展。本地构建默认使用 ad hoc 签名，无需 Apple 开发者证书：

```sh
xcodebuild -project GitDot.xcodeproj -scheme GitDot -configuration Release \
  -destination 'platform=macOS' -derivedDataPath build/Xcode build
```

应用输出到 `build/Xcode/Build/Products/Release/GitDot.app`。打开后按上面的步骤启用 Finder 扩展。

若要公开分发安装包，请使用自己的 Developer ID Application 证书构建，验证主程序和内嵌扩展的签名，并[提交 Apple 公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。

## 许可证

见 [LICENSE](LICENSE)。
