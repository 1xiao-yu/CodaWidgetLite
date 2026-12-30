# CodaWidgetLite（无 Mac 云端编译版）

这是根据 `Coda-0.1.8-beta2-CodaTweak-v2.6-widget.ipa` 精简重构后的 **Apple Music 极简风格小组件 + 精简插件**，已内置免费 **GitHub Actions（`macos-15`）** 自动编译配置，没有 Mac 也能直接编出可注入的 `CodaTweak.dylib` 和 `CodaWidget.appex`。

## 零 Mac 四步编译

1. **创建 GitHub 仓库**：打开 GitHub 新建一个仓库（Public 私有均可，Public 使用 Actions 完全免费不限时长）。
2. **上传文件**：将本压缩包**解压后里面的全部文件**（确保包含隐藏目录 `.github/workflows/build.yml`、`project.yml`、`CodaWidget/`、`CodaTweak/`）推送或上传到仓库根目录。
   - 提醒：直接在网页拖拽上传有时会漏掉 `.github` 文件夹；建议用 GitHub Desktop、Git 命令行，或者在网页点 **Add file → Create new file** 手动把 `.github/workflows/build.yml` 粘进去。
3. **运行编译**：进入仓库顶部 **Actions** → 选中 **Build CodaWidgetLite** → 点右侧 **Run workflow**（`push` 到 `main` 分支也会自动触发）。
4. **下载产物**：等待约 1–3 分钟变绿后，点进该次运行，在底部 **Artifacts** 下载 `CodaWidgetLite-outputs`，解压即得：
   - `CodaTweak.dylib`
   - `CodaWidget.appex.zip`（解压得到 `CodaWidget.appex` 文件夹）

## 签名工具注入步骤

1. 若使用你上传的 `v2.6` 整包，先删掉原有的 `Frameworks/CodaTweak.dylib` 和 `PlugIns/CodaWidget.appex`（避免两份冲突）。
2. 在签名工具中注入 **`CodaTweak.dylib`**。
3. 将 **`CodaWidget.appex`** 放到 `Payload/Coda.app/PlugIns/` 目录下一起签名。
4. 若修改了主包名（Bundle ID），同步将 `PlugIns/CodaWidget.appex/Info.plist` 里的 `CFBundleIdentifier` 改为 **`主包名.widget`**。
5. **避坑**：
   - 轻松签（LCSign）**不要**开启「移除 embedded」。
   - 不要放进 LiveContainer（小组件扩展必须独立签名安装）。
   - 签名时不要额外导入外部 entitlements 文件。

## 已保留 / 已移除

- **保留**：小号 / 中号 / 大号统一 Apple Music 极简风格；显示当前/上次播放歌曲（封面 + 歌名 + 歌手/专辑）；点击胶囊按钮播放/暂停，点其余区域打开 Coda；小组件背景四档（跟随系统 / 深色 / 浅色 / 融色，默认融色）；「x插件」按钮 + 主界面双指长按 0.6 秒两个设置入口。
- **已移除**：底栏三风格、液态透镜、自动播放、底栏歌词、探索搜索、App 自定义背景、黑胶转动、方形封面开关、切歌按钮、小组件歌词、暂停全屏封面动画、检查更新、诊断/小组件日志。
