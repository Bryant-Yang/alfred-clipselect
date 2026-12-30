# ClipSelect for Alfred

为 Alfred 剪贴板历史打造的原位多选、跨类型批量粘贴、可撤销删除与 `:` 命令面板工作流（原生 Swift Universal Binary）。

[English](README.md) · [简体中文](README.zh-CN.md) · [下载发布包](https://github.com/Bryant-Yang/alfred-clipselect/releases)

![ClipSelect 效果预览](assets/preview.png)

## 特性

- **原位多选**：按 `空格`（或 `⌘↵`）就地勾选并显示序号角标，列表不跳动。
- **跨类型顺序粘贴**：按 `↵` 按勾选顺序批量粘贴文字、图片（兼容微信/Finder 等复制的图片文件）与文件；按 `⇧↵` 将文件转为纯文本路径粘贴。
- **清晰类型区分**：保留图片缩略图与 macOS 原生文件图标，辅以紫/橙类型角标、蓝/青纯色底卡与已选构成摘要（如 `2图 1文`）。
- **删除、清空与 `⌘Z` 撤销**：单条或批量删除（`⌘⌫` / `⌃↵`），`:清空` 二次确认，当前会话内支持多级 `⌘Z` 无损撤销，关闭窗口后自动彻底清理临时备份。
- **命令面板与双语界面**：输入 `:` 快速筛选（`:文字` / `:图片` / `:文件`）、撤销或清空；界面随系统自动切换简体中文 / English，也可在工作流配置中手动指定。

## 安装

1. 前往 [Releases](https://github.com/Bryant-Yang/alfred-clipselect/releases) 下载 **`ClipSelect.alfredworkflow`**，双击导入 Alfred。
2. 输入关键词 `clip` 唤起，或在工作流编辑器中绑定自定义快捷键（如 `⌃⌥V`）。

> **首次运行提示**：发布包二进制未做 Apple 公证，如遇 macOS 拦截请在「系统设置 → 隐私与安全性」放行，或直接从源码本地编译：
> ```bash
> git clone https://github.com/Bryant-Yang/alfred-clipselect.git
> cd alfred-clipselect
> ./scripts/build.sh --package && open dist/ClipSelect.alfredworkflow
> ```
> 已安装用户可使用 `./scripts/build.sh --install` 原位更新（自动保留已绑定的快捷键）。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `clip` 或自定义热键 | 打开 ClipSelect |
| `空格` / `⌘↵` | 勾选或取消勾选 |
| `↵` | 粘贴当前项，或按顺序批量粘贴已选项 |
| `⇧↵` | 将文件按纯文本路径粘贴（支持混合多选） |
| `⌘⌫` / `⌃↵` / `fn+⌫` | 删除当前项或批量删除已选项 |
| `⌘Z` | 撤销上次删除或清空（当前会话内） |
| `:` / `：` | 打开命令面板（`:文字` / `:图片` / `:文件` / `:清空` / `:撤销`） |
| `⌘Y` / `⌥↵` | Quick Look 预览 / 仅复制原图片或原文件 |

## 环境与隐私

- **要求**：macOS 13.0+（Apple Silicon & Intel 通用二进制）、Alfred 5/6 Powerpack、已开启 Clipboard History，并授予 Alfred 辅助功能权限。
- **纯本地零联网**：无任何网络请求与遥测；通过 `libsqlite3` 参数化事务操作本地 `clipboard.alfdb`，临时撤销数据与缩略图缓存会在关闭窗口或清空历史时自动清除。
- **可选按键助手**：`space-select` 仅在窗口打开期间运行，关闭即退出；也可在 **Configure Workflow…** 中关闭，原生快捷键（`⌘↵` / `⌃↵` / `⇧↵` / `:`）仍完整可用。

## 协议

[MIT](LICENSE)
