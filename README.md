# Remote Window

简体中文 · [English](README.en.md)

Remote Window 是原生 macOS 远程控制和设备管理工具。客户端和辅助程序适用于 macOS 14 及以上，包含 Apple Silicon 和 Intel 版本。

客户端和 Host 均支持简体中文及英文。要单独切换 App 语言，在 macOS「系统设置 → 通用 → 语言与地区 → 应用程序」中添加对应的 App 并选择语言，然后重新打开它。

## 连接 Mac

1. 在远端 Mac 打开「系统设置 → 通用 → 共享 → 屏幕共享」。在详情里将要登录的 Mac 用户加入允许访问的列表。[Apple 屏幕共享说明](https://support.apple.com/zh-cn/guide/mac-help/mh11848/mac)
2. 在客户端主界面添加设备，填写主机名或 IP 和 VNC 端口，默认是 `5900`。选择设备，点击「控制桌面」或「查看桌面」，输入远端 Mac 的登录账号和密码。无需保存设备时，可以使用「快速连接」。
3. 单台设备可在画面里切换控制、只观察及全屏。同一地址在客户端只保留一条画面连接，再次连接会切回现有窗口。选中多台设备后点「查看桌面」，可以在同一窗口里查看最多 12 台设备。点击某个画面上方的「控制桌面」，会将该设备移到独立窗口。多台设备可分别使用已保存的登录凭据，也可共用本次手动输入的账号。

完整桌面的标题栏可切换控制和观察、打开远端应用列表和调度中心、显示远端桌面、发送或取回剪贴板以及切换全屏。应用列表使用 macOS Tahoe 及更新版本的 Spotlight「应用」视图。应用列表、调度中心和显示桌面使用远端键盘快捷键，远端需要启用对应的快捷键。

「连接详情」显示当前分辨率、实际收到的编码、RFB 接收流量、更新与绘制速率和能力确认状态。收到标准 RFB Cursor 形状后，控制会话用本地光标即时显示远端指针。[RFB Cursor 规范](https://www.rfc-editor.org/rfc/rfc6143.html#section-7.8.1)

「本地缩放」提供适应窗口、原始像素（100%）和放大（200%）。放大后可按住 Option 拖动画面查看超出窗口的区域。

完整桌面默认使用「低延迟」。远端支持 RFB ContinuousUpdates 时启用连续更新。使用逐帧请求时，客户端在收到上一帧的开头后就请求下一帧，让传输和解码重叠。通过标题栏的「连接模式」可以切换到「标准」。切换时客户端使用当前连接方式和账号重连。当前 VNC 画面使用 SDR，菜单会标注 HDR 不可用。

动态分辨率需要远端通过 RFB ExtendedDesktopSize 提供可调整的单显示器布局。点击按钮可在旁边查看开启、关闭或远端不支持的状态。

勾选「保存账号和密码」，连接成功后会按主机和 VNC 端口保存一组登录资料。再次连接会自动填写，可点「清除已保存」删除。通过 SSH 打开完整桌面时使用同一份桌面登录资料。

对只支持传统 VNC 密码的服务器，可在认证方式中选「VNC 密码」。使用 Mac 登录账号时，建议通过 SSH 连接，给整个屏幕会话加密。完整桌面的 VNC 剪贴板适用于支持标准剪贴板消息的服务，文本范围是 Latin-1。直接通过 VNC 连接时，画面和键盘数据不会加密，标准 VNC 认证使用密码的前 8 个字节。[RFB 规范](https://www.rfc-editor.org/rfc/rfc6143.html)

## 使用 SSH

远端 Mac 开启「系统设置 → 通用 → 共享 → 远程登录」，允许有权管理该设备的账号。将该账号和 SSH 端口填到设备资料中。首次连接时，客户端会显示 SSH 主机指纹。确认与远端一致后，点「信任并保存」，客户端通过 OpenSSH 写入本机的 `known_hosts` 并继续连接。已保存的主机密钥变更时，客户端会停止连接并提示核对。客户端先尝试 SSH 密钥。远端允许密码登录时，可以在「SSH 登录」窗口输入远端 Mac 的登录密码。客户端会临时复用通过认证的 SSH 会话，空闲两分钟后会话自动关闭。[Apple 远程登录说明](https://support.apple.com/guide/mac-help/allow-a-remote-computer-to-access-your-mac-mchlp1066/mac)

选中设备并点「其他连接 → SSH · 完整桌面」，可以通过 SSH 访问远端 Mac 自己的 VNC 服务。此时网络只需要能访问 SSH 端口，远端 Mac 的 VNC 仍需运行。「其他连接 → 苹果屏幕共享」会启动系统自带 App，在双方支持时可选择苹果的「标准」或「高性能」模式。直接使用本客户端连接 VNC 时，会协商 ZRLE、Zlib 或原有编码。标准 VNC 不提供设定固定目标码率的命令。

## 单窗口

1. 把 **Remote Window Host.app** 复制到远端 Mac，并在当前登录的图形桌面打开。点击「授予屏幕录制权限」，在系统设置允许该 App 后退出重开。需要鼠标和键盘控制时，再授予「辅助功能」权限。
2. 点击「开始共享」，复制该次启动显示的配对码。
3. 在客户端设备列表选中对应 Mac，点「打开远端窗口」。如果 SSH 登录用的是运行 Host 的同一个 Mac 账号，0.2.21 及以上版本的客户端与 Host 会自动配对。选择已打开的应用窗口后，可像本地窗口一样移动、缩放、最小化。标题栏提供控制模式、中文文本剪贴板、聊天和全屏按钮。远端用户可在辅助程序弹出的聊天窗口回复。

切换时整桌面会保持连接，选定应用窗口后才会关闭整桌面。使用旧版 Host 时，如果它的窗口已显示在远端桌面上，客户端会尝试直接读取画面里的配对码。手动输入配对码时也可以切回整桌面查看。

单窗口的「输入法」按钮可选择本机已启用的输入源，也可用 macOS 的切换输入法快捷键。候选词显示在本机，确认后的文字才发往远端。需要逐键操作时可选「直接发送按键」。

选择远端窗口时，可在「清晰度」中选择标准或高清。标准长边最多 1600 像素，高清优先按 Retina 像素采集，长边最多 2560 像素。高清需要客户端和 Host 都在 0.2.22 或以上。0.2.23 及以上客户端会在网络中断时保留最后一帧，并尝试自动接回同一个窗口。SSH 登录失效时会提示重新登录。

客户端和 Host 均支持像素滚动时，触控板的双指纵向和横向滚动会按像素传到单窗口。连接较早版本的 Host 时，使用纵向滚轮步进。

看终端、日志或编辑器时，可选「文本 · 低带宽」。这个模式无损压缩变化的画面块，能精确匹配滚动位移时复用上一帧，只补发新增和变化的区域。客户端和 Host 都需要 0.2.32 或更新版本。较早版本的 Host 会沿用常规视频模式。选择终端窗口时会默认用文本模式。支持高清采集时，文本模式默认选「高清 · Retina」。也可在已打开窗口标题栏的「画面设置」中切换模式或清晰度，客户端会接回同一个远端窗口。

单窗口标题栏的「连接详情」显示当前会话的往返耗时、Host 收到的输入消息数、最近一帧的时间、更新和绘制帧率，以及两端的版本和构建号。往返耗时和输入统计需要 0.2.31 或更新的 Host。正在共享的窗口临时最小化或切到其他桌面时，支持恢复的 Host 会通知客户端保留最后一帧，等同一个窗口重新可见后继续连接。

单窗口使用 ScreenCaptureKit 连续采集，最高 30 帧/秒。支持硬件编码时，远端主动发送低延迟 H.264 画面，无需为每帧等一次请求。连接不支持 H.264 或视频编解码失败时，自动切回 Tight JPEG。窗口标题会显示当前编码。获得 H.264 需要同时更新客户端和远端辅助程序。选择窗口时，可以选「高性能 · H.264」并输入 300–20000 kbps 的目标码率，留空会按照窗口尺寸设定。也可以选择「兼容 · Tight JPEG」。码率是编码器的目标值，实际带宽随画面变化。其他窗口即使遮挡所选窗口，也不会进入画面。目标窗口需要位于当前桌面。独立弹窗、系统菜单和已最小化窗口不会显示。控制时辅助程序会尝试让所选窗口在远端置前。[Apple ScreenCaptureKit 文档](https://developer.apple.com/documentation/screencapturekit/sccontentfilter/init(desktopindependentwindow:))

已有 SSH 转发时，也可在「快速连接 → 单窗口」连接本机转发端口。将示例中的账号和主机名换成远端 Mac 的实际值。

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:5901:127.0.0.1:5901 user@remote-mac.example
```

## 设备和任务

- **设备设置**可编辑或移除选中的设备。地址、端口、分组、备注和 SSH 账号集中在这里。
- **设备列表**可保存设备、多个分组和备注，支持搜索及 Bonjour VNC 发现。连接诊断分别测量 VNC 和 SSH TCP 端口。
- **文件和软件**支持上传、下载、拖入本地文件到设备行、安装平面 `.pkg`、打开应用或文件、退出应用、建目录和移到废纸篓。下载会按设备存入各自的子目录。
- **远程管理**支持显示通知、锁定屏幕、睡眠、网络唤醒、重启、关机和注销。网络唤醒需要设备资料里的网卡 MAC 和 IPv4 广播地址，也需要设备和网络支持。GUI 操作取决于远端账号是否有图形会话和对应的系统权限。PKG 安装、重启和关机使用远端账号已有的无交互 sudo 权限。
- **任务结果**可按设备在「概览」和「原始输出」之间切换。连接诊断显示端口可达性和耗时，硬件与系统显示设备字段，存储报告显示容量条，应用清单和 Spotlight 搜索显示列表。登录记录、网络配置和其他任务可查看原始输出。任务结果可导出 CSV。
- **管理任务**按「诊断与报告」「文件与软件」「远程操作」分组。任务需要 SSH 时，可从操作中填写缺少的账号，保存后继续运行或定时。任务支持多台设备并发执行、保存模板、单次定时与取消待运行任务。定时任务由客户端执行。若客户端在计划时间未打开，下一次启动时会处理到期任务。连接中断而无法确认结果时，请核对远端状态后再重试。
- 设备、模板和历史保存在 `~/Library/Application Support/Remote Window/fleet.json`。Mac 登录密码、VNC 密码和配对码不会写入这个文件。

## 与 Apple Remote Desktop 的功能差异

Apple Remote Desktop 另有 Curtain Mode、向多台机器广播屏幕、完整桌面双向聊天、专用 Task Server 及离线库存、目录服务授权、完整的报表字段，以及 AppleScript 和 Automator 集成。当前版本尚未提供这些能力。高性能屏幕共享由系统屏幕共享 App 提供。Remote Window 的管理任务使用固定操作，任意 UNIX 脚本可由管理员在自己的 SSH 终端手动执行。[Apple Remote Desktop 官方手册](https://support.apple.com/guide/remote-desktop/welcome/mac)

## 从源码构建

安装 Xcode 或 Xcode Command Line Tools，在项目目录运行：

```sh
./build.sh
open "build/Remote Window.app"
```

两个通用 App 都在 `build/`。默认使用本地签名。若有自己的代码签名证书，可在构建前设置 `REMOTE_WINDOW_SIGN_IDENTITY`。重新构建或更换签名后，macOS 可能要求重新授权辅助程序。

## CLI

构建后可运行 `./build/rdp`。安装客户端后，CLI 位于 `/Applications/Remote Window.app/Contents/MacOS/rdp`。它连接同一 macOS 用户的 Remote Window 客户端。客户端未运行时，CLI 会尝试打开它。如果 agent 的沙箱限制启动图形应用，先手动打开客户端。

```sh
./build/rdp devices
./build/rdp sessions
./build/rdp windows DEVICE
./build/rdp desktop DEVICE --observe
./build/rdp window DEVICE WINDOW_ID --high
./build/rdp status DEVICE
./build/rdp close DEVICE
```

`DEVICE` 可以是 `devices` 返回的设备 ID、完整主机名或设备名。`window` 的编号来自 `windows`。单窗口需要远端 Host 已开始共享，并使用已信任的 SSH 密钥或客户端当前的 SSH 登录。完整桌面使用已保存到钥匙串的登录资料。CLI 的参数和输出都不包含密码或配对码。

命令在标准输出返回一行 JSON。成功时 `ok: true` 且退出码为 0，失败时返回 `ok: false`、`error.code` 和 `error.message`。退出码 2 表示参数错误，其余失败使用 1。打开命令返回本地会话及其当前状态，调用方可轮询 `sessions`，等待 `state` 变为 `connected`。默认保留现有连接，传入 `--replace` 可以切换或更改该设备的会话。`--observe` 只查看画面。

打开后，用 `wait` 等首帧。用 `screenshot` 把最近解码的完整画面保存成 PNG。状态里的 `frameAt` 是本机收到该帧的 Unix 时间。鼠标坐标以实际帧左上角为原点。截图和输入接受可选的 `--session ID`，ID 来自 `status` 或 `wait`。会话已经切换时，命令返回错误。

```sh
./build/rdp wait DEVICE 20
./build/rdp screenshot DEVICE frame.png --session SESSION_ID
./build/rdp click DEVICE 220 120 left --session SESSION_ID
./build/rdp scroll DEVICE 220 120 -3 --session SESSION_ID
printf '%s' '你好' | ./build/rdp text DEVICE --session SESSION_ID
./build/rdp key DEVICE Return --session SESSION_ID
./build/rdp key DEVICE a command --session SESSION_ID
./build/rdp clipboard-get DEVICE
printf '%s' '剪贴板文字' | ./build/rdp clipboard-set DEVICE
```

输入和设置剪贴板需要已有控制会话。`sent: true` 表示事件已写入连接，可用新截图确认远端应用反应。输入和剪贴板设置从 stdin 读取，支持最多 16 KiB UTF-8。`text` 的回车和 Tab 通过 `key` 单独发送。完整桌面的剪贴板读取使用远端已发送的内容。跟新版 Host 查询 `windows` 时，若能确定锁屏状态，响应还会包含 `screenLocked`。

```sh
./build/rdp diagnose DEVICE
./build/rdp tasks DEVICE
./build/rdp report DEVICE inventory
./build/rdp upload DEVICE ./notes.txt /Users/remote/Downloads
./build/rdp download DEVICE /Users/remote/Downloads/notes.txt ./received.txt
```

`diagnose` 分别返回 VNC 和 SSH 探测结果。`tasks` 返回该设备的任务记录状态。`report` 支持 `check`、`inventory`、`software`、`usage`、`storage` 和 `network`。上传和下载使用已认证的 SSH，支持单个普通文件，目标文件已存在时返回错误。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。
