# rc.3 核验记录：2 个测试文件 import 的宿主路径没了（2026-12-18）

> 背景：DSH 升级到 `0.3.0-rc.3` 后对本插件做核验（`node test\run-all.mjs`）。
> 结论：**运行期正常；失败的是两个测试文件的 import 路径 —— rc.3 把 `dsh-tools/lib/types/json-schema.js` 删了（只剩 `.d.ts`/`.js.map`）。**
> 影响范围仅测试：插件 `lib/` 不 import 它。

## 1. 测试结果（rc.3）

```
node test\run-all.mjs  →  exit 1
  14 个测试文件，240 pass / 2 fail（都是文件级 import 失败，0 条断言失败）
  ✖ test/registration.test.mjs   ERR_MODULE_NOT_FOUND
  ✖ test/host-schema.test.mjs    ERR_MODULE_NOT_FOUND
```

```
Error [ERR_MODULE_NOT_FOUND]: Cannot find module
  C:\Users\Deepe\AppData\Roaming\npm\node_modules\@deepseek-ai\dsh\node_modules\@deepseek-ai\dsh-tools\lib\types\json-schema.js
```

其余 12 个测试文件（guard / holes / move-guard / e2e / cross-shell / diagnosis / proof / escapes / kind-matrix / paths-shape / …）全过。

## 2. 原因

rc.3 的 `dsh-tools/lib/types/` 目录里：

- `json-schema.d.ts` ✅、`json-schema.d.ts.map` ✅、`json-schema.js.map` ✅
- **`json-schema.js` ❌ 不存在**

但功能还在：`validateJsonSchemaValue` 与 `assertSupportedJsonSchema` 仍从 `dsh-tools/lib/index.js` 公开导出（rc.3 `dsh-tools/lib/index.js` 的 export 块里有 `validateJsonSchemaValue`、`assertSupportedJsonSchema`、`assertObjectJsonSchema`；`dsh-tools/package.json` 的 `exports["."]` → `./lib/index.js`）。

## 3. 两处要改的 import

| 文件 | 行 | 现在 | 改成 |
|---|---|---|---|
| `test/registration.test.mjs` | L21-23 | `await import(pathToFileURL(\`${DSH_MODULES}/dsh-tools/lib/types/json-schema.js\`).href)` | 从 `dsh-tools/lib/index.js` 取 `validateJsonSchemaValue`（或 `import(\`${DSH_MODULES}/dsh-tools/lib/index.js\`)`） |
| `test/host-schema.test.mjs` | L22 / L27 | 已 import 了 `hostTools = await importHost('dsh-tools/lib/index.js')`（L22），又单独去 import 不存在的 `lib/types/json-schema.js`（L27） | 删掉 L27，改为 `const { validateJsonSchemaValue } = hostTools;` |

（`host-schema.test.mjs` 的 L25 注释里提到的 `assertSupportedJsonSchema` 也同在上面导出的 `hostTools` 里。）

## 4. 运行期证据（插件本身没坏）

- 活宿主系统提示里仍有 delete-guard 段：**1,045 字**（`persona-toggle` status 的 `stats.lastSections` 里 `delete-guard:1045`）。
- 本会话工具表有 `file_trash`、`trash_status`。
- 其余 12 个测试文件（含 e2e 真移文件、UNC 暂存、cross-shell）全过。
- dump-config 有 `- id: delete-guard`（`config.enabled: true`），无 disabled。

## 5. 复现

```powershell
cd F:\Workspace\projects\dsh-plugin-dev\dsh-recycle-bin-guard
node test\run-all.mjs
# 单独看两个失败文件：
node --test test\registration.test.mjs
node --test test\host-schema.test.mjs
```

## 6. 处置（2026-12-18）

两处 import 已改，`node test\run-all.mjs` 14 个文件 **259 项全绿**：

- `test/registration.test.mjs`：`validateJsonSchemaValue` 改从 `dsh-tools/lib/index.js` 导入；
- `test/host-schema.test.mjs`：删掉单独那次 `lib/types/json-schema.js` 导入，改为
  `const { validateJsonSchemaValue } = hostTools;`（`hostTools` 本来就 import 了 `lib/index.js`）。

`lib/` 未改。宿主 0.3.0-rc.3 的 `dsh-tools/lib/index.js` 仍导出 `validateJsonSchemaValue` /
`assertSupportedJsonSchema` / `assertObjectJsonSchema`（读该文件的 export 块确认）；`tools/pre-execute`
的 waterfall 也在（`shared-DQyaYz78.js:1461`），入参仍是 `(exec, next)`，插件读的 `exec.name`、
`exec.arguments` 与 `exec.agent.session.header.cwd` 均在。活宿主探针 `Remove-Item <不存在的文件>`
仍被拦。记入 2.5.3 的 CHANGELOG。

