# Precache 预编译判定实验报告（2026-12-18）

> 目的：为 `docs/PRECOMP-BREAKTHROUGH-ROADMAP.md` 中的 P1（跨机预编译制品）与 P5（zygote/进程镜像）提供“继续 / 改道 / 止损”的实测依据。
> 环境：
> - Windows 11 / Rakudo Star **2026.11** / MoarVM 2026.11（本机）
> - WSL2 Fedora Linux 45 / Rakudo **2026.06** / MoarVM 2026.06
> 实验脚本/临时产物位于 `%TEMP%\opencode\precomp-exp`、`%TEMP%\opencode\zygote_probe*.raku`，未入库。
> 状态同步（2026-12-18）：本报告结论已同步到 [`PRECOMP-BREAKTHROUGH-ROADMAP.md`](PRECOMP-BREAKTHROUGH-ROADMAP.md) 的“实施状态”块与方向总表（P1 受阻、P5 止损；P2 最小版与 P3 基础+增强已落地，版本至 Precache 0.14.0）。

---

## 0. 结论摘要

| 实验 | 结论 | 对路线图的影响 |
|---|---|---|
| **V1 `.precomp` 跨路径可重定位性** | ❌ **不可直接重定位**：precomp 文件内嵌绝对源文件路径；A 路径编译后拷贝到 B 路径，Rakudo 判定失效并在 B 重新编译（生成新 precomp 文件，旧文件闲置） | P1「直接分发 bundle」不成立；需先解决路径重定位（上游相对化/RFC，或安装后重建）；同时需复核 RakuPM `generate-bundle` 临时目录编译→rename 的 precomp 是否在最终路径真正命中 |
| **V2 确定性/可复现** | ⚠️ **同路径同版本可复现**（删除缓存后重编字节完全一致）；**不同路径不可复现**（同大小但 76 字节差异：头部摘要 + 嵌入绝对路径） | 远端制品可复现的前提是统一安装路径；或上游去路径化 |
| **V3 POSIX fork zygote** | ⚠️ **单纯 fork+退出安全（50/50 轮通过）；fork 后子进程 EVAL 可跑通 ~30–40ms/次，但连续 6–11 轮出现间歇挂死** | 用户态 naive zygote **不可产品化**；需 MoarVM 层 atfork/线程静默支持，或转向 heap snapshot RFC |

---

## 1. V1：`.precomp` 跨路径可重定位性

### 1.1 方法

1. 在 Windows 临时目录建立项目 A：
   - `A/lib/Foo.rakumod`：`unit module Foo; our sub greet($name) is export { "hello $name" } our sub answer() is export { 42 }`
   - `A/main.raku`：`use lib 'lib'; use Foo; say Foo::greet('world'); say Foo::answer();`
2. 在 A 目录运行 `raku main.raku`（`RAKUDO_MODULE_DEBUG=1`），生成 `A/lib/.precomp/...`。
3. 检查 `.precomp` 内字节内容。
4. 整目录复制 A → B（不同绝对路径），在 B 运行 `raku main.raku`（`RAKUDO_MODULE_DEBUG=1`），观察日志与新生成文件。

### 1.2 结果

- A 生成的 precomp 数据文件（5345 字节）中存在明文绝对路径：

```text
C:\Users\Administrator\AppData\Local\Temp\opencode\precomp-exp\A\lib\Foo.rakumod (Foo)
```

- `.repo-id` 文件 40 字节十六进制（A 下为 `37F2ACA555371D268D07811AF1CF71208C01F67B`）。
- 复制到 B 后运行，`RAKUDO_MODULE_DEBUG=1` 日志：

```text
Precompiling .\lib\Foo.rakumod into ...\precomp-exp\B\lib\.precomp\362F...\9F\9F0D4A210D66BC452B2C44CEF567B44F53F112F5.bc
Precompiled .\lib\Foo.rakumod into ...\9F0D....bc
```

- B 的 `.precomp` 中**新增**了 `9F0D4A21...` 数据文件（5345 字节），A 复制来的 `949449AD...` 文件仍然存在但未被命中；`.precomp` 子目录哈希（`362F704E...`）相同，但数据文件哈希变了（绝对路径参与标识/校验）。
- 运行输出正确（`hello world` / `42`），但代价是重新编译。

### 1.3 结论与影响

