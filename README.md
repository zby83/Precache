# Precache

**当前版本：0.24.0**（以 `META6.json` 为唯一事实来源）

> **Raku 预编译兜底工具集**：聚焦「预编译缓存健康」——预热（warm）、预编译计划（plan）、快照（snapshot）、诊断（doctor/explain）、建议（suggest）、差分基准（diff/bench）。它不承诺「让每次 raku 启动变快」的常驻加速层；那部分（daemon/worker/shim）经实测（见 `docs/STARTUP-AB-EVIDENCE.md`）对「每次新进程短命令」反而是负优化，已降级为可选实验，不作为默认入口。

**范围**：面向 precomp 缓存的生命周期与健康——**Raku 程序预编译的兜底工具**，不是运行时代理。任何「预编译缓存为什么没命中 / 该怎么预热 / 快照怎么备份」都归它管。

Precache 是**工具集**，不是运行时层。它不拦截 `raku` 调用（除非显式启用实验性 daemon）；工具本身失败绝不拖慢或阻断正常跑程序——这一条继承原 G5 硬约束（透明降级直跑）。

完整设计见 [`docs/DESIGN.md`](docs/DESIGN.md)（v0.1 草案 + 范围补注，870 行）。

**工具链手册**：[Raku 工具链使用手册](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)（Datum 仓维护；把 Datum / Rakuish / RakuBench / Prof / Precache / raku-pm / Reku 七仓串成一套工具链，Precache 篇见第 7 节）。

## 状态（v0.24.0：收窄为预编译兜底工具集）

