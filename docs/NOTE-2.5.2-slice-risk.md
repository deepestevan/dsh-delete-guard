# 2.5.2：切片规则里「写」的含义（2026-11-28）

**触发**：一次真实运行被拒（知识库改稿，会话日志里可查原文，`temp/blocked-20261128.txt`）：

```
$f="\\DESKTOP-…\Share\knowledge_base\…\第22次-…-v5.md"
Copy-Item -LiteralPath $f -Destination "$f.bak-…" -Force
& python.exe -c @"  …改三处锚点…  "@
$ln=(Select-String -Path $f -Pattern '^### P21' -Encoding UTF8).LineNumber
Get-Content $f | Select-Object -Skip ($ln+2) -First 5 | ForEach-Object { …只打印… }
& python.exe -X utf8 check_draft_meta.py "$f" 2>&1 | Select-Object -Last 1
```

拒绝理由说 `$ln` 的切片端点没检查 `$null`、而"同一条命令写了文件"。逐条拆开验证：
删掉 `Copy-Item` 那行就放行；只留显示管道也放行；`2>&1` 与 Python 段与此无关。也就是说
判定由「一个只用于显示的切片」+「另一条语句里的备份复制」凑成。

## 规则担心的危险，在这一例里不存在（实测 pwsh）

| 写法 | `$ln = $null` 时 | 静默毁内容 |
| --- | --- | --- |
| `$a[0..($ln-2)]`（数组下标） | `1,10,9` —— 首元素 + 末两个 | **会**（2026-11-14 事故原形） |
| `Select-Object -Skip ($ln+2)` | `-Skip 2` —— 少跳两行 | 不会 |
| `Select-Object -First ($ln-1)` | 参数校验报错 | 不会，且写根本不执行 |
| `Select-Object -Last ($ln-1)` | 参数校验报错 | 不会 |
| `'abcdef'.Substring(0, $ln-1)` | 报错 | 不会 |

`Set-Content $f (… -First ($i-1))` 在报错后文件仍是原样（32 字节）：参数校验失败让整个
子表达式不产出值，`Set-Content` 没有被调用。所以计数参数的危害不是回绕，而是
`+n` 把窗口悄悄挪位——那仍需要它的结果落到写上。

## 缺陷位置

`lib/rewrite-guard.js` 的 `uncheckedSlice()` 原判据是：

```js
const writes = statements.some((statement) => writtenTargets(statement).some(…));
if (!writes) return undefined;
```

**「这条命令里有写」**，不是**「这个写会收到切片的值」**。于是两条互不相干的语句各提供半个
证据。这与 2.5.1 修的 git 规则、以及删除操作数的分支歧义是同一类：一条语句的证据给另一条
语句定罪。

## 改法：三种「够得着」的写才算

| 链 | 例子 |
| --- | --- |
| 同一条语句 | `Set-Content $f $l[0..($idx-2)]` |
| 同一个管道 | `$l[0..($idx-2)] \| Set-Content $f`；`$head = $L \| Select-Object -First ($i-1)` |
| 切片赋过的变量 | `$keep=$l[0..($idx-2)]; Set-Content $out $keep`；`$out += $l[0..($idx-2)]` |
| 跨行 `@( … )` 里的切片 | `$sum=@(` … `$L[0..($i-2)]` … `)` 后写 `$sum` |

实现：`shell-text.js` 新增 `splitPipelines()`（同一套 lexer，`|` 不再当分隔符），
`splitStatementsDetailed(command, { keepPipes })` 是它的底层参数；`rewrite-guard.js` 用
「管道单元」判定写是否在切片的数据流上，并用括号平衡处理跨行赋值。
数组下标与计数参数两种形态都走同一判据。

## 测量

**106,854 条会话命令**（6,143 个会话，`temp/extract-commands.mjs` 抽取），对比两个基线：

| 基线 | freed | 新拒 | 改标签 |
| --- | --- | --- | --- |
| 2.5.1（`git worktree add temp/wt-251 5a84d5b`） | 28 | 0 | 30（slice-risk → in-place-rewrite） |
| 2.5.2 收窄后、引号修复前（`fe4d061`，`temp/wt-252a`） | **0** | 0 | 0 |

抽读的 3 条 freed（全文人工核对）：ryusei 的两表比对（只打印）、`dsh --dump-config` 写临时
文件后翻行、`gh api | Set-Content` 写新文件后翻行——都没有让切片值进入任何写。

## 顺带修掉：引号里的 `>` 不是重定向

`writtenTargets()` 原来按 token 的**文本**判断重定向，于是 `-Pattern 'a>b'` 与 `> b` 长得一样。
ryusei 那条命令里 `-match "^$_`t[^`t]*[&%$<>@]"` 的正则文本就贡献了一个假目标 `@]`，
"命令里有写"因此成立。收窄之后这个假写仍能命中同一条管道里的切片，实测：

```
Get-Content $f | Select-String -Pattern 'a>b' | Select-Object -Skip ($ln+2) -First 3
```
→ 拒绝（`Select-String` 是读命令，`a>b` 只是搜索模式）。

改法：token 现在带两份文本——原样一份，另一份把**引号内的字符全部替换成 NUL**（`masked`）。
判断"这个 token 里有没有 shell 语法"的规则读第二份，取目标时用同样的下标从第一份切。
`argumentsOf()` 仍按文本处理操作数（引号里的路径本来就是值），所以 `Set-Content "路径"` 不受影响。

顺带显式排除 `2>&1` / `*>&2` 这类流合并：它们此前只是被 `&` 分隔符"碰巧"挡住。

## 引号修复的效果（同一份语料）

上表的第二个基线（`fe4d061`，2.5.2 收窄后、引号修复前）与现在比：freed 0、新拒 0、改标签 0。
也就是说这份语料里没有"引号内 `>` 与切片同管道"的实例，该形状是我手工构造并现场触发的。
所以它是正确性修复，不是误报量修复——如实记在这里。

**6,000 条固定样本**：deny 44 → 43（pwsh）/ 43 → 42（bash），两处都是切片收窄的贡献。

## 已知未覆盖

`$keep = New-Object List; foreach (…) { $keep.Add($l[0..($i-2)]) }; Set-Content $f $keep`
这种"用 `.Add()` 拼起来再写"的链没有建模；实测样本里没有，且这类命令读的是同一个文件，
通常先被读改写规则接住。
