# 工作树状态（2026-12-05）

发布状态：`dsh-delete-guard@2.5.2` 已在 npm（`latest`）、GitHub Release 与 tag `v2.5.2` 上，
tag 指向 `47ae13e`（main 此后只多了本文件的提交）。本文件只记**工作树里未提交的东西**，
以及它们为什么还没被处理。

## 未提交 ①：五份旧 review 被移进 `docs/archive/`

`git status` 显示 5 个删除（`docs/*`）＋ 5 个未跟踪（`docs/archive/*`），同名同内容：

| 文件 |
| --- |
| `GPT review.md`、`GROK review.md`、`Gemini review.html` |
| `ORIGINAL INTENT BEFORE BUILD.txt`、`REVIEW-TRIAGE-2026-11-26.md` |

副本与 `HEAD:docs/*` 的内容一致（其中两处只差 CRLF，即工作副本的行尾形式），所以是**移动**，不是改写。
仓库里没有任何文档仍按旧路径引用它们，因此这个移动没有留下断链。

**来源未查明。** 本机全部 5,947 个会话日志里，没有任何一次工具调用把这五个文件移进 `docs/archive`
（唯一的 docs 移动是 2026-11-25 把另外两个文件移进 `temp\review-archive\`），也没有 `write`/`edit`
在这里创建过副本。也就是说它发生在这套工具之外。**不要把它当成某个人已经同意的重排，也不要当作
待办自行提交或还原。**

## 未提交 ②：两份 2.5.0 时期的外部 review

`docs/GPT 2.5.0 review.txt`、`docs/dsh_delete_guard_v2_5_0 reivew.html`——它们是对 2.5.0 的评审材料，
未跟踪。**提交并 push 会让它们出现在公开仓库里**，这一步要单独决定，不能随别的整理一起带上去。

## 为什么没有顺手提交

未跟踪的副本很脆弱：一次 `git clean -fd` 会直接抹掉 `docs/archive/` 下的五个副本，一次
`git checkout -- .` 会恢复五个原文件而留下重复内容。但提交会把一份没有主人的重排写进历史，
而 push 还会把两份未经审阅的 review 公开。两件事都不该在没人要求时做。

## 决定之后

- **保留这套布局**：`git add -A docs`，一次提交即可；`docs/` 不进 tarball，与发布无关。
- **恢复原状**：`git checkout -- docs/`（恢复五个原文件），再用 `file_trash` 收掉 `docs/archive/` 下那五个副本。
- 无论走哪条，处理完删掉本文件——它是状态记录，不是规范。
