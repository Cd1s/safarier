<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>专为 macOS 打造的原生 Safari 多环境指纹浏览器</strong></p>
  <p>基于 Apple 真 Safari 内核与 Safari 无痕隐私护盾构建 — 支持多账号独立沙盒、34 款真实 Mac 机型模拟、语言时区自动跟随代理、内置全协议订阅引擎。</p>
  <p>
    <a href="https://github.com/Cd1s/safarier/releases/latest"><img src="https://img.shields.io/badge/Release-v1.7.2-0A84FF?style=flat-square" alt="Release v1.7.2" /></a>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-zh.png" width="100%" alt="Safarier 多环境管理器与浏览窗口预览" />
</div>

---

## 为什么选择 Safarier？

市面上绝大多数指纹浏览器都是基于 Chromium 魔改，靠往网页里注入脚本来伪造硬件信息，极易被风控系统识破“篡改痕迹”。

**Safarier 走的是完全不同的原生路线：**

- **100% 真 macOS Safari 内核**：直接调用苹果系统原生 `WebKit` 渲染引擎。在任何网站看来，你的网络握手、渲染管线、系统特征就是一台真实的 Mac Safari。
- **Safari 无痕级原生隐私护盾**：默认开启苹果原生的反指纹保护，对 Canvas、WebGL、Audio 采样按会话自然加噪，不注入一行篡改代码，天然融入真实 Mac 用户群。
- **多账号彻底物理隔离**：每个环境都在独立进程与专属沙盒中运行，Cookie、登录状态、本地缓存、代理通道彼此完全隔离，互不串号。

<div align="center">
  <img src="docs/assets/check-zh.png" width="460" alt="Safarier 实测风控检测结果（低风险）" />
</div>

---

## 下载与安装

### 用 Homebrew 安装

本仓库自身就是 Homebrew tap——用显式 URL tap 后即可安装：

```sh
brew tap cd1s/safarier https://github.com/Cd1s/safarier
brew install --cask cd1s/safarier/safarier
```

Cask 会自动选择 Apple Silicon 或 Intel 版本，后续用 `brew upgrade --cask safarier` 升级；应用自带的 **关于 → 检查更新…** 也能收到新版本。

### 下载安装包

