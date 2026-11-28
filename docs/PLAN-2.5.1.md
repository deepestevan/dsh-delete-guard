# 2.5.1 计划（2026-11-28）

**来源**：`docs/GPT 2.5.0 review.txt`、`docs/dsh_delete_guard_v2_5_0 reivew.html`。两份都按提示读作
警醒，不当权威——每一条都在 2.5.0 的工作树上重测过，结论见下表。真问题集中在三处，其中两处是
我在 2.4.5/2.5.0 引入的**新误拦**，优先级高于任何放宽。

## 1. 核对结果

| review 的说法 | 实测（2.5.0 工作树） | 判定 |
| --- | --- | --- |
| `git worktree remove --force` 未覆盖 | `git worktree remove --force C:\ws\branch` → `allow`；`git worktree remove` → `allow`；`git worktree list` → `allow`（对照，应为 allow） | **成立，P1** |
| Git 规则把字符串里的字样当命令 | `Write-Output 'git clean -fd'` → `deny/delete`；`Set-Content guide.md 'Use git clean -fd …'` → `deny/delete`；`echo "[git clean -fd] is refused"` → `deny/delete` | **成立，P1（本插件引入的误拦）** |
| here-doc 分隔符含连字符时不被遮蔽 | `cat <<'END-OF-TEXT' > guide.md … git clean -fd … END-OF-TEXT` → `deny/delete` | **成立，P1（同一类）** |
| 回收站只验 `$I`、不验 `$R`；2 秒窗口可能误认旧记录 | `Find-RecycleRecord` 只返回 `$I` 路径，不检查配对的 `$R`；窗口是 `UtcNow.AddSeconds(-2)`，按时间而非"新增记录"判定 | **成立，P1** |
| `cat /dev/null > f`、`printf '' > f`、`echo -n > f` 未拦 | 三条全部 `allow` | **成立，P2** |
| 分支内赋值让字面量解析选错值 | `if ($c) { $p='C:\Windows\a.txt' } else { $p='b.txt' }; Remove-Item $p` → `rewrite/delete`，目标只给了 `b.txt`（取到后一条赋值）；顺序赋值 `$p='a.txt'; $p='C:\Windows\x.txt'` 仍正确判成 forbidden-target | **成立，P1（会指错目标）** |
| `sed -i` 仍强制编码 | `sed -i "s/a/b/g" f.txt` → `allow` | **不成立**：2.4.5 起有界 `s///` 已放行；review 未跟上 |
| 默认分支 README 仍是 v2.4.4 | `raw.githubusercontent.com/…/main/README.md` 与 `…/v2.5.0/README.md` 都是 `#v2.5.0` | **不成立** |
| `cordis.patch.yml` 未列新配置键 | 文件只列到 `blockTruncatingWrites` | **成立，P3（配置可发现性）** |
| `/tmp` 建议映射到 `$env:TEMP` | 现状拒绝并给出 `cygpath -w` | **不采纳**：MSYS 的 `/tmp` 落在哪随安装而变，映射是猜；`cygpath -w` 是精确的 |
| slice-risk 只在"目标被读/已存在"时触发 | 现状对任何写入都触发 | **不采纳（本轮）**：设计记录 §6 已按 6,000 条样本否决过一次，review 没有新证据；作为配置项留给用户 |

## 2. 要改的（按优先级）

### P1-1 Git 规则改按程序位置判

**问题**：`gitDestroysWorktree` 用 `\bgit\b([^\n;&|]*)` 在整条 statement 上找，于是引号里的字符串、
文档正文、commit 消息都算执行。2.4.5 引入 Git 规则时没有这一层，2.5.0 只补了 here-doc 截断。

**做法**：先复用现有的程序位置解析（`commandWord` / `wipeProgramIn` 的 launcher 思路）确认这条语句
执行的程序确实是 `git`（含 `cmd /c git …`、`Start-Sleep`… 之类的 launcher 前缀），再解析子命令。
引号内出现 `git clean -fd` 不再命中。

**顺带**：`maskHereDocs` 的分隔符放宽到 `[-\w]+`（`<<'END-OF-TEXT'`）。

**测试**：三个误拦形态必须 allow；`git clean -fd`、`git rm x`、`git reset --hard`、
`cmd /c git clean -fd` 仍 deny；`echo 'git clean -fd'` allow 而 `git clean -fd` deny 成对。

### P1-2 `git worktree remove` 与同族

