# 第三方许可与归属（Third-Party Notices）

## Luna Translator（VUI Labs / Luna 同传）

本项目的界面结构、交互流程与设置项设计参考了 VUI Labs 开源社区版 **Luna Translator**（Apache License 2.0）。

- 仓库：https://github.com/VUILabsAI/Luna-Translator
- Copyright 2026 VUILabsHub and contributors
- 许可：Apache License 2.0，许可全文见 `licenses/Luna-Translator-LICENSE.txt`，原项目 NOTICE 见 `licenses/Luna-Translator-NOTICE.txt`
- 本项目使用自有品牌「凯总同传」，不采用 Luna / Luna Translator 名称、图标或品牌素材，不接入 Luna 官方托管账号与官方额度。

本项目的客户端界面为原生 Swift/AppKit + SwiftUI 实现；未整包复制 Luna 的 Web 客户端、Go 后端或 macOS 客户端源代码。如后续直接借用其源代码或组件，须保留本说明、Apache-2.0 许可全文及原项目 NOTICE，并继续遵守品牌边界。

## Python 3.12

应用内嵌了一份可重定位的 CPython 3.12 运行时，仅用于本地 worker 进程。

- 项目：https://www.python.org/
- 许可：Python Software Foundation License Version 2
- 许可全文：`licenses/Python-3.12-LICENSE.txt`

## NumPy 2.6.0

应用内嵌 NumPy，用于 worker 的音频/数值处理。

- 项目：https://numpy.org/
- 许可：BSD-3-Clause（含其第三方组件许可）
- 许可文件：`licenses/NumPy-2.6-licenses/`

## 本项目

- 项目名称：凯总同传（SimInt）
- 项目代码许可：Apache License 2.0，见 `LICENSE` 与 `NOTICE`
- 应用图标为本项目自有素材，未使用 Luna 图标或品牌素材
- 本项目不包含、也不默认配置任何 API Key

## 其他

本应用另附 Luna Translator 的 Apache-2.0 许可与 NOTICE（见上）。打包时未包含 Luna 的模型权重、训练数据、推理服务或官方 API 密钥。