| 项 | 状态 |
| :--- | :--- |
| **定位收窄（v0.24.0）** | ✅ 从「通用加速层」收窄为「预编译兜底工具集」：预热/计划/快照/诊断/建议/差分基准为主；daemon/worker/shim 常驻加速经 A/B 实测对「每次新进程短命令」是负优化（`docs/STARTUP-AB-EVIDENCE.md`），降级为可选实验，不作默认入口（`bin/precache` 保留其 status/version/exec/run 工具功能） |
| 工具链手册入口（v0.23.1） | ✅ README / HANDOFF 指向 Datum 仓维护的《[Raku 工具链使用手册](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)》（7 仓协作，Precache 篇见第 7 节）；`t/30-version-guard.rakutest` 守卫 META6 / README / HANDOFF / Changes / roadmap 版本与入口一致 |
| 设计文档 | ✅ `docs/DESIGN.md`（从侧栏文档原样入库 + 范围补注） |
| `Precache::Proto` 帧编解码 | ✅ 4 字节大端长度 + UTF-8 JSON；半包/粘包/上限 + `FrameReader` |
| `Precache::Paths` 磁盘布局 | ✅ `~/.precache`，`PRECACHE_HOME` 可覆盖 |
| 隔离分级调度 + 超时强杀 | ✅ M2：shared / recycled / isolated 三档（auto 静态筛查）+ 超时 exit 124 |
| `Precache::Shim` + `bin/precache` | ✅ M1：`precache -e '<code>'` → daemon → worker；失败透明降级 |
| `bin/precache-daemon.raku` | ✅ M1：单实例 / runtime.json / hello 校验 / 起 worker / 串行转发 |
| `bin/precache-worker.raku` | ✅ M1：常驻 Raku 进程，EVAL + 捕获 $*OUT/$*ERR |
| `precache-doctor` | ✅ M5 完整版：无参全检查项盘点 / `--why` 确定归因 / `--gc` 快照清理；含 M6 preload 段 |
| 蓝绿轮换 + RSS 观测 | ✅ M3：请求数阈值（PRECACHE_MAX_REQUESTS）或 RSS 阈值（PRECACHE_MAX_RSS_MB）触发后台预热、下一请求切换；`Precache::Proc::rss-mb`（Windows tasklist / Linux `/proc` / POSIX `ps`） |
| 缓存快照 | ✅ M4：`Precache::Snapshot` + `bin/precache-snapshot`（create / restore / list / gc；内容摘要 + 路径键 + 版本 三键匹配才铺开） |
| 预加载管线（M6 消费侧） | ✅ `Precache::Preload`：env(`PRECACHE_PRELOAD`) > `precache.json` preload > `reach`（调 `reku reach`）> RakuPM manifest 四源；`confidence != certain` 退化全量；worker 起时 `require` 预加载；doctor / status op 展示 |
| RakuPM manifest + `run --manifest`（v0.9.0） | ✅ `Precache::Manifest` 校验（平台五键/tag、`bundle_id` 复算、provides.precomp 文件、bundle 目录 tag）；`precache run --manifest <path> -- <entry> [args...]` → daemon `run-manifest` op；worker 带 `-I<include>` + preload CSV，cwd/stdin/exit 语义一致；校验失败/daemon 不在透明直跑且不重复副作用；status/doctor 展示 `bundles`（bundle_id/package/platform/preload/hits/failures） |
| 语义 profile + `precache exec`（v0.10.0） | ✅ `Precache::Manifest` 校验/匹配 `profiles`（声明式 `match.argv`、`{bind}`、adapter 必须在 provides、profiles 纳入 bundle_id）；新增 `Precache::ProfileWorker`（bootstrap 编译期 `use <adapter>` 绑定 handler，结构化 fallback / out+err+exit）；daemon `profile-exec` 常驻 worker 池/超时/清理；`precache exec --manifest <path> --direct <entry> -- <argv...>` 命中走语义 worker，未命中/失败/adapter fallback 只直跑一次（G5）；status/doctor/metrics 展示 `profile_workers`/hits/failures/last_reason |
| 预编译 X-Ray（v0.11.0，P2） | ✅ `Precache::XRay` + `bin/precache-xray`：解析 `RAKUDO_MODULE_DEBUG` 的 `Loading precompiled`/`Precompiling`/`try-load source at` 事件与计数、top 源；消费 Prof startup JSON（`--startup-json` 或经 `--compile-profile` 调 `prof startup`）；hints（全命中健康/命中+重编/现场 precompile/无反序列化提示）；`--json` schema `precache-xray-1`；仅依赖 JSON::Fast，不硬依赖 Prof |
| 事件驱动预热调度（v0.12.0，P3 MVP） | ✅ `Precache::Warm` + `bin/precache-warm`：扫描项目 `lib/` 模块及 `use/require` 依赖 → 反向依赖传递闭包（拓扑顺序，依赖先行）；按内容 hash 判定变更模块；`--once`/`--watch`、`--dry-run`、`--status`、`--json`（schema `precache-warm-1`）；状态写 `PRECACHE_HOME/warm-state.json`（失败模块不推进 hash 下次重试；dry-run 不写状态） |
| P3 集成（v0.13.0） | ✅ daemon 集成：`PRECACHE_WARM_ROOT` 非空时主循环按 `PRECACHE_WARM_INTERVAL_S`（默认 5s）后台触发 `precache-warm --once`（单任务不重叠、不阻塞主循环）；`status` op 增加 `warm` 段（enabled/root/interval_s/running/state_file/status/last）；`doctor check` 增加 `warm:` 行（root/gen/files/last_plan done/failed；未启用明确提示） |
| P3 增强（v0.14.0） | ✅ worker 联动：预热 done>0（且存在 preload/worker）时触发 `start-rotation()` 蓝绿轮换，下次请求使用加载新 precomp 的 worker；status.warm 增加 `refresh_count`/`last_refresh_at`；✅ 文件轮询：`Precache::Warm::file-stamp`（mtime+size）与 `stamp-diff`，daemon 无变化跳过 spawn（generation 不增长），`watch-warm` 去抖 + 变化才运行（CLI `--debounce`/`--max-ticks`）；✅ 依赖图：`scan-project` 优先调 `reku deps --json`（`PRECACHE_REKU` / 兄弟目录 Reku / 回退内部 use/require），返回 `deps_source` |
| CLI 版本参数（v0.15.0） | ✅ Tier 0 本地短路：`precache --version` / `-V` / `-v` / `version` 直接读 `META6.json` 打印 `precache <版本>`，不进 daemon、不受 `PRECACHE_DISABLE` 影响；安装态回退 distribution 元数据 |
| `precache status`（v0.19.0） | ✅ 独立状态子命令：`precache status [--json]` 直连 daemon `status` op（不降级直跑、不写 metrics）；`--json` schema `precache-status-1`（契约 envelope + `running`/`reason`/`home`/`metrics` 摘要，运行中含 `pid`/`port`/`uptime_s`/`worker`/`served`/`degraded`/`preload`/`bundles`/`warm`）；daemon 未运行 exit 1 + `running=false` + `reason`（`no_runtime`/`connect_failed`/...）；`t/20-status.rakutest` 57 断言 |
| 统一 JSON 契约（v0.18.0） | ✅ `Precache::Contract`：`precache-xray` / `precache-warm` / `precache-suggest` / `precache-doctor` 的 `--json` 输出统一附加 `schema_version: 1`、`tool: {name: "Precache", version}`、`ok`（保留既有 `schema` 名/字段）；`Precache::Metrics::append` 每行附加 `schema: "precache/metrics-event"`、`schema_version: 1`；`precache-doctor --json` 新增结构化 `check`/`--why`/`--gc`（`schema=precache-doctor-1`）；`t/19-contract.rakutest` 102 断言 |
| P3 余项（v0.21.0） | ✅ 真 OS 文件监听：`Precache::Watch`（Windows `ReadDirectoryChangesW` + `OVERLAPPED`、Linux `inotify` + `poll(2)`、`poll` 兜底与 `fallback_reason`；`watch-start/watch-next/watch-drain/watch-stop/watch-once`）；✅ 更多事件源：`Precache::Events`（git `.git/HEAD` 符号引用解析/loose refs/`packed-refs`/`index`、锁文件 `raku-pm.lock`/`META6.lock`/`precomp-manifest.json`/`precache.json`、RakuPM 状态目录 install/upgrade、Rakudo/Moar/VM 版本串；`event-stamps`/`event-diff`，schema `precache-events-1`）；✅ 接入 Watch/Warm：`Warm::source-stamp`/`source-diff`、`watch-warm` 默认消费事件源（lockfile/git/RakuPM 变化触发预热、runtime 版本变化 `force-all` 全量重热）、`watch-once events=True` 返回 `event_diff`；CLI `precache-warm --events/--no-events/--rakupm-home`；`t/25` 38 断言、`t/26` 51 断言 |
| P3 C2 收尾（v0.22.0） | ✅ 新增 `Precache::Schedule`：`CancelToken`（线程安全取消令牌）、`event-priority`/`module-priorities`（事件类型 + 模块热度/被依赖数优先级）、`TaskQueue`（同 key 合并、运行中重复入队合并为一次 pending 重跑、优先级+入队序调度、依赖先行、按传递闭包资源避让（共享依赖不并行）、排队取消/`cancel-all`、`stats` 队列深度/进行中/完成/合并/峰值并行/ETA（基于已完成样本，无样本不报））；`run-warm` 新增 `--parallel` 语义（多 worker 并行，`Proc::Async` 可取消并回收子进程）、`cancel-token`/`heat`/`event-reasons`/`base-priority`/`on-progress`，结果与 `warm-status` 暴露 `queue`/`last_queue`；`watch-warm` 去抖窗口内合并重复变化（`merged`/`stats<coalesced_windows>`）且支持并行/取消/优先级；CLI `precache-warm --parallel/--priority/--heat/--cancel-file` + SIGINT 取消；daemon `PRECACHE_WARM_PARALLEL`/`PRECACHE_WARM_PRIORITY`；修复 daemon 轮询 `source-stamp` 传参与 `scan-project` 合并内部/`reku` 依赖；`t/27-warm-schedule.rakutest` 114 断言 |
| P4 余项 C3（v0.23.0） | ✅ 一键落盘：`Precache::ApplyDraft` + `precache-suggest --write`（默认 dry-run；`write_ready`/路径安全/adapter/META6/provides 冲突保护；`--force`；备份+原子写；META6 合并保留作者字段；`apply_draft` 状态与字段）；自动差分基准：`Precache::DiffBench` + `bin/precache-diff`（stdout/stderr/exit 字节等价 + median/p95 耗时 + RAKUDO_MODULE_DEBUG 模块加载数对比，`--assert`/`--redact`/`--json` schema `precache-diffbench-1`）；只读消费 `raku-pm precomp plan` v1：`Precache::PrecompPlan` + `bin/precache-plan`（校验 schema/version/writes 为空/未知字段、`invocation`、`--file` 离线或调 raku-pm、schema `precache-plan-1`）；`t/28` 126 断言 |
| Worker profile C4（v0.23.0） | ✅ daemon `--profile-out=DIR` / `PRECACHE_PROFILE_OUT` 显式开启；`profile-collect`（别名 `worker-profile`）拉起独立短命 `raku --profile` worker，`runs` 次 eval 后 `shutdown` 优雅退出落盘（.sql / .mvmheap）；与常驻 worker 隔离、超时/失败只杀专用进程、服务保持；`status.worker_profile`；CLI `bin/precache-profile`（JSON schema `precache-worker-profile-1`、直跑回退 `direct_fallback`）；worker 支持 `shutdown` + profile 元数据；契约 `docs/WORKER-PROFILE-CONTRACT.md`；`t/29` 78 断言；不改 Prof |
| P4 自动 profile 建议（v0.16.0 → v0.20.0） | ✅ `Precache::Suggest` + `bin/precache-suggest`：消费 Reku `reach --profile-suggest`（`reku-profile-suggest-1`；v0.17.0 起消费 eager/lazy 闭包与 `lazy_requires`/`routine`），支持多入口（`--entry` 可重复，省略自动取 META6 `bin`）、shared/union 闭包合并、重模块聚合诊断（含 `eager`/`eager_in`）、`raku-pm.precache` META6 草稿（`write_ready` 仅 confidence=certain）；v0.20.0 起 `profiles_draft` 自动生成可执行 profile 绑定（`bindings`/`profiles` + 项目本地 adapter 模块源码，handler 按 `req<direct>` 执行入口并返回结构化 `out/err/exit`；`meta6_draft` 自动带 `provides` 与 `profiles`）；输出 `lazy_reachable_modules`/`lazy_requires`（聚合带 entry）与 lazy warning，preload 仅覆盖 eager 闭包；`--json` schema `precache-suggest-1`、`--limit`；Reku 缺失/失败透明 `ok=false`（不硬依赖）；`t/18-suggest.rakutest` 94 断言、`t/21-suggest-bindings.rakutest` 33 断言 |