1. **Rakudo 2026.11 的 precomp 是按绝对源路径绑定的**：换路径 → 重新 precompile。
2. P1 的“CI 构建 bundle → 用户机直接铺开”若直接搬运 `.precomp`，会 miss 并触发本地重编；快照的 `path_key` 约束在 precomp 层同样成立。
3. **需要复核 RakuPM `generate-bundle`**：当前实现是在 `<target>/precomp/<tag>/.tmp-.../precomp/lib` 下编译，再 rename 到最终 bundle 目录 `<target>/precomp/<tag>/<pkg>-<ver>-<src8>/`。按本实验，临时目录路径与最终路径不同，bundle 内 `.precomp` 的源路径指向临时目录 → 最终路径使用时可能 miss/重编。建议立刻在 RakuPM 加一个“最终路径使用 bundle 时检查 `Loading precompiled` 命中”的 e2e 断言；若确认 miss，则必须在最终路径编译（先占位最终路径或编译后重定位）。
4. 真正的 P1（Raku Wheel）需要以下之一：
   - 上游支持 precomp 路径相对化 / relocation（最小 RFC：以 `RAKULIB` 或 bundle include 根为基准存相对路径与 repo-id）；
   - 安装后重定位/重写（脆弱，不推荐作为主方案）；
   - 只在固定路径（如统一 `C:\rakuish` 挂载点）分发，作为过渡方案。
5. V1 不阻塞 P2（X-Ray）、P3（事件调度）、P4（自动 profile）；P1 从“直接分发”改为“需上游协作/路径统一”的架构。

---

## 2. V2：产物确定性/可复现

### 2.1 方法

- 不同路径：在 `C1/lib/Foo.rakumod` 与 `C2/lib/Foo.rakumod` 写入完全相同源码，各运行 `raku -Ilib -e 'use Foo; say Foo::answer()'`，比较生成的 precomp 数据文件（排除 `.lock`/`.repo-id`/`CACHEDIR.TAG`）。
- 同路径重编：在 C1 删除 `lib/.precomp`，等待 2 秒后再编译一次，比较 SHA256。

### 2.2 结果

| 场景 | 文件大小 | 差异 | 结论 |
|---|---|---|---|
| 不同路径 C1 vs C2 | 5345 vs 5345 | SHA256 不同；**76 字节不同**；首差异在文件头 40 字符十六进制摘要处，以及嵌入的 `C1`/`C2` 绝对路径 | 路径敏感 |
| 同路径重编（间隔 2s） | 5345 | SHA256 完全一致：`FBA48AA880305A3941181E79D0B4A3DE0E89FCAE24CC28CE66B75BE2FF292D57` | 同路径、同源码、同编译器下**字节级确定**（无时间戳噪声） |

### 2.3 结论

- “同路径确定、跨路径不确定”——确定性本身不是问题，**路径是唯一的非确定来源**；解决路径相对化后，P1 的可复现/去重（bundle_id）就成立。
- 如果短期走“统一路径”方案，可以基于内容摘要做跨机 cache（同路径、同 Rakudo/Moar、同源码）；否则不做远端制品。

---

## 3. V3：POSIX fork zygote 原型

### 3.1 环境

- WSL2 Fedora Linux 45；Rakudo v2026.06；MoarVM 2026.06；NativeCall 调 `libc.so.6` 的 `fork`/`_exit`/`waitpid`/`getpid`。

### 3.2 原型与结果

| 探测 | 行为 | 结果 |
|---|---|---|
| Probe 2/8 | 父进程 `fork()`；子进程立即 `_exit(0)`；父 `waitpid` | **50/50 轮全部成功**，无挂死 |
| Probe 5 | fork 后子进程 `spurt` 写文件 + `EVAL('1 + 1')` + `_exit(0)` | 成功，父子通信正常，单轮约 **16ms** |
| Probe 7 | 加载后预热 EVAL 一次；循环 fork → 子 EVAL（小型循环）→ `_exit(0)` → 父 `waitpid` | 第 1–11 轮成功（约 **30–40ms/轮**），**第 12 轮挂死**（timeout） |
| Probe 6 | 类似 Probe 7，另加子进程 `spurt` 写结果、父读取 | 第 1–6 轮成功（约 **31–42ms/轮**），**第 7 轮挂死**（timeout） |

- 挂死表现为父进程 `waitpid` 不返回（或子进程卡在 EVAL/退出路径），进程被 `timeout` 杀死；不是偶发一次，而是可重复出现（6 轮 / 11 轮 / 12 轮均复现）。
- 父进程 RSS 稳定在 ~200 MB（预热后 193→200 MB，后续轮次不增长，说明 COW/内存无泄漏迹象）。
- 子进程执行结果正确（如 `200010010` = `1*10 + 1..20000 项和`）。

### 3.3 分析

