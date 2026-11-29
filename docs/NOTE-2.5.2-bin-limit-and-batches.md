# 回收站满时的静默擦除，以及批量请求中途崩掉之后（2026-12-05）

**触发**：会话 `session-4eb348b8` 清理 `%TEMP%` 时的收尾报告（03:49–04:13）。四件事：

1. 两个改动快照目录被永久删除，工具报 `shell reported success but no Recycle Bin record
   appeared — erased permanently`；
2. 最后一批 334 个空目录里，161 个报入站、173 个报「没有记录」。Temp 里 334 个全不见了，
   回收站只涨了约 290 项——**两个方向都不准**；
3. 115 条路径的批次回了 `Nothing was deleted: no usable paths were provided`，实际删掉了 111 个；
4. 结果里同时出现「已永久擦除」和结尾那句「Items reported above are recoverable …
   they were not permanently erased」。

它自己的归因是「回收站超配额」：C: 配额 25.20 GB，当时占用 26.2 GB。

## 复现了什么

| 判断 | 做法 | 结果 |
| --- | --- | --- |
| `.Count` 崩 | `$f={…return $l.ToArray()}`；`$bad=$f`；`$bad.Count`（StrictMode） | `$bad` 是 `$null`，读 `.Count` 抛 `在此对象上找不到属性"Count"`。与报告里的错误串一字不差 |
| 空目录有没有 `$I` 记录 | 用真实桥回收一个空目录、一个带文件的目录，回收前后各列一次 `$I` | **两个都立刻有了记录**。空目录没有「无 payload 所以不留记录」这回事，173 条漏报是读得太早，不是形状问题 |
| 配额能不能读到 | `Get-CimInstance Win32_Volume -Filter "DriveLetter='C:'"` → DeviceID → `HKCU\…\BitBucket\Volume\{GUID}` | `MaxCapacity=25842`（MB）、`NukeOnDelete=0`；D: 49740、F: 765023。与报告里的 25.20 GB 吻合 |

脚本：`temp/probe-count-crash.ps1`、`temp/probe-empty-dir.mjs`、`temp/probe-quota.ps1`。

**没能重建的**：161/173/290 那三个数字。报告中途回收站被清空（04:13），跨这个边界的账面
对不上，两个方向的误差各自可能来自「读得太早」和「配额已满」，无法再分离。

## 改了什么

### 1. 配额满 / `NukeOnDelete`：调用前拒绝

`FOF_NOCONFIRMATION` 会让 Windows 自问自答「回收站已满，要永久删除吗」，答案是「是」；API 照样
返回 0。所以「调用后核对记录」只能在事后报告，要阻止就得在调用前判断。`Get-BinQuota` 读
`MaxCapacity`/`NukeOnDelete`，`Test-BinQuota` 与 `SHQueryRecycleBinW` 的当前占用比较，满就返回
拒绝文本、文件不动。每卷一次（`$script:QuotaByRoot` 缓存），不是每条路径一次——一次 CIM 查询
约几十毫秒，不能放进 300 条的循环里。

读不到配额时 `status='unknown'`，**不做任何推断**：猜「满了」会拒绝无害的删除，猜「没满」会
承诺一个不存在的回收。

### 2. `@($bad).Count`

`Get-NamesWin32CannotAddress` 以 `return $found.ToArray()` 结尾，空数组在 PowerShell 输出时被
展开成「什么都没有」，于是 `$bad` 是 `$null`。一个不含非法名字的目录走到 0x2 诊断时，整条回收
请求中止，只回 `{"error": …}`。改成 `$bad = @(…)`。

### 3. 桥的错误变成逐条失败

`recyclePaths` 原来只读 `response.recycled` / `response.failures`，把 `response.error` 丢了，
于是「桥中途崩了」呈现为「什么都没删」。新增 `bridgeFailures(response, paths)`：桥报过的保留，
**没报到的每条路径**各生成一条失败，带上桥自己的错误串，并说明「是否已回收未知，先查回收站」。
纯函数，可单测。

### 4. 事后核对最多读四次

`$I` 记录由 shell 在移动过程中写入，负载高时可能晚于调用返回。第一次没读到就再读三次
（120 ms 间隔），只有仍然没有才判为擦除。代价只在失败路径上付（约 360 ms）。

### 5. 结尾那句话不再与失败项矛盾

「Items reported above are recoverable …」现在只在「有东西入站」且「没有任何失败说它已消失」时
才打印。

## 已知未覆盖

单个条目大于该卷剩余容量时，shell 仍可能擦除（Windows 会问「这个文件太大」，`FOF_NOCONFIRMATION`
替用户答了「是」）。目录体积要遍历才能算，代价与收益不匹配；文件能读 `Length` 但只对文件生效，
会造成「文件拦、目录不拦」的不一致。因此不做预检，靠事后核对如实报告——这一条写进了
`SECURITY.md` 的覆盖边界。

## 测试

248 → 256：`proof.test.mjs` 增加「空非法名列表不崩」「满/未满/未知配额」「配额读取形状」三项；
`diagnosis.test.mjs` 增加「桥中途崩掉时逐条报告」与「结尾句不与擦除矛盾」两项。配额**拒绝分支**
没有现场触发（这台机器 C: 未满），只测了判定函数；拒绝文本本身按代码走查。