前往 [Releases 页面](https://github.com/Cd1s/safarier/releases/latest) 下载适合你 Mac 的版本（支持 **macOS 14 Sonoma**、**macOS 15 Sequoia** 及以上系统）：

| 版本 | 适用电脑 | 下载安装包 |
|---|---|---|
| **Apple Silicon 版** | 搭载 **Apple Silicon** 芯片的 Mac | [**`Safarier-v1.7.2-macOS-arm64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Intel 版** | 搭载 **Intel** 处理器的 Mac | [**`Safarier-v1.7.2-macOS-x86_64.zip`**](https://github.com/Cd1s/safarier/releases/latest) |
| **Universal 通用版** | 双架构合一（Apple Silicon 与 Intel 通用） | [**`Safarier-v1.7.2-macOS-universal.zip`**](https://github.com/Cd1s/safarier/releases/latest) |

1. 解压下载的压缩包，将 **`Safarier.app`** 拖入「**应用程序**」（`/Applications`）文件夹。
2. 首次打开如果系统弹出安全提示，在「终端」粘贴运行这一行命令即可正常打开：
   ```bash
   xattr -dr com.apple.quarantine /Applications/Safarier.app
   ```

应用只有 ad-hoc 签名，没有 Apple Developer ID 签名和公证，所以不放进官方 `homebrew-cask` 仓库，而是把本仓库当作 Homebrew tap 分发（`brew tap` 支持显式 URL）。

---

## Safarier 能为你模拟什么环境？

| 核心能力 | 实际效果与优势 |
|---|---|
| **多环境隔离与一键复制** | 支持 **持久环境**（长期保持账号登录态）与 **临时无痕环境**（关窗即焚）。支持右键或按 **`⌘D`** 一键复制环境配置，秒开新沙盒。 |
| **秒找账号** | 在管理器按 **`⌘F`**，或在任意浏览窗口按 **`⌥⌘K`**，输入名称、组、备注、代理、节点、订阅或网址的一部分即可。结果按相关度排序，输入 `3` 时「账号 3」排在「账号 13」前面；中文名支持全拼和首字母（`zfb` 找到支付宝）。按 `↩` 直接打开环境，已在运行就切到前台。 |
| **分组、固定与批量操作** | 环境可以归入带颜色、可折叠的组，常用的固定在最上面，拖动即可排序。选中多个环境后，可以一起启动、结束、移动、固定、复制、删除或更换代理和节点：操作前先列出将要改动和跳过的环境，批量启动会按可用内存和进程数依次进行。详见[整理环境](#整理环境)。 |
| **启动页签列表** | 每个环境可配置多个网址、调整顺序，并逐项暂停自动打开；启动时在同一窗口按顺序打开已启用项，并将首个启用项作为主页。详见[启动页签说明](docs/startup-tabs.md)。 |
| **书签** | 每个环境有自己的书签和文件夹，另有一份所有环境共享的书签。可从 Safari、Chrome 或任意浏览器导出的 HTML 导入，保存前先显示摘要。在地址栏输入时会提示书签和历史记录，支持拼音。详见[书签说明](docs/bookmarks.md)。 |
| **按环境启用扩展** | 安装一次 Safari 兼容的网页扩展，按环境分别启用（需 macOS 15.4 及以上）。每个环境的扩展数据和身份相互独立，扩展后台请求使用该环境的代理、Cookie 和指纹设置。详见[网页扩展说明](docs/web-extensions.md)。 |
| **34 款真实 Mac 机型模拟** | 内置 **MacBook Pro 16" & 14"**（Apple Silicon XDR）、**MacBook Air 15" & 13"**、**iMac 24" 4.5K**、**Mac Studio（搭配 5K Studio Display）**、**Mac mini（4K Retina）**、**Mac Pro（搭配 6K Pro Display XDR）** 真实预设，自动对齐视口比例、Retina 像素比、P3 广色域与 HDR 屏幕特性。 |
| **语言与时区自动跟随代理** | 开启「**跟随代理**」后，启动时自动识别出口地区与时区；语言默认按生效时区匹配（如美国时区使用 en-US）。仅手动配置时区也会同步语言，自定义语言优先。 |
| **真机级系统字体隔离** | 默认开启：屏蔽第三方字体，并按生效语言过滤内置及下载的中日韩专用字体；英文环境隐藏宋体、冬青黑体、苹方及其本地化别名，保留常用字体和通用字符回退。修改语言、时区或字体设置后需重启环境。 |
| **内置全协议代理引擎** | 无需额外开启代理软件。支持直接导入机场订阅链接，或直接粘贴单条/多条节点链接（全面支持 `VLESS` / `Reality`、`VMess`、`Trojan`、`Shadowsocks` / `SS2022`、`AnyTLS`、`SOCKS5`、`HTTP`）。 |
| **两跳链式代理** | 在代理编辑页为 SOCKS5 / HTTP 出口添加前置：已保存代理、订阅节点或自定义 sing-box 出站 JSON。环境选择此代理后使用完整链路，连接测试显示最终出口 IP；任一跳失败都不会退回单跳或直连。 |
| **本地网络拦截** | 网站和扩展不能访问本机和局域网地址，无法扫描端口、探测局域网设备；直接打开局域网地址不受影响，也可以按环境允许访问。详见[本地网络拦截说明](docs/local-network.md)。 |
| **断连阻断，零真实 IP 泄漏** | 设置了代理或节点的环境，网页请求与 DNS 解析都走该环境的独立代理通道；如果节点断开，页面立即停止加载，绝不静默退回本机网络。会绕过代理的 WebKit 功能（WebRTC、WebTransport、DNS 预解析、点击归因）默认关闭。每条通道都在 CI 中实测，见[哪些流量经过环境的代理](docs/proxy-leaks.md)和 [WebRTC 与代理](docs/webrtc.md)。 |
| **直连绕过系统代理与指定物理网卡** | 在出站选择「直连」时可开启「**强制使用本机网络**」，支持自动跟随主物理网卡或锁定指定副网卡（如 Wi-Fi 手机热点），启动前自动完成候选 DNS 探活并放行本机 `localhost`，按需展示各网卡真实公网出口 IP，并在检测到 Clash TUN 时提示一键关闭 WebRTC；完全跳过系统代理与虚拟隧道且零影响宿主机其他软件，目标网卡断开时严格 Fail-Closed 阻断不回退。CLI 支持 `--bypass-system-proxy`、`--no-bypass-system-proxy` 与 `--local-interface`。 |

支持 [Clash YAML 订阅及本地文件](docs/clash-upstream-proxies.md)中的 **HTTP / HTTPS、SOCKS5、Shadowsocks / SS2022 / ShadowTLS、VMess、Trojan、AnyTLS、VLESS / Reality、Mieru、Hysteria、Hysteria2、TUIC v5 和 SSH**（含端口跳跃），也支持 **sing-box JSON**、**SIP008** 文件，以及 `tuic://`、`hysteria://`、`hysteria2://`、`ssh://` 链接。不能使用的节点会列出原因，不影响其它节点。这些节点均可直接绑定环境或用作前置；只导入节点，不应用 Clash 的 DNS、路由规则和监听配置。

添加和刷新订阅默认跟随系统网络设置；遇到 HTTP 403 时会自动直连重试一次。自动重试仅用于下载订阅。服务商给节点改名后，环境和代理链会按连接信息[继续跟随原来的节点](docs/clash-upstream-proxies.md#refreshing-and-renamed-nodes)，并在刷新结果里说明。

远程订阅中的 Hysteria2 链接无法直接使用时（例如固定了证书），Safarier 会自动向同一地址请求 Clash 格式；在补齐节点并保留已有可用节点及名称后，采用更完整的结果。

订阅列表和节点选择器提供单个及批量 **HTTPS 延迟**测试，整批并发请求、逐个显示结果，单节点超时 8 秒，可随时取消。订阅页和节点选择器默认按延迟升序排列，点击「HTTPS 延迟」标题切换升序 / 降序；失败节点始终排在底部，未完成测速的节点排在成功节点之后。选择器的「测试当前列表」测试搜索匹配的全部节点；搜索为空时测试整个订阅。普通节点共用一个临时代理核心，Mieru 使用独立桥接。前置编辑页显示前置自身的延迟；保存后的代理详情「测试连接」显示完整链路的耗时和最终出口 IP。

---

## 整理环境

每个环境可以属于一个组，也可以固定。管理器先列出已固定的环境，然后是各个组，最后是其他环境；组的折叠状态会记住。搜索结果跨组排序，也能按组名找到环境，并标出所在的组。重命名、改颜色、合并或删除组都不会动环境的数据。

- **鼠标**：在同一部分内拖动排序，或拖到另一个组。拖动多个已选环境中的一个，会一起移动。把组标题拖到另一个组标题上可以调整组的顺序。点按组标题可以查看这个组和它的命令，右键菜单里也有，包括在组内新建环境；「新建环境」按钮也会默认使用所选的组，或所选环境所在的组。命令只作用于列表里看得见的环境。
- **键盘与旁白**：用 `↑` `↓`、`⇧` 和 `⌘A` 选择。「环境」菜单里有全部命令：`⇧⌘P` 固定，`⌥⌘↑` / `⌥⌘↓` 上移下移，`⌥⌘G` 用所选环境新建组。
- **批量操作**：每项操作都会先列出将要改动的环境，以及跳过了哪些（例如正在运行，或有未保存的修改）。启动会等到有足够的内存和进程余量，剩下的随时可以取消。`⌘Z` 可以撤销对组、固定、顺序、代理和节点的改动，但不能撤销删除环境。

```sh
safarier group create --name "店铺" --color green
safarier profile update PROFILE_ID --group "店铺" --pin
safarier profile list --group "店铺" --json
safarier group delete "店铺" --merge-into "归档"
```

组保存在 `groups.json`。1.7.0 及更早的版本能照常打开这些环境，只是不显示组。即使旧版保存过环境（例如更新时没有关闭的浏览窗口），新版再次读取时也会恢复分组和固定状态。

---

## 配置链式代理

在左侧「代理」中新增或编辑最终出口，填写服务器和认证信息，然后在「前置连接」选择「已保存代理」「订阅节点」或「自定义」。已保存代理旁的「新增代理…」可以直接添加前置；自定义填写单个 sing-box 出站对象，不接受完整配置或手动 `detour`。

连接顺序为 **本机 → 前置 → 当前出口代理 → 网站**。在环境的网络设置中选择该出口代理即可，多个环境共用此链路；修改后重启环境生效。「测试连接」测试完整链路，语言和时区跟随最终出口。首版覆盖 TCP 网页访问，仅支持两跳；不能选择自身或已配置前置的代理。被链路引用的代理和订阅不能删除，前置节点失效时阻止启动。

CLI 也可配置前置（`EXIT_PROXY_ID`、`ENTRY_PROXY_ID`、`SUBSCRIPTION_ID` 替换为实际 ID）：

```sh
safarier proxy update EXIT_PROXY_ID --upstream-proxy ENTRY_PROXY_ID
safarier proxy update EXIT_PROXY_ID --upstream-sub SUBSCRIPTION_ID --upstream-node "节点名"
safarier proxy update EXIT_PROXY_ID --upstream-json-file /path/to/outbound.json
safarier proxy update EXIT_PROXY_ID --upstream-proxy none
```

独立代理密码仍存入钥匙串；自定义 JSON 可能包含凭据，保存在权限为 `0600` 的代理配置文件中，分享前请移除认证信息。

保存任何前置连接后，代理文件使用版本 2，旧版 Safarier 会拒绝读取，避免把链路误当单跳。需要回退旧版时，先在新版中移除所有代理的前置连接并保存。早期开发版已保存的链路需要在新版中重新保存一次，才能获得此保护。

---

## 深度还原真 Safari 浏览体验

<div align="center">
  <img src="docs/assets/browser-zh.png" width="100%" alt="Safarier 原生 Safari 浏览体验与右键菜单" />
</div>

Safarier 完整还原了你在 Mac 上最顺手的 Safari 操作习惯：

- **统一工具栏与智能地址栏**：左侧显示当前环境标识，居中地址栏支持安全锁展示、加载进度条，右键支持一键「**粘贴并前往 / 粘贴并搜索**」。
- **完整 Safari 右键菜单**：支持在新标签页、后台标签页或新窗口打开链接/图片/视频；选中文字点击「**用 Google 搜索**」会直接在**当前环境的代理与新标签页**中打开，绝不跳出到系统默认浏览器。
- **多窗口与多标签丝滑切换**：支持 macOS 原生标签栏、标签拖拽合并、标签概览网格，以及按 **`⌘\`` / `⌘·`**（兼容中英文输入法）在多个窗口与不同环境之间一键切换。

### 常用快捷键速查

| 功能 | 快捷键 | 功能 | 快捷键 |
|---|---|---|---|
| **新建标签页 / 新建窗口** | `⌘T` / `⌘N` | **循环切换窗口（支持中文输入法）** | `⌘\`` / `⌘·` |
| **恢复刚关闭的标签页** | `⇧⌘T` | **切换到第 1–8 个 / 最后一个标签** | `⌘1`–`⌘8` / `⌘9` |
| **关闭标签页 / 关闭其他标签页** | `⌘W` / `⌥⌘W` | **下一个 / 上一个标签页** | `⇧⌘]` / `⇧⌘[` |
| **聚焦地址栏** | `⌘L` | **显示所有标签页概览** | `⇧⌘\` |
| **重新载入 / 忽略缓存刷新** | `⌘R` / `⌥⌘R` | **缩放页面 / 仅缩放文字** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **页内查找 / 用所选内容查找** | `⌘F` / `⌘E` | **网页检查器 / 显示页面源代码** | `⌥⌘I` / `⌥⌘U` |
| **存储页面为 / 打印与导出 PDF** | `⌘S` / `⌘P` | **查看下载项 / 打开环境管理器** | `⌥⌘L` / `⌥⌘0` |
| **快速切换环境**（浏览器与管理器） | `⌥⌘K` | **查找环境**（管理器） | `⌘F`，再按 `↑` `↓` `↩`，`Esc` 清空 |
| **固定 / 上移 / 下移**（管理器） | `⇧⌘P` / `⌥⌘↑` / `⌥⌘↓` | **新建组**（管理器） | `⌥⌘G` |
| **添加或编辑书签** | `⇧⌘D` | **显示所有书签**（浏览器与管理器） | `⌥⌘B` |

---

## AI Agent 自动化接入（Built for AI Agents）

每个环境提供本地、仅当前用户可访问的 CLI 桥接：带元素引用与视口坐标的语义快照、适配受控表单的填充、OTP 逐字符输入、可见元素等待、原生坐标点击、截图和标签页管理。页面操作在隔离的客户端脚本世界执行，不向网页自身的 JavaScript 全局对象添加工具变量。

打开管理器后，会自动将 **safarier-browser** Skill 同步到 `~/.claude/skills`、`~/.claude-ifrr/skills` 和 `~/.agents/skills`。在 Claude Code / Codex 中重新加载技能列表即可使用；也可点击管理器的 **AI Agent 接入** 按钮拷贝完整指南。Cursor、OpenCode 等客户端请按各自的 Skill 支持方式导入。

```sh
SF=/Applications/Safarier.app/Contents/MacOS/Safarier
"$SF" agent spaces
"$SF" agent open "测试环境" https://example.com --background
"$SF" agent snapshot "测试环境"
"$SF" agent fill "测试环境" e1 user@example.com
"$SF" agent click "测试环境" e2
"$SF" agent wait "测试环境" 'input[autocomplete="one-time-code"]'
"$SF" agent type "测试环境" 'input[autocomplete="one-time-code"]' 123456
"$SF" agent screenshot "测试环境" /tmp/page.png
"$SF" agent focus "测试环境"
```

通过 `agent eval` 可用 `safarier.fill`、`safarier.type`、`safarier.waitFor` 和 `safarier.snapshot` 批量执行异步步骤；`agent skill` 输出完整用法。快照和各命令也能操作内嵌框架，包括跨域框架（引用形如 `f1e2`，或加 `--frame f1`）。`agent wait` 还能等待页面载入、网址、网络空闲，以及元素消失或可用。网页对话框会显示在 `agent status` 里，用 `agent dialog` 回答；`agent upload` 用命令行里指定的文件回应文件选择，`agent downloads --wait` 等下载结束并给出文件路径。不同环境可并行操作。示例中的 `123456` 是测试数据，实际使用应填入本人或获授权的验证码。

支持获授权的表单测试与辅助注册。遇到图形验证码、通行密钥确认等人工验证时，通过 `agent focus` 唤起窗口交给用户完成；不包含验证码破解功能。DOM 工具产生合成事件，原生坐标点击经 AppKit 分发，网站是否接受仍需检查页面结果。执行成功后应重新截图或读取快照确认。

---

## 参与贡献与开发手册

欢迎提交问题反馈、功能建议和 Pull Request，请使用仓库里的 Issue 表单和 PR 检查清单。改代码之前请先读 [开发手册](CONTRIBUTING.zh-CN.md)：核心红线（零 JS 注入、原生引擎桥接层先做运行时方法签名与能力核验并能安全降级、代理 Fail-Closed）、代码结构，以及怎么用 `swift test` 和 `safarier probe` 验证改动。

---

## 开源声明与友链

Safarier 基于 Swift 与 Apple 原生 WebKit 构建。应用内附带未修改的 [SagerNet/sing-box](https://github.com/SagerNet/sing-box)（GPL-3.0-or-later）Universal 辅助程序用于多协议节点路由，完整许可证位于应用包内 `Contents/Resources/ThirdParty/sing-box/`。

- 社区与友链：[LINUX DO](https://linux.do)


Mieru 由官方未修改的辅助程序提供，随应用包含 Apple Silicon 和 Intel 版本；GPL 许可证和源码位置见 `Contents/Resources/ThirdParty/mieru/`。构建应用前运行 `scripts/build-mieru.sh` 准备并校验该程序。
