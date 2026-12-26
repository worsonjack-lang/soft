# Codex 云端归档技能

这个技能会列出 Codex 云端归档会话的标题和完整 ID，等你确认后逐条删除，再按原 ID 复查。

## 安装

以下命令适用于 macOS 的 Zsh 或 Bash。需要 Python 3.9 或更新版本、支持 HTTP/2 的 `curl`，以及已用 ChatGPT 账号登录并在本机保存登录文件的 Codex。

```bash
git clone --depth 1 https://github.com/worsonjack-lang/soft.git
cd soft

skill_path="${CODEX_HOME:-$HOME/.codex}/skills/codex-cloud-archive"
if [ -e "$skill_path" ] || [ -L "$skill_path" ]; then
  printf '技能目录已存在：%s\n' "$skill_path"
else
  mkdir -p "$(dirname "$skill_path")" &&
    cp -R skills/codex-cloud-archive "$skill_path"
fi
```

## 使用

1. 在新的 Codex 会话里说「删云端归档」，或输入 `用 $codex-cloud-archive 查询云端归档`。
2. 核对列出的标题和完整 ID，再回复「删除第 2 条」之类的明确选择。回复「全部删除」只确认刚列出的条目。
3. 等待按 ID 逐条删除和复查结果。操作范围仅限你确认的云端归档 ID。

已实测的逐条删除路径适用于由本人创建且服务端允许删除的 UUID 云端会话。旧版 `task_e_…` 会话会单独列出，删除方式需另外核对。 [技能说明](SKILL.md)