## 快速开始（预编译兜底工具）

```bash
cd C:/Users/Administrator/Precache

# 1) 预热：扫描 lib/ + 依赖闭包 → 拓扑 → 内容 hash 变更 → 预编译（dry-run 不写状态）
raku -Ilib bin/precache-warm --root="C:/Users/Administrator/Datum" --once --dry-run --json

# 2) 只读消费 raku-pm 的 precomp plan（它不写盘）
raku -Ilib bin/precache-plan --file=plan.json --json

# 3) 快照：把当前 precomp 缓存快照/还原（内容摘要 + 路径键 + 版本三键匹配）
raku -Ilib bin/precache-snapshot create
raku -Ilib bin/precache-snapshot list
raku -Ilib bin/precache-snapshot gc --keep=3 --max-mb=100

# 4) 诊断：precomp 为什么没命中 / 整体健康 / 归因
raku -Ilib bin/precache-doctor.raku --json
raku -Ilib bin/precache-explain.raku --module-log=module.log --json

# 5) A/B 差分基准：同一命令 base / new 对比耗时与模块加载数
raku -Ilib bin/precache-diff --base='raku -e "say 1"' --new='raku-pm run ... -- "say 1"' --samples=5 --json
```

实验性 daemon/shim 仍在源码树（`bin/precache-daemon.raku` / `bin/precache` / `bin/precache-worker.raku`）并保留在 META6 bin（含 `status`/`version`/`exec`/`run` 工具功能，供 rakuish 实验接入与 plan/suggest 配套运行），但**不作默认入口、不代表对外加速承诺**；项目主路径是上面的工具命令。

