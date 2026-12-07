# dsh-float-balance

Windows 桌面悬浮余额挂件，作为 DSH（DeepSeek Harness）插件安装。装上之后桌面上有一颗头像小球，**不依赖 Harness 窗口**：OpenBot/Harness 关掉它照跑，Harness 启动时插件把它拉起来。

- 不点击时只有图标，图标上不显示任何文字
- 鼠标移上去（约 0.1 秒）弹出信息框：总余额 / 赠送 / 充值 / 24 小时消耗 / 7 天消耗 / 更新时间
- 信息框里有一条 24 小时**峰谷时段条**：琥珀色平价、砖红高峰，4px 亮绿竖线标出当前时刻，底下一行倒计时（"平价 · 18分后进入高峰"）
- 每轮对话结束（余额停动 45 秒）弹一枚渐变玻璃胶囊气泡：本次消耗 | 余额
- 拖动图标移动位置，滚轮或右下角手柄调大小（40–180px），右键菜单调气泡延迟、气泡样式、开机自启

数据只来自 DeepSeek 官方 `GET https://api.deepseek.com/user/balance`。

## 安装

从 [dshmarket.com](https://dshmarket.com) 搜索 `dsh-float-balance` 点安装，或者直接从源码装：

```sh
dsh plugin add https://github.com/Enoseboy/dsh-float-balance
```

装完重启 Harness，右下角出现小球。卸载插件时挂件进程一并关掉。

## 首次使用：填 API Key

没有 key 时图标上显示"需 key"。**右键图标 →「设置 API Key…」**，粘贴 `sk-...`，会先请求一次官方接口校验，通过后以 DPAPI 加密存到本机 `key.dat`（只有当前 Windows 账户能解开，文件夹被拷走等于没给 key）。

## 文件位置

插件首次启动会把程序复制到用户目录，配置和账本都在那里，升级插件不会丢：

| 路径 | 内容 |
|---|---|
| `%USERPROFILE%\.dsh\dsh-float-balance\widget\widget.ps1` | 挂件程序（插件升级时覆盖） |
| `...\widget\config.json` | 位置、大小、刷新间隔、节假日表、气泡延迟/样式 |
| `...\widget\key.dat` | DPAPI 加密的 API Key |
| `...\widget\history.json` | 余额快照，用于算 24 小时 / 7 天消耗 |
| `...\plugin.log` | 插件侧日志（启动、重启、退出原因） |

`config.json` 里的 `holidays` 默认空：DeepSeek 高峰是 UTC 01:00–04:00、06:00–10:00 的工作日（北京时间 09:00–12:00、14:00–18:00），中国法定假日全天按平价算，要精确就按 `"2026-01-01"` 格式填进去。

## 限制

- **只在 Windows 上工作**。其他平台插件加载后写一行日志就退出，不影响 Harness 启动。
- 需要 Windows PowerShell 5.1 和 .NET Framework 4.6+（Win10/11 自带）。
- 同一份用户目录只跑一个实例：同一个 `widget.ps1` 文件夹再启动一次不会冒出第二个球（不同文件夹的副本会并存）。
- "24 小时 / 7 天消耗"是按余额快照做差，不是逐笔记账；刷新间隔越短越准。
- 高峰判定依赖本地时钟和 `holidays` 表，表里没有的调休日会算错。

## 卸载

```sh
dsh plugin remove dsh-float-balance
```
用户目录 `%USERPROFILE%\.dsh\dsh-float-balance` 不会被自动删除（里面是你的 key 和账本），要清干净手动删掉这个文件夹。

## 开发

`widget/widget.ps1` 是自包含的 PowerShell/WPF 单文件程序，也可以脱离插件单独跑：`widget/start-hidden.vbs` 静默启动，`powershell -ExecutionPolicy Bypass -File widget.ps1` 带控制台看效果。插件入口 `lib/index.js` 只负责复制文件、拉起进程、退出时关掉，没有第三方依赖。

MIT License.
