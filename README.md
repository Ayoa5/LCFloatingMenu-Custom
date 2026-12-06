# LCFloatingMenu Custom (v1.1.0)

基于 `dompling/LC-SS-widget-export`（LCOrbit / 微珠）重构优化的 LiveContainer 悬浮菜单插件，支持 GitHub Actions (`macos-15`) 一键云端编译。

## 亮点功能
- **毛玻璃扇环转盘 (`LCOrbitWheel`)**：原生 `UIVisualEffectView` 扇环 + 磁吸高亮扇叶 + 悬浮名称胶囊 HUD + 灵动岛/安全区自动避让 + 中心死区与滞后防抖。
- **后台静音保活 (`LCOrbitKeepAlive`)**：纯内存 `0x80` 全零静音 WAV + 严格 `MixWithOthers`（绝不打断音乐）+ 前台立即释放音频会话 + 中断/耳机拔出自动续播 + 省电看门狗与失败熔断。
- **横竖屏独立比例 & 隐形热区唤回**：`orbY` / `orbYLandscape` 独立存储防漂移，自动避开灵动岛，停靠侧中段隐形热区防游戏底角误触，内置「一键复位微珠位置」。
- **日常高效新功能**：快速切回上一个 App（转盘首位槽 + 菜单底栏快捷键）、按 App「游戏防误触 / 视频沉浸」一键场景预设、展开菜单顶部运行与保活状态轻提示。

## 云端编译
推送至 GitHub 仓库的 `main` / `master` / `lcss-original` 分支，或在 **Actions → Build LCFloatingMenu dylib** 点击 **Run workflow**，完成后下载 `LCFloatingMenu-dylib` artifact 即可导入 LiveContainer 签名使用。
