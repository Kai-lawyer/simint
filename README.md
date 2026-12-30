# SimInt（凯总同传）

macOS 上自包含的实时语音转写与双语翻译工具：同时采集**电脑播放的系统音频**与**近端麦克风**，各自识别、翻译并显示双语字幕。

> **本项目不内置任何 API Key。** 每位使用者需要自行申请并在「设置 → API」填写自己的阿里云百炼（DashScope）Key；Key 只保存在该台 Mac 的 Keychain，或由使用者自行设置环境变量 `DASHSCOPE_API_KEY`。

![字幕配色与淡色背景卡片](docs/preview.png)

## 功能

- **快速同传**：音源可选「麦克风 / 系统音频 / 双路」，原文与译文实时显示。
- **对话同传**：近端麦克风 + 电脑系统声音，双栏分别出字幕。
- **音频设置**：
  - 选择近端麦克风（内置、USB、有线耳麦等），也可「跟随系统默认」；
  - 外放防重复：系统音频活跃时暂停近端麦克风，避免喇叭里的远端声音被重复识别；
  - 同传进行中可切换音源、麦克风和外放防重复，不结束当前会话。
- **悬浮字幕**：始终置顶的字幕窗。
- **本地文字历史**：只保存原文/译文，不保存音频。
- **自带运行环境**：内嵌可重定位的 CPython + NumPy，复制 `.app` 即可运行。
- **BYOK（Bring Your Own Key）**：ASR 与翻译模型都走使用者自己填写的百炼 API，没有官方账号或官方额度。

## 设置界面

设置页把常用项集中在一起：自己的 API Key、Host、识别/翻译模型的高级覆盖入口、音源、近端麦克风、外放防重复、字幕字号、悬浮字幕和会话存储目录。项目声明、版本号与许可入口也在设置页。

![设置：API、模型与音源](docs/settings-api-audio.png)

![设置：字幕、会话存储、项目声明与版本信息](docs/settings-declarations-about.png)

## 开源版说明

`v1.0.0` 是内部 1.0.0 定稿后的**开源调整版**：

- Bundle ID 改为 `com.simint.app`，使用独立的 Keychain 服务名；
- 默认 ad-hoc 签名，也可通过 `SIMINT_SIGN_IDENTITY` 指定自己的签名身份；
- 移除个人绝对路径、内部签名证书脚本和旧原型路径；
- 不包含任何 API Key；
- 字幕配色恢复为早期 0.30 的蓝色/藕紫色（近端蓝色、系统音频藕紫色），并在每条字幕下加淡色背景卡片；不再使用绿色正文。
- 软件内新增「项目声明」、版本号和发布日期显示。
- 核心功能与内部 1.0.0 相同。

## 项目声明

- **项目目标**：把电脑正在播放的会议/视频声音与近端麦克风语音分别采集，实时生成双语字幕和可回溯的文字记录，用于线上会议、远程沟通和现场交流中的听写与翻译。
- **开源来源**：界面布局、交互流程与设置项设计参考了 Luna Translator（VUI Labs，Apache-2.0 开源社区版）。本软件**没有复制 Luna 的源代码**，也没有整包使用其 Web 客户端、Go 后端或 macOS 客户端，只参考界面与交互设计；不使用 Luna 品牌或图标。
- **功能取舍**：Luna 中的视觉翻译、译音/声音克隆、账号/额度、会议房间/分享、直播字幕/OBS、热词等功能，本软件没有采用，因为当前的会议同传场景不需要。本软件聚焦系统音频/麦克风双路采集、实时转写与翻译、会话历史和悬浮字幕。

详细功能与限制见 [使用说明](使用说明.md)。

## 版本信息

当前版本：**1.0.0（build 100）**；发布日期：**2026-12-30**。

查看方式：

- 菜单栏：**凯总同传 → 版本信息…**
- 设置页顶部、设置 → 关于
- 主窗口左下角也会显示 `v1.0.0 · 2026-12-30`

## 安装

1. 在仓库的 **Releases** 下载 `SimInt-1.0.0-macOS-arm64.dmg`。
2. 打开 DMG，把「凯总同传.app」拖进 Applications。
3. 首次打开如被 macOS 拦截：
   - 系统设置 → 隐私与安全性 → 底部点「仍要打开」；或
   - 终端执行 `xattr -dr com.apple.quarantine "/Applications/凯总同传.app"`。
4. 首次使用麦克风、系统音频时按系统提示允许「麦克风」与「录屏与系统录音」。
5. 打开「设置 → API」，填入**你自己的**百炼 API Key，点「保存并应用」。