**做法**：`git worktree remove`（含 `-f` / `--force`）一律拒绝，理由说明它删的是带 Git 元数据的工作树，
不能只把目录送进回收站。顺带评估 `git stash drop` / `git stash clear`（丢弃已保存的改动，同属"删掉
只有一份的内容"）——这两个建议同批处理，理由与 worktree 不同（stash 有 reflog 兜底一段时间），
**列为可选**，由维护者定。

**预筛选**：`MAY_TOUCH_FILES` 的 git 分支加上 `worktree`、`stash`（若采纳）。

**测试**：`git worktree remove --force <dir>` deny；`git worktree list` allow；`git worktree add` allow。

### P1-3 回收证明：新记录 + `$R`

**做法**：桥接在调用前记录该卷 `$Recycle.Bin\*\ ` 下 `$I*` 的文件名集合；调用成功后要求
**出现一个此前不存在的 `$I`**，且其记录的原始路径与目标一致，且配对 `$R`（同目录、同序号）存在、
类型匹配（文件/目录）。任何一步不成立就按"没有产生可恢复记录"报告失败。
固定 2 秒窗口去掉。

**代价**：每次回收多列一次目录（几十微秒到几毫秒）＋一次 `$R` 存在性检查。可接受。

**测试**：真回收仍 `found`；把 `$R` 删掉后同一路径再回收一次，必须报失败（用临时目录构造）；
同一路径连续两次回收（第二次在窗口内）不得复用第一次的记录。

### P1-4 字面量解析遇分支即放弃

**做法**：某变量在命令里出现多于一次赋值、且其中至少一次位于花括号块内（分支/循环体）时，
该变量不再解析为字面量，删除操作数退回 `opaque`（拒绝，不给出可能错误的目标）。
顶层顺序重绑（`$p='a'; …; $p='b'`）仍按语句索引解析——那是线性的，正确。

**测试**：if/else 两分支赋值 → `opaque`；顺序重绑 → 按最后一条判（现状保持）；
`foreach` 数组展开不受影响。

### P2-1 明确零输出的写入

**做法**：在 `emptyWrite` 增加一组"可证明零输出"的形态（只认字面，不分析管道）：
`cat /dev/null > f`、`printf '' > f`、`echo -n > f`、`type nul > f`（cmd）、`> f < /dev/null`。
其余写入不动。

**测试**：三条 deny + 对照 `cat something > f`、`echo hi > f` allow。

### P3-1 配置可发现性

`cordis.patch.yml` 补上 `blockInPlaceRewrite`、`blockUncheckedSliceWrite`、`blockEmptyWrites`
（默认 `true`），并留一行注释说明旧键 `blockTruncatingWrites` 仍兼容。

### P2-2 UNC staging 删前复检（可选）

复制完成后、删除共享原件之前，再走一次 `walkTree` 与快照比对；不一致则保留原件并报失败。
内容哈希仍不做（O(size) 与收益不匹配，已在 `SECURITY.md` 写明）。这一项与 reviewer 的建议一致，
但成本低、收益有限，是否进 2.5.1 由维护者定。

## 3. 不做

| 项 | 原因 |
| --- | --- |
| PowerShell AST | 每条命令 spawn 一次 pwsh（~300 ms），与 `pre-execute` 的成本冲突；已在设计文档记录 |
| `/tmp` → `$env:TEMP` 映射 | 映射依赖 MSYS 安装位置，猜错就删错；现状给 `cygpath -w` 是精确路径 |
| slice-risk 收窄 | 6,000 条样本里没有"切片写进全新文件"的误拒；该规则在替跨命令形态兜底 |
| 扩大拦截面 | 两份 review 都不建议；本轮只修误拦与证明缺口 |

## 4. 验收

- 形态门：`Write-Output 'git clean -fd'` 系列必须 allow，且 `git clean -fd` 系列必须 deny（成对用例）。
- 回收证明：`$R` 缺失、记录非新增两种情形必须报失败。
- 6,000 条样本：deny 44 → 目标 ≤ 40（本轮主要是减少误拦），且不得出现新的 deny 类别。
- 全量测试：235 → 预计 245 上下；`node test/run-all.mjs` 全绿；三份 README 结构一致。
- 发布：版本 2.5.1，走 Release → `publish.yml`（OIDC），不需要本地 token。

## 5. 顺序

1. P1-1（Git 程序位置 + here-doc 分隔符）——误拦，最影响日常。
2. P1-2（worktree remove）。
3. P1-3（回收证明）——动桥接，单独提交、单独跑 e2e。
4. P1-4（分支歧义）。
5. P2-1（零输出写入）、P3-1（配置键）。
6. P2-2 视维护者意见。
