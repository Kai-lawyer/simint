# 构建与验证记录（1.0.0 开源版）

在 Apple Silicon macOS 上完成：

- `scripts/build.sh`：Swift 编译成功；内嵌 Python/Strings 逐层签名成功；`codesign --verify --deep --strict` 通过。
- `scripts/package.sh`：DMG/ZIP 生成成功。
- `--window-self-test`：通过（passed=true，failures=[]）；其中包含菜单自测，确认存在「版本信息…」菜单项。
- 外放防重复逻辑自测：系统音频活跃时近端 0 采样入队；超过 0.35 秒静音窗口后恢复；计数正确。
- 麦克风设备绑定：CoreAudio 绑定默认输入设备后，AVAudioEngine 启动并收到 19 次回调、91,200 个采样（测试环境为 arm64 Mac）。
- secret/path 扫描：仓库不含明显 API Key 模式或个人绝对路径；详见 `scripts/check_no_secrets.sh`。
- 版本信息：侧边栏、设置页顶部、关于卡片和「版本信息…」菜单均显示 1.0.0（build 100）与发布日期 2026-12-30。
- 配色：实机历史页显示近端蓝色、系统音频藕紫色，以及浅色字幕卡片背景。

说明：内部历史版本已有两个自测项（`manual_stop_missing_empty_final_row` 和需要额外 v13 源文件的 PCM 基线检查）在旧版本中也不通过；开源版保留了相同自测代码，但未把历史原型文件纳入仓库。