当前构建为 Apple Silicon（arm64）、macOS 14 或更新；未做 Apple Developer ID 公证，首次打开可能需要手动放行。

## API Key、费用与使用边界

- 仓库、DMG、ZIP 和 `.app` 均**不包含** API Key。
- Key 写入使用者本机的 Keychain，不同 Mac 各自独立。
- 也可以使用环境变量 `DASHSCOPE_API_KEY`（Keychain 中已有 Key 时优先使用 Keychain）。
- **本软件不售卖额度，不设官方账号、官方套餐、试用期、每日次数、每月时长或到期时间；没有“官方额度用完就停机”的限制。**
- 使用者只要准备自己的 API Key，就可以使用自己的 API 服务；费用、余额、并发和单模型限额由使用者自己的 API 账户决定，与项目维护者无关。
- 客户端每次会话保留一个 24 小时的本地安全预算（防止长时间忘记关闭），**不会自动停止、不会自动扣费**；结束本场后开新会话即可继续。这是本地保护，不是商业时长限制。

## 语言、模型与后续计划

- **当前语言**：仅支持 **中文 ↔ 英语**互译，自动判断方向；暂不支持其他语言。
- **当前默认模型**：`qwen-audio-3.1-asr-flash-streaming`（识别）+ `qwen-mt-flash`（翻译）。这组模型是经过多个候选模型对比测试后选定的，优先平衡中英互译的实时效率与准确率。
- **模型自定义**：当前设置页保留了识别模型、翻译模型和 Host 的高级覆盖字段，供兼容和调试使用；正式的「用户自定义模型」功能会在后续版本开放。
- **后续版本计划**：
  1. 增加用户自定义模型（在设置中选择/配置模型）；
  2. 逐步增加新的语言，先围绕中英之外的固定语种组合做支持。

## 隐私

- 不保存原始音频；会话历史只保存原文/译文文字。
- 历史目录：`~/Library/Application Support/凯总同传/sessions`。
- 音频与文字会发送到使用者在设置中指定的 API 服务（默认阿里云百炼）用于识别与翻译。
- 详见 [docs/PRIVACY.md](docs/PRIVACY.md)。

## 从源码构建

要求：macOS 14+、Apple Silicon、Xcode command line tools（`swiftc`）。

```bash
bash scripts/build.sh
bash scripts/package.sh
```

- `scripts/build.sh` 把 `app/`、`worker/`、`config/`、`vendor/python` 和许可文件放进 `build/SimIntMin.app`。
- 默认 ad-hoc 签名；如果已有自己的签名身份：

```bash
SIMINT_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" bash scripts/build.sh
```

- 构建前请确认没有把你的 Key 写进 `config/` 或环境变量之外的文件。
- 提交前运行 `bash scripts/check_no_secrets.sh`。

## 回归与自测

应用带有无设备的 self-test 入口（见 `app/Sources/*SelfTest.swift`）；例如窗口自测：

```bash
cp build/SimIntMin.app/Contents/MacOS/SimIntMin /tmp/SimIntMin-selftest
/tmp/SimIntMin-selftest --window-self-test --window-self-test-out /tmp/window_self_test.json
```

已知限制：内部历史版本中的 `--pipeline-self-test` 有一个 `manual_stop_missing_empty_final_row` 失败项，PCM 转换自测的部分历史 v13 基线需要额外配置；它们不影响日常同传功能。

## 已知限制

- 仅 Apple Silicon（arm64）；Intel Mac 不能直接运行。
- 未做 Apple Developer ID 公证，首次打开需要手动放行。
- 「对话」是近端麦克风 + 系统声音，不是双人同麦的声源分离。
- 外放防重复是半双工抑制：系统音频有声时近端麦克风暂停，因此远端说话期间的**同时发言**不会被近端采集。需要始终保留同时发言时，请使用耳机/耳麦并关闭外放防重复；只收远端时选「系统音频」。
- 当前仅支持中文 ↔ 英语互译，其他语言尚未开放。
- 没有热词/词典、译音、声音克隆、视觉翻译、会议房间、分享或 OBS 直播字幕。

## 许可与致谢

- 本项目代码以 **Apache License 2.0** 发布，见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。
- 界面与交互设计参考 [Luna Translator](https://github.com/VUILabsAI/Luna-Translator)（Apache-2.0）；第三方组件、Python/NumPy 许可与归属见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 和 `licenses/`。
- 本项目与 Luna Translator（VUI Labs）、阿里云百炼的官方无附属或背书关系。
- 应用名称和图标为本项目品牌素材；Apache-2.0 不附带商标授权。
