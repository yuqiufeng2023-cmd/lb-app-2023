# 预置快捷指令（截图翻译）签名说明

iOS 15+ 只接受**签名过**的 `.shortcut`，未签名文件无论分享/文件/链接都会提示无效。

## 为什么 Codemagic 签名一直失败
`shortcuts sign --mode anyone` 要联系 Apple 服务器，要求这台 Mac **登录了 iCloud**。
Codemagic 的构建机没有 iCloud 账号，所以必然失败（旧脚本把真实报错吞进了
`shortcut-sign.log`，现已打印到构建日志）。

## 两条可落地路线（任选其一，一次设置长期有效）
1. **iCloud 分享链接（推荐，最简单）**：在 iPhone「快捷指令」里按手动步骤建好
   （截屏 → 本 App「自动翻译整屏截图」，截屏结果选为截图参数），长按该快捷指令
   → 分享 → 拷贝 iCloud 链接，把链接发给开发侧填入
   `LinguaBridge/ScreenshotTools.swift` 的 `ShortcutInstall.icloudShareURLString`。
   之后 App 里点「安装快捷指令」直达添加页，参数全部预置，只点添加。
2. **预签名文件**：在任意登录了 iCloud 的 Mac 上运行
   `shortcuts sign --mode anyone --input LinguaBridgeScreenshotTranslate.shortcut --output signed.shortcut`
   再 `base64 -i signed.shortcut -o signed-shortcut.b64` 放到本目录提交；
   构建脚本会自动解码嵌入 App（base64 是为了过仓库的 UTF-8 同步）。
