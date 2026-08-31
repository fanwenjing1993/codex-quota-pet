# Codex Quota Pet

一个轻量、原生的 macOS Codex 额度悬浮窗，同时显示 5 小时与每周额度。

![macOS](https://img.shields.io/badge/macOS-13%2B-000000?logo=apple)
![Swift](https://img.shields.io/badge/Swift-AppKit-F05138?logo=swift&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-blue)

## 功能

- 同时显示短周期（通常为 5 小时）和周额度的剩余百分比。
- 双环紧凑布局，显示各自的重置倒计时。
- 浅灰、低饱和悬浮窗，可拖动并自动记住位置。
- 菜单栏图标可显示气泡、刷新额度或退出应用。
- 每 15 分钟自动校验额度，并接收 Codex 的实时额度更新。
- 自动阻止重复实例，避免启动多个后台进程。
- 不读取、复制或保存登录令牌与聊天内容。

## 安装

1. 在 [Releases](../../releases) 下载最新的 `CodexQuotaPet-v1.4.0-macOS-arm64.zip`。
2. 解压后将 `CodexQuotaPet.app` 移到“应用程序”文件夹。
3. 首次运行时，在 Finder 中右键应用并选择“打开”。

当前 Release 为 Apple Silicon（M1 或更新芯片）版本，需要 macOS 13 或更高版本。

应用需要已安装以下任一官方桌面应用：

- `/Applications/ChatGPT.app`
- `/Applications/Codex.app`

## 使用

- 拖动气泡可改变位置，应用会自动保存。
- 点击气泡右上角的 `↻` 可立即刷新。
- 点击 `×` 只会隐藏气泡。
- 点击菜单栏中的爪印图标，可重新显示气泡、刷新或退出。

## 从源码构建

需要 Xcode Command Line Tools。克隆仓库后运行：

```bash
bash build.sh
```

构建产物位于 `dist/CodexQuotaPet.app`。脚本会使用本机 Swift 编译器，并进行本地 ad-hoc 签名。

## 隐私与实现

应用只会启动官方 Codex 可执行文件所提供的本地 `app-server`，调用只读的 `account/rateLimits/read` 方法。数据只在本机内存中用于界面展示，不会上传到第三方服务。

本项目不是 OpenAI 官方产品，也不修改 ChatGPT 或 Codex 的应用程序文件。Codex 接口在未来版本中可能发生变化。

## 许可证

[MIT](LICENSE)
