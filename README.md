# AirPodsAutoNoise 1.1.0（优化版）

播放时自动切主动降噪（或自适应），暂停后切通透。只注入 SpringBoard，
支持 rootless（`/var/jb`）和 RootHide（jbroot）两种打包，iOS 15+。

这是基于 1.0.0 `.deb` 静态分析后的重写：保留它验证过的 MediaRemote
调用路径和防误判思路（播放状态投票、切歌防误判、切换后验证重试、
失败抑制），并做下面这些优化。

## 1.1.0 优化点

### 体验
- **尊重手动切换**：你手动改的模式默认保持 15 分钟（可调 5/15/30/60），
  插件不再跟你抢；播放状态变化或耳机重连后恢复自动。
- **播放 / 暂停 / 连接行为都可配**：降噪、自适应、通透、普通、不处理。
  1.0.0 的隐藏偏好 `autoANCOnConnect`、`debugLogs` 现在都在设置页里。
- **自适应模式**：从耳机上报的可用模式列表里匹配，不硬编码猜测的常量；
  不支持的型号自动回退（播放→降噪，暂停→通透）。
- **可调延迟**：播放后延迟可避免短提示音触发降噪；暂停后额外延迟可
  避免短暂停顿时来回切换。
- 连接行为只在耳机**新连接**时执行，注销/重启时已连接的不重复触发。

### 稳定性与性能
- 事件合并 + generation 防过期回调，通知风暴只触发一次 reconcile。
- 启动重试从 1.5/5/10/20 秒四次无条件轮询，改为仅在没找到耳机或
  播放状态未知时于 3/8 秒重试，之后纯事件驱动。
- MediaRemote 全部 `dlopen` + 可选符号：某个私有符号在新 iOS 上消失时
  只降级对应功能，不会整个插件加载失败。
- 去掉未使用的 UIKit / libc++ 链接依赖，只链 Foundation。
- 验证重试时若模式变成了第三种状态（用户或系统改的），不再重试。

### 隐私
- 不再读取或记录歌曲标题、歌手、专辑。只在判断切歌时读
  rate/duration/elapsed。
- 调试日志默认关闭，开启时 256 KB 轮转。

## 构建

需要 macOS + Xcode（arm64e 新 ABI 只能由 Xcode 的链接器生成，
Linux 工具链产出的 arm64e 切片无法注入 SpringBoard），以及
[Theos](https://theos.dev) 和 `ldid`。

普通 rootless（Dopamine / palera1n，`/var/jb`）：

```sh
brew install ldid
git clone --recursive https://github.com/theos/theos.git ~/theos
export THEOS=~/theos
make package FINALPACKAGE=1
# 产物: packages/ayao.airpodsautonoise_1.1.0_iphoneos-arm64.deb
```

RootHide（隐根，jbroot 随机路径）必须用 roothide 的 Theos fork
原生构建，产物是 `iphoneos-arm64e` 包、文件为 jbroot 相对路径：

```sh
git clone --recursive https://github.com/roothide/theos.git ~/theos-roothide
export THEOS=~/theos-roothide
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
# 产物: packages/ayao.airpodsautonoise_1.1.0_iphoneos-arm64e.deb
```

本插件代码里没有 `/var/jb` 字面量、也不读 jbroot 内的文件，
所以不需要 `roothide.h` / `jbroot()` 适配。`control` 里的
`Architecture: iphoneos-arm` 是占位，Theos 会按 scheme 改写为
`iphoneos-arm64`（rootless）或 `iphoneos-arm64e`（RootHide）。

没有 Mac 时，把本目录推到 GitHub，用仓库自带的
`.github/workflows/build.yml` 在 macOS runner 上同时构建
rootless 和 RootHide 两个包，产物在 Actions 的 artifact 里。

## 安装与回滚

- 用 Sileo/Zebra 安装后注销（respring）。RootHide 下不要裸
  `dpkg -i`，包管理器负责创建 `.jbroot` 符号链接。
- RootHide 用户装普通 rootless 包（如 1.0.1）前，先用
  RootHide Patcher 转换，不要直接装 `/var/jb` 布局的包。
- 回滚：直接覆盖安装旧版包即可，偏好域名不变；
  新增的偏好键会被旧版忽略。

## 测试清单

1. 播放音乐 → 切降噪；暂停 → 约 1.5 秒后切通透。
2. 切歌（下一首）→ 不应先切通透再切回降噪。
3. 播放中手动切通透 → 等待或触发路由变化后不应被改回降噪；
   暂停再播放后恢复自动。
4. 摘下/戴上、断开重连耳机 → 按连接行为设置执行。
5. 设置里改播放/暂停行为 → 立即生效，无需注销。
6. 关闭“启用插件” → 不再切换；重新开启 → 立即按当前状态执行。
7. 开调试日志复现问题后看
   `/var/mobile/Library/Logs/AirPodsAutoNoise.log`。

## 说明

- 目标设备判定：上报的可用模式同时包含降噪与通透的输出设备，
  优先名称/型号含 AirPods / Beats 的。
- 通话、FaceTime 等不走 Now Playing 的音频不会触发切换。