## 架构

**主路径（工具集）**：

```
precache-warm / -plan / -snapshot / -doctor / -explain / -suggest / -diff / -bench
        │  各自独立 CLI，只读写 precomp 缓存 / raku-pm plan / 项目 lib
        ▼
   precomp 缓存 / precomp-manifest.json / warm-state.json / 快照目录
```

**实验路径（常驻加速，不作为默认入口）**：

```
调用方 → precache-client（Raku shim，~300ms）→ precache-daemon（调度/路由/超时）
                                                          └→ precache-worker A/B（蓝绿轮换，常驻预加载目标模块）
```

A/B 实测结论：对「每次新进程短命令」，shim 自身启动（~300ms）+ daemon 往返盖过了省下的编译成本，**净慢 ~1.5 倍**（`docs/STARTUP-AB-EVIDENCE.md`）。因此常驻路径仅保留研究用途。

## 里程碑（设计文档 §13）

| 里程碑 | 内容 | 验收线 |
| :--- | :--- | :--- |
| **M1 骨架** | client + daemon + 单 worker(shared) + eval 协议 | ✅ 完成：`precache -e '1+1'` 热请求中位 368 ms（shim 自身 Raku 启动占大头；rakuish -e 基线 1193 ms） |
| M2 隔离分级 | 三档判定 + isolated 执行 + 超时强杀 | ✅ 完成：t/06-m2 13 断言（isolated 不泄漏 / recycled 轮换 / 超时 exit 124 → 恢复） |
| M3 蓝绿轮换 | worker 轮换 + 内存封顶 | ✅ 完成：t/07-m3 10 断言（阈值=3 触发轮换→新 worker 状态清空→连续 10 次跨多次轮换全成功；RSS 走 tasklist 可观测） |
| M4 缓存快照 | 快照生成/铺开/GC + 后台预热 | ✅ 完成：t/08-snapshot 24 断言（create/restore 往返/内容变了不匹配/gc keep）；快照铺开机制就绪，真实 152 s 重建未在本轮测；后台预热未接 daemon |
| M5 诊断 | doctor 全部检查项 + `--why` 归因 | ✅ 完成：t/09-m5 40 断言（10 种降级场景准确归因）；十套 192 断言 |
| M6 减重（外部） | 消费 Reku 分区清单 / 源码 Tier 1 落地 | ✅ 完成：消费侧（Reku 1.4.0 `reku reach` + `Precache::Preload` 预加载，t/11 33 断言）；rakuish 侧 Tier 1 快路径已落地（`Rakuish::Tier1`，`-e '1+1'` 本地模块 22→3 ≤12，rakuish `t/125-tier1.t` 守卫）；M6 三块收官 |

