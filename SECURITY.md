# 安全与 API Key

## 报告问题

如果你发现 API Key 泄漏、权限绕过或其他安全问题，请不要在公开 Issue 中贴出 Key 或完整日志。请通过仓库的 Security Advisory（私密报告）联系维护者；在确认修复前不要公开利用细节。

## API Key 约定

- 本仓库和发布包**不包含任何 API Key**。
- 每个使用者使用自己的阿里云百炼（DashScope）API Key。
- 应用把 Key 保存在本机 Keychain；也可以使用环境变量 `DASHSCOPE_API_KEY`，由使用者自行设置。
- `config/bailian-local.json` 只保存模型、Host 等非敏感配置，不保存 Key。
- 提交前请运行 `bash scripts/check_no_secrets.sh`。CI 也会运行同一检查。

## 数据路径

- 会话历史只保存原文/译文文字，不保存原始音频。
- 音频会发送到使用者在设置中填写的 API 服务（默认阿里云百炼）。
- 本项目不提供官方账号、官方额度或托管服务器。