- 单纯 fork+exit 是安全的；**问题出在 fork 后在子进程内执行 Raku 代码（EVAL）**：MoarVM 运行时存在后台线程/锁（GC、spesh、事件循环等），fork 只复制调用线程，子进程继承到被其他线程持有的锁/状态时可能间歇死锁。这是 POSIX fork 与多线程 VM 的经典问题。
- 因此：
  - **不建议**在 Precache 里直接上用户态 `fork` zygote 产品化；
  - 若要走 zygote，需要 MoarVM 提供安全的 at-fork 协调（例如 fork 前停止其他线程/释放锁、子进程重建线程状态），属于上游协作项；
  - 替代长期方向仍是 MoarVM heap/startup snapshot（无多线程 fork 问题，但序列化对象图工作量大），或继续现有的 spawn/预热 worker 模式。

---

## 4. 对路线图的修正建议

1. **P1（Raku Wheel）**：从“直接分发”改为“先解决路径相对化”：
   - 立刻复核 RakuPM `generate-bundle` 的最终路径 precomp 命中情况（见 §1.3-3）；
   - 短期只能做同路径键的 CI/本机快照（已有 Snapshot 能力）；
   - 中期给 Rakudo 提 precomp 相对化 RFC/补丁，或接受“统一安装路径”约束做受限远端 cache。
2. **P5（zygote）**：用户态 fork 原型**判定为不可直接产品化**；保留为“需上游 atfork 支持”的研究项；不建议继续投入工程实现。
3. **不受影响的优先项**：
   - P2 预编译 X-Ray（只读日志/元数据，无路径/fork 依赖）；
   - P3 事件驱动调度（基于现有 precomp 机制与 daemon）；
   - Prof 的 `top/alloc/gc/osr` 已落地（见 Prof 0.1.0），下一步 `diff/check`、`record`、`startup`。
4. 建议把本报告的结论同步进 `docs/PRECOMP-BREAKTHROUGH-ROADMAP.md` 的 P1/P5 状态（本报告作为附件，不改原路线图正文亦可）。

---

## 5. 实验 6（P4）：Reku `reach --profile-suggest` 对真实包的 argv/分支形态闭包

> 工具：Reku 1.19.0（`reach --profile-suggest`，eager/lazy 闭包；`reku lazy` codemod）+ Precache 0.17.0 `precache-suggest`（`t/18-suggest.rakutest` 94 断言通过；Reku `t/29-lazy-codemod.rakutest` 76 断言通过）。

### 5.1 实测结果（Reku 1.19.0 复测：eager/lazy 拆分）

| 包 / 入口 | provides | 完整可达 | eager preload | lazy 模块 | lazy_requires | confidence | unresolved | `precache-suggest` |
|---|---:|---:|---:|---:|---:|---|---|---|
| Rakuish `bin/rakuish` | 106 | 99 | **1** | 98 | 170 | `static-incomplete` | `lib/Rakuish/Doc.rakumod:1436` 动态 `require ::($name)` | `ok=true`，`preload_shared=preload_union=1`，带 lazy warning；`write_ready=false` |
| raku-pm `bin/raku-pm.raku` | 44 | 43 | **15** | 28 | 14 | `static-incomplete` | `lib/RakuPM/HTTP.rakumod:92` 动态 `require ::($name)` | 同上（仅草稿，不自动写 META6） |

初测（Reku 1.17.0，整文件闭包）：Rakuish preload=99/106、raku-pm preload=43/44，无法区分启动 eager 加载与运行期 lazy require。

### 5.2 结论

1. **argv/分支细化落地**：Reach 现在沿 AST 祖先链区分 eager（顶层 `use` / 顶层或 BEGIN/CHECK/INIT 相位 `require`）与 lazy（routine/block 内 `require`），并记录 `lazy_requires.routine`。`profile-suggest`/`precache-suggest` 的 `preload` 只使用 eager 闭包；实测 Rakuish preload 99→**1**、raku-pm 43→**15**，说明大部分模块实际是运行期 lazy 分支加载。
2. **延迟加载 codemod 落地**：`reku lazy` 对“顶层 use + 模块无导出/无编译期副作用 + 仅 routine body 限定调用”的安全形态自动移除 use 并在 routine 开头插入 `require`（子进程 Parse 验证）；导出/类型引用/顶层引用/BEGIN 等只给 review 原因。写后 stdout/stderr/exit 与直跑一致（t/29 覆盖）。
3. **confidence 纪律仍生效**：两包各有 1 处动态 `require`，整体仍为 `static-incomplete`，因此 `meta6_draft.write_ready=false`，不会自动写 META6；lazy/eager 拆分只作建议与 argv 分支依据。
4. 剩余：`raku-pm precomp plan` 消费建议、一键写 META6（需作者补 adapter/handler）、Precache 侧自动化差分基准（耗时/加载模块数对比）与复杂导出的手工迁移模板。