M1–M5 完全在 Precache 范围内；**M6 是外部依赖项**（Reku + 源码重构），单独排期。

> **v0.24.0 定位注记**：上表 M1–M6 是「常驻加速层」历史里程碑（全部完成）；但 A/B 实测证明该形态对「每次新进程短命令」是负优化，因此 v0.24.0 起 **Precache 收窄为预编译兜底工具集**——上表里程碑的代码仍保留（含 30 套测试），作为工具的保障网与实验路径，不再作为项目对外的核心承诺。

## 目录

```
Precache/
├── bin/precache                  shim 主命令（实验路径；含 status/version/exec/run 工具功能）
├── bin/precache-daemon.raku      daemon（实验路径；不在 META6 bin 安装面）
├── bin/precache-worker.raku      worker（实验路径；不在 META6 bin 安装面）
├── bin/precache-doctor.raku      诊断/运维（check / --why / --gc / --precomp）【主路径】
├── bin/precache-explain.raku     逐条解释 precomp 失效原因【主路径】
├── bin/precache-snapshot         precomp 快照 CLI（create/restore/list/gc）【主路径】
├── bin/precache-warm             预热调度（依赖闭包拓扑 + 内容 hash）【主路径】
├── bin/precache-plan             只读消费 raku-pm precomp plan【主路径】
├── bin/precache-suggest          P4 profile/preload 建议（消费 Reku）【主路径】
├── bin/precache-diff             A/B 差分基准（stdout 等价 + 耗时对比）【主路径】
├── bin/precache-bench            基准采样 + CI 门禁【主路径】
├── bin/precache-profile          worker profile 采集（--direct 可不连 daemon）【主路径】
├── lib/Precache/
│   ├── Proto.rakumod             帧编解码 + FrameReader（实验路径）
│   ├── Paths.rakumod             ~/.precache 布局 + PRECACHE_HOME
│   ├── Isolation.rakumod         隔离分级静态筛查（shared/recycled/isolated）
│   ├── Shim.rakumod              shim 实现（TCP 往返 + 降级）
│   ├── Proc.rakumod              rss-mb（tasklist 解析）
│   ├── Snapshot.rakumod          precomp 快照（create/restore/list/gc）
│   └── Suggest.rakumod           P4 profile/preload 建议（消费 Reku，不硬依赖）
├── t/01-proto … 30-version-guard 三十套（断言数见 Changes 各版条目）
└── docs/
    ├── DESIGN.md                 设计文档 v0.1（权威）
    ├── HANDOFF.md                交接：现状 / 各版记录 / 未决问题
    ├── STARTUP-AB-EVIDENCE.md    启动优化 A/B 证据（定位收窄依据）
    └── WORKER-PROFILE-CONTRACT.md  worker profile 契约（C4）
```

## 开发

```bash
# 跑单套测试
C:/rakudo/bin/raku.exe -Ilib t/01-proto.rakutest

# 全量
for f in t/[0-9]*.rakutest; do C:/rakudo/bin/raku.exe -Ilib "$f"; done

# doctor 冒烟（不碰真实 ~/.precache）
PRECACHE_HOME=$TMPDIR/pc-demo C:/rakudo/bin/raku.exe -Ilib bin/precache-doctor.raku
```

## 相关项目

- [Rakuish](../rakuish) — 首个接入用例（`bin/rakuish`，Raku REPL/脚本入口；实测基准来自它）
- [Reku](../Reku) — 静态工具集；给 Precache 提供符号级可达集分区清单（M6 外部依赖，非硬依赖）
- [Datum](../Datum) — 工具链编排；维护《[Raku 工具链使用手册](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)》（七仓协作，Precache 篇见第 7 节）

## 许可

MIT（见 `LICENSE`）。
