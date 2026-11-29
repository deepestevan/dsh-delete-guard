# 发布步骤

发布走 CI：本地打 tag → 在 GitHub 建 Release → `.github/workflows/publish.yml` 用 OIDC 发布到
npm，并生成 provenance。**没有 `NPM_TOKEN`**，本地也不需要 npm 登录。

## 前提（一次性，已完成）

- 包在 npm 上已存在，且绑定了 trusted publisher（npmjs.com → 包 → Settings → Trusted publishing，
  仓库 `deepestevan/dsh-delete-guard`、workflow `publish.yml`）。绑定之后每一次发布都走这条 CI 路径，
  不要在没有新 Release 的情况下手工 `npm publish`——那会绕过 provenance，且需要长期令牌。
- 工作流本身要求 `id-token: write`，并在发布前 `npm install -g npm@latest`（Node 22 自带的 npm 10
  还不支持 OIDC 发布）。两项都在 `publish.yml` 里。

## 步骤

1. **升版本**：`package.json` 的 `version`；`CHANGELOG.md` 加一节，一节对应一个发布版本
   （结构见 `AGENTS.md` §6.6.7），日期用打包当天。
2. **跑测试**：`node test/run-all.mjs` 全绿。`test/` 不进 tarball，装完无法现测。
3. **打包装配试用**：`pnpm pack --pack-destination <temp/pack>`，按 `AGENTS.md` §3 装进本机
   profile（`remove` / `add` 分两次调用），用一条能区分版本的命令确认宿主真的加载了新代码。
4. **提交并推送 main**：`git push origin main`。推送不是发布。
5. **打 tag 并推**：`git tag v<版本> && git push origin v<版本>`。
6. **建 Release**：在 GitHub 上以该 tag 建 Release（标题 `v<版本>`，说明取 CHANGELOG 该节），
   **发布 Release 这个动作才触发工作流**。
7. **看工作流**：`gh run list --workflow publish.yml`，确认 success 且日志里有 provenance 生成。
8. **核 npm**：`npm view dsh-delete-guard version` 与 `npm view dsh-delete-guard dist-tags`。
   刚发布时 registry 要一两分钟才刷新（页面可能显示 "being processed"），别急着判断失败。
9. **核 tarball**：`npm pack dsh-delete-guard@<版本> --dry-run` 的文件清单应与本地
   `package.json` 的 `files` 一致——`test/`、`docs/`、`temp/` 不应出现在里面。

## 不要做的

- 不要只推 tag 不建 Release：工作流只监听 `release: published`（另有 `workflow_dispatch` 可手动补跑）。
- 不要为了修一个小问题重新发同一个版本号：`npm` 不接受同版本覆盖，只能发新版本。
- 不要在没有 Release 的情况下手工 `npm publish`：会绕过 OIDC 与 provenance。
