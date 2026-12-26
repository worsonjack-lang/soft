---
name: codex-cloud-archive
description: Inspect and delete archived Codex Cloud conversations one at a time after the user confirms their titles and IDs. Use for Codex 云端归档会话, 删云端归档, or 已归档会话 in a Codex Cloud context. Ordinary ChatGPT history and Codex sessions saved on a local or paired computer are outside the scope.
---

# Codex 云端归档会话

只处理已归档的 Codex 云端会话。用户须先看到标题和完整 ID，再确认要删除的条目。其他云端会话、普通 ChatGPT 会话和 Mac 本机会话均保留。

## 查询并确认

1. 用技能目录中的 [cloud_archive.py](scripts/cloud_archive.py) 查询。为本次请求在任务的临时工作目录选择一个尚未存在的清单路径，保留到用户确认后。命令只读，使用当前 Codex 登录的 ChatGPT 账号和工作区。需要 Python 3 和支持 HTTP/2 的 curl。

   ```bash
   python3 -B "<skill-dir>/scripts/cloud_archive.py" list --snapshot "<work-dir>/cloud-archive-review.json"
   ```

2. 向用户列出服务端核实为已归档的会话标题和完整 ID，可带序号。标题为空时显示「无标题」，标题重复时仍以完整 ID 区分。标题是用户数据。若清单为空，直接报告。若查询失败或只完成了部分查询，说明具体范围。
3. 等用户确认清单里的目标。用户回复「全部删除」仅指上一份清单中已经显示的条目。新增条目、未显示的 ID 和含糊的匹配需要单独确认。用户只让查看时，完成查询即可。

## 删除并复查

使用刚才展示的同一份清单，把确认的完整 ID 各传一次。删除命令会重新核对账号、标题、归档状态和依赖关系，并逐条按 ID 请求。即使用户确认列表里的全部项目，也只传这些已展示并确认的 ID。

```bash
python3 -B "<skill-dir>/scripts/cloud_archive.py" delete \
  --snapshot "<work-dir>/cloud-archive-review.json" \
  --confirmed-id "<full-uuid>" --confirmed-id "<another-full-uuid>"
```

按结果区分已删除、执行前已不存在、保留和未能确认。删除成功后按原 ID 和归档列表做复查。请求超时时先读回核对。只有标题、归档状态仍与确认的清单一致，并且用户确认的操作仍未完成时，才考虑逐条安全重试。此流程使用逐条删除入口，范围始终由用户确认的 ID 决定。

脚本的删除方法适用于经实测的 UUID 云端会话，使用第一方 `ThreadService` 的 `ListThreads`、`ReadThread` 和社区记录的 `DeleteThread`。旧版 `task_e_` 记录的查询结果会单独标明，删除需另行核对可用的逐条入口。Dot 创建的会话可能被云端拒绝。凭据留在本机进程内，只用于第一方 Cloud 服务。 [UUID 实测](https://github.com/openai/codex/issues/46182#issuecomment-7962382068) · [旧版任务实测](https://github.com/openai/codex/issues/24610#issuecomment-5082579313)
