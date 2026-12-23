# HANDOFF —— Precache 交接

**当前版本：0.24.0** · 2026-12-23

**工具链手册**：[Raku 工具链使用手册](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)（Datum 仓维护；Datum / Rakuish / RakuBench / Prof / Precache / raku-pm / Reku 七仓协作，Precache 篇见第 7 节）

## v0.24.0 / 定位收窄：预编译兜底工具集（2026-12-23）

- **背景**：`docs/STARTUP-AB-EVIDENCE.md` 的 A/B 实测（2026-12-23）证明——对「每次新进程跑短 `-e`」形态，Raku shim 自身启动 ~300ms + daemon 往返**净慢 ~1.5 倍**（base 200.9ms vs new 497.3ms）；输出等价性 ✅。即「常驻加速层」对最普遍的短命令形态是负优化；Robert 拍板收窄。
- **定位**：v0.24.0 起 Precache = **Raku 预编译兜底工具集**（预热 warm / 计划 plan / 快照 snapshot / 诊断 doctor/explain / 建议 suggest / 差分基准 diff/bench），面向 precomp 缓存生命周期与健康，非常驻运行时代理。
- **变更**：
  - META6.json：description 改为「Raku 预编译兜底工具集…」；version → 0.24.0。**bin/provides 不动**（daemon/worker 本来就不在 META6 bin；`bin/precache` 保留——它是 status/version/exec/run 的载体，rakuish 实验接入依赖它）。
  - README：顶部定位 / 状态表收窄条目 / 快速开始改为工具用法 / 架构分主路径与实验路径 / 目录标注【主路径】/ 里程碑加定位注记。
  - DESIGN.md：新增「范围收窄补注（2026-12-23）」。
  - roadmap：实施状态更新（P2/P3/P4 定位为工具能力；P6 原生薄 shim 已随定位一起淡出——不再需要「让 shim 变快」）。
  - Datum 仓 `docs/TOOLCHAIN-MANUAL.md` Precache 篇同步收窄定位（Datum main 分支，见 Datum 仓 commit）。
- **代码不变**：daemon/worker/shim 保留（实验路径 + 30 套测试全绿是保障网），只是不再是对外承诺。
- 版本同步：META6.json / README / Changes / HANDOFF / roadmap → 0.24.0。测试：`t/30-version-guard.rakutest` 15 断言 + 全量 30 套回归全绿。

## v0.23.1 / 文档：README / HANDOFF 加入工具链手册入口（2026-12-22）

- **工具链手册入口**：README（顶部「工具链手册」行、状态表「工具链手册入口」行、「相关项目」Datum 条目）与本文顶部指向 Datum 仓维护的
  [`docs/TOOLCHAIN-MANUAL.md`](https://gitee.com/skyter10086/datum/blob/main/docs/TOOLCHAIN-MANUAL.md)（七仓协作手册；Precache 篇见第 7 节）。
- **README 过时信息修正**：`bin/precache-doctor.raku` 去掉「骨架版」（M5 起已是完整版 check/--why/--gc）；
  目录里测试套数「八套 135 断言」→ 当前三十套（`t/01-proto` … `t/30-version-guard`，断言数见 Changes 各版）；
  M6 里程碑行更新为 ✅ 完成（rakuish 侧 `Rakuish::Tier1` 已落地，`-e '1+1'` 本地模块 22→3，rakuish `t/125-tier1.t` 守卫）；
  DESIGN 行数 868 → 870（含范围补注）。
- **版本守卫**：新增 `t/30-version-guard.rakutest`（15 断言）—— META6 `version` 必须等于 README / HANDOFF「当前版本」、
  README 状态标题、roadmap 实施状态与 Changes 顶部条目；README / HANDOFF 必须含手册链接；README 不得残留过期套数/骨架版/Tier 1 未做字样。
- **版本同步**：META6.json / README / Changes / HANDOFF / roadmap → 0.23.1（无功能变更；未 push、未打 tag、未发版）。
- 测试：`t/30-version-guard.rakutest` 15 断言 + 全量 30 套回归全绿。

## v0.23.0 / Wave 2：C3 P4 余项 + C4 受控 worker profile（2026-12-22）

- **C3（P4 余项）**：
  - 一键落盘：新增 `Precache::ApplyDraft`（`apply-suggestion`/`merge-meta6`）。`precache-suggest` 默认只返回 `apply_draft` 规划（`would_write`），**绝不写盘**；只有显式 `--write` 才写 adapter 源文件并合并 META6。保护：`write_ready`（confidence=certain）、路径安全（拒绝绝对/`..`/`META6.json`）、adapter 已存在且内容不同拒绝、META6 缺失/非法拒绝、provides 冲突拒绝；`--force` 才突破；写前备份 `<file>.precache.bak`，临时文件+rename 原子写；合并保留已有 entry/mode/未知字段/已有 provides/profiles，补缺失 preload/profiles；`apply_draft` 含 `status`/`reason`/`changed_fields`/`preserved_fields`/`backups`；CLI `--write` 被拒 exit 1、`--no-backup`。
  - 自动差分基准：新增 `Precache::DiffBench` + `bin/precache-diff`（`--base=CMD --new=CMD`，引号分割；warmup+采样；stdout/stderr/exit 字节等价 + median/p95/min/mean + delta_ms/pct/speedup；独立 `RAKUDO_MODULE_DEBUG` 统计 `module_files`/`load_events`；`--assert`、`--max-regression-pct`、`--improvement-pct`、`--redact`、`--json` schema `precache-diffbench-1`）。
  - 只读消费 `raku-pm precomp plan` v1：新增 `Precache::PrecompPlan` + `bin/precache-plan`（校验 schema/version/必填类型；`writes` 非空 → `valid=false,error=writes_non_empty`；未知字段 `ignored_fields`；`suggestions`/`next_step`/`invocation`；`--file=PLAN.json` 离线或调 `raku-pm precomp plan <root> --json [--from-suggest]` via `--raku-pm`/`PRECACHE_RAKU_PM`；schema `precache-plan-1`；不改 raku-pm）。
  - 测试：`t/28-p4-apply-diff-plan.rakutest` 126 断言（含端到端 project 扫描→建议→写入→差分对比与 fake raku-pm 只读验证）。
- **C4（Worker profile，Precache 侧）**：
  - 契约：`docs/WORKER-PROFILE-CONTRACT.md`（开启方式、CLI/协议取数、请求/回执字段、采集窗口、失败回退、可运行集成测试示例、给 AI-Prof 的说明）。
  - daemon：显式 `--profile-out=DIR` / `PRECACHE_PROFILE_OUT=DIR` 开启（默认关闭）；新增 op `profile-collect`（别名 `worker-profile`）；每次采集独立拉起 `raku --profile=FILE` 短命专用 worker（`instrumented` .sql / `heap` .mvmheap），执行 `runs` 次 eval 后 `shutdown` 优雅退出落盘；独立监听端口，与常驻 worker 隔离；`target=resident` → `unsupported/attach_unsupported`；超时/握手失败/死亡只杀专用 worker，服务继续；`status.worker_profile`（enabled/out_dir/collected/last/schema）；回执 schema `precache-worker-profile-1`。
  - worker：支持 `shutdown` op（回 `shutdown-ack` 后正常退出）与 hello 中 profile 元数据。
  - CLI：`bin/precache-profile`（`-e/--file --runs --kind --out --timeout-ms --hello-timeout-ms --no-preload --direct --json --redact`；daemon 不可用/disabled 回退本地直跑 `mode=direct_fallback` + `fallback_from`；退出码 0/1/2）。
  - 测试：`t/29-worker-profile.rakutest` 78 断言（成功采集、alias、invalid、attach 拒绝、超时后普通 eval 仍可用、disabled、CLI 回退、用法错误、worker 握手）。
  - 未改 Prof 代码；为 AI-Prof 下轮消费准备契约与数据格式。

## v0.22.0 / C2 收尾：预热合并 · 取消 · 优先级 · 并行 · ETA（2026-12-22）

- 新增 `Precache::Schedule`：`CancelToken`（线程安全取消令牌 + 原因）、`priority-rank`/`event-priority`/`module-priorities`、`TaskQueue`（同 key 合并、运行中重复入队合并为一次 pending 重跑、优先级/入队序调度、依赖先行、按模块传递闭包资源避让、排队取消/`cancel-all`、`stats` 队列深度/进行中/完成/合并/峰值并行/ETA）。
- `Precache::Warm::run-warm` 新参数：`:parallel`、`:cancel-token`、`:%heat`、`:@event-reasons`、`:base-priority`、`:on-progress`；结果与 `warm-status` 暴露 `queue`/`last_queue`；`Proc::Async` 子进程可取消并回收；dry-run 也带队列统计。
- `watch-warm` 去抖窗口内合并重复模块/事件变化（`merged`/`stats<coalesced_windows>`），窗口内只跑一次 `run-warm`；CLI `--parallel/--priority/--heat/--cancel-file` + SIGINT 取消；daemon `PRECACHE_WARM_PARALLEL`/`PRECACHE_WARM_PRIORITY`。
- 修复：daemon 轮询 `source-stamp` 未传 `:root` 导致每轮都触发预热；`scan-project` 合并内部依赖与 `reku deps`（reku 解析失败不再清空依赖）。
- 测试：新增 `t/27-warm-schedule.rakutest` 114 断言；`t/14`–`t/26` 回归通过（全套见 Changes）。
- 边界：并行是进程级并发；共享传递依赖的任务自动串行（宁慢不冲突）；ETA 只在有已完成任务样本时给出；取消为协作式（50ms 轮询令牌，Windows SIGINT 经 CLI 捕获走同一令牌）。

## v0.20.0 / profiles_draft 自动生成可执行 profile 绑定（2026-12-21）

- **已发版 zef（2026-12-21）**：`raku-pm check` ✓ → `publish --remote --dry` 预检 →
  `publish Precache --remote` 成功（服务端 success true）；`42.zef.pm` 索引可见
  `Precache:ver<0.20.0>:auth<zef:skyter10086>`（公开索引 360.zef.pm 照例滞后重建，以 42 为准）。
  注意：0.9.0–0.19.x 此前未发 zef（生态 42 上另有 0.10.1/0.10.2 两版，为之前会话零星发的）；
  本次直接发最新 0.20.0，中间版本不补发。

- `Precache::Suggest`：`profiles_draft` 由模板升级为可执行绑定：生成项目本地 adapter 模块源码
  （`<Pkg>::PrecacheAdapter`，handler `exec-profile` 按 `req<direct>` 执行入口脚本并返回结构化
  `out/err/exit`，缺失/失败回退 direct），输出 `executable`/`adapter`/`bindings`/`profiles`；
  `meta6_draft` 自动带 adapter `provides` 与 `raku-pm.precache.profiles`（仍不自动写文件/META6）。
- `precache exec` 全链路（shim → daemon `profile-exec` → `Precache::ProfileWorker`）透传 `direct`
  入口绝对路径（可选字段，向后兼容旧 adapter）。
- 测试：新增 `t/21-suggest-bindings.rakutest`（33 断言，含 manifest 校验与真实 daemon e2e）。

## v0.10.2 / 测试输出清理（2026-12-17）

- `t/05-m1`：`-e2.0` 降级用例捕获子进程 stdout/stderr（`:bin`），消除 Raku `Useless use of
  constant value 2.0` 安装测试噪音。
- `t/10-cleanup`：Windows 清理时捕获 `taskkill` / `powershell` 输出（`:bin` 读取），
  消除 `ERROR: The process ... not found.` 与中文 Windows GBK 导致的 `Malformed UTF-8`。
- 验收：Windows `zef install .` 输出干净；`t/05` 21、`t/10` 16 断言通过。

## v0.10.1 / Linux 兼容修复（2026-12-17）

- `Precache::Proc::rss-mb` 非 Windows 优先读 `/proc/<pid>/status` VmRSS（回退 `ps -o rss=`），
  Windows 继续走 tasklist；修复 Linux 上 RSS 恒为 0（`t/07-m3`）。
- shim autostart 在 POSIX 下把 daemon stdout/stderr 重定向到 `daemon.log`、stdin 接 `/dev/null`
  再后台启动（避免常驻子进程占用调用方管道导致输出捕获永不 EOF；`t/10-cleanup`）。
- `t/10-cleanup` POSIX 收尾用 `kill -TERM`；`t/12-manifest-run` 平台翻转夹具按当前运行时
  os/os-tag 生成，Linux 下不再因 `win-` 替换为空而误判/覆盖 bundle 模块。
- 验收：Linux Rakudo 2026.11 下 13 套 328 断言全绿；`raku-pm install .` 测试通过。

## v0.10.0 / 语义 profile 通用接入（2026-12-17）

- `Precache::Manifest`：校验 manifest `profiles`（adapter module 在 provides、handler/protocol/
  isolation/match.argv 合法），profiles 非空时纳入 `bundle_id`（无 profiles 旧值不变）；
  导出 `match-profile(%m, @argv)`（字面量 / `{bind}`，默认 exact）。
- 新增 `Precache::ProfileWorker`：通用 profile worker；bootstrap 编译期 `use <adapter>` 绑定
  Callable；协议 v1 返回 `fallback` 或 `chunk(out/err)+done(exit)`，不解析业务语义。
- daemon 新增 `profile-exec` op（替换 POC `eval-manifest`）：manifest 校验 → match →
  按 adapter/include 复用或启动 worker → 超时/异常清理 → metrics/status/doctor；
  `run-manifest`（脚本入口）继续保留。
- shim 新增 `precache exec --manifest <path> [--direct <entry-script>] -- <argv...>`：
  命中走 worker；未命中/坏 manifest/adapter fallback/worker 失败/daemon 不在/
  `PRECACHE_DISABLE=1` → 用 `raku <direct-script> <argv...>` 直跑一次（G5）。
- 首例 Rakuish `tier1-eval`（`Rakuish::Precache::exec-profile`）：warm 中位约 0.50 s，
  输出/exit 与直跑一致，`ls` 等非 Tier1 输入与 tty 客户端回退直跑。
- 新增 `t/13-profile-exec.rakutest`（38 断言）；路线图与基准见
  `docs/SEMANTIC-PROFILE-ROADMAP.md`。

## v0.9.0 / 工具链整合 Phase 3（2026-12-17）

- `Precache::Manifest`：RakuPM `precomp-manifest.json` 独立校验器（schema/字段/平台五键
  与 tag/目录 tag/bundle_id 复算/precomp_ok/provides.precomp 文件/include）；错误码
  `manifest_missing` / `manifest_corrupt` / `manifest_platform` / `manifest_bundle_id` /
  `manifest_no_precomp` / `precomp_missing` 等，全部不 die。
- `Precache::Preload` 新增 `raku-pm-manifest` 来源（`PRECACHE_MANIFEST` 或 `precache.json`
  的 `manifest` / `precache.manifest` / `raku-pm.manifest`），优先级在 env/config/reach 之后。
- `precache run --manifest <path> -- <entry> [args...]`：shim → daemon `run-manifest`
  op → 校验 manifest → 合并 preload → 按 isolation 复用/启动带 `-I<include>` + preload CSV
  的 worker → worker 子进程带 cwd/stdin 执行脚本。校验失败/daemon 不在透明直跑一次；
  执行中超时/异常退出返回 124/70 不重跑副作用。
- status op 增加 `bundles`（bundle_id/package/version/platform/preload_count/hits/
  failures/last_reason）与 `manifest_workers`；doctor/`--why` 展示与归因。
- 新增 `t/12-manifest-run.rakutest`（64 断言）；t/01–t/11（226）回归全绿。

## 范围（2026-12-16 用户澄清，重要）

**Precache 面向所有 Raku 程序通用**（任意 `raku` 脚本 / `-e` / 模块依赖树），
**不限于 Rakuish**。设计文档 `docs/DESIGN.md` 以 Rakuish 为首个接入用例与实测基准；
其中 Rakuish 特定内容（Tier 1 减重、Cell 层、§12 源码重构）视为**首个用例的接入形态**。
通用程序接入口径：

- 目标命令：`raku <script> args` / `raku -e '...'`（rakuish 只是把 `raku` 换成 `rakuish`）
- worker 预加载：任意项目的模块清单（可配置），不是固定 Rakuish::CLI
- 降级：任何异常 → `exec raku <原 argv>`（对 rakuish 则为 `raku bin/rakuish <argv>`）
- 执行语义：普通 Raku 程序**没有** Rakuish 的 Cell 层可走；通用 worker 需要处理脚本
  顶层语义（@*ARGS / $*PROGRAM / MAIN / BEGIN / cwd / stdin）——M1 要单独设计这一块

## 项目是什么

Precache = Rakuish 的常驻加速层（把每次进程启动 1.4 s 固定成本摊成 ~70–90 ms；
把 152 s 全量 precomp 重建移到后台）。**设计文档 `docs/DESIGN.md` 是权威**（868 行，
用户给的侧栏文档原样入库），本文只记交接状态。

- 被加速对象：`C:\Users\Administrator\rakuish`（`bin/rakuish -e '1+1'` 当前 ~1.7 s）。
- 相关：Reku（`C:\Users\Administrator\Reku`）只提供可达集分区清单（M6 外部依赖，非硬依赖）。
- 核心约束（G5）：**任何失败透明降级直跑**；`RAKUISH_PRECACHE=0` 一键禁用。

## 已完成（v0.1.0）

- `docs/DESIGN.md` 入库（侧栏文档去掉 AIGC frontmatter 后原样）。
- `lib/Precache/Proto.rakumod`：帧编解码（4B 大端长度 + UTF-8 JSON；半包 Nil /
  粘包 rest / MAX-FRAME 16 MiB 上限；hello-frame / ping-frame；导出 PROTO-VERSION）。
- `lib/Precache/Paths.rakumod`：`~/.precache` 布局（runtime.json / daemon.lock /
  daemon.log / metrics.jsonl / snapshots），`PRECACHE_HOME` 覆盖，ensure-dirs。
- `lib/Precache/Isolation.rakumod`：§7.1 静态筛查第一版（isolated/recycled/shared），
  `resolve-mode`（auto→classify；未知值→isolated），`one-shot`。
- `bin/precache-doctor.raku`：骨架版（状态盘点；--why 待 M5，--gc 待 M4）。
- 四套 **67 断言**全绿（t/01 20 + t/02 34 + t/03 8 + t/04 5）。

## v0.2.0 / M1 已完成（2026-12-16）

- **Q-01 已定（用户拍板）**：客户端 shim 用 Raku 写 → `bin/precache`（只几行：use lib
  + use Precache::Shim；逻辑在可预编译模块里，附件脚本自身编译省 ~150 ms）；
  META6 `"bin": ["precache"]`，zef 安装自动生成 .exe 包装器。
- `lib/Precache/Shim.rakumod`：读 runtime.json → loopback TCP → hello 握手 → eval →
  chunk 转发到 stdout/stderr → 按 done 的 exit_code 退出；任何失败降级
  `run($*EXECUTABLE, |@args)`（G5）；`PRECACHE_DISABLE=1` 强制降级。
  M1 只接 `-e '<code>'`（两参数形态），其余（脚本 / -I / -M …）全部降级。
- `bin/precache-daemon.raku`：单实例（runtime.json 端口探测）、绑 127.0.0.1:0、
  token 32 字节、写 runtime.json（pid/port/token/proto/started_at/raku_version）、
  accept 循环（worker-hello / hello 两类）、按需 spawn worker、串行转发；
  worker 死 → done exit_code=70；写失败自动重拉一次。
- `bin/precache-worker.raku`：常驻 Rakudo；EVAL + 捕获 $*OUT/$*ERR（Capture 类）；
  chunk(out/err) + done(exit_code/err) 帧。
- `lib/Precache/Proto.rakumod` 加 `FrameReader`（socket 按帧读；`recv(:bin)` 拿 Buf）。
- 实测（本机，10 次中位）：`precache -e 'say 1+1'` 热请求 **368 ms**（首请求 ~1.1 s
  含 worker 冷启）；`rakuish -e 'say 1+1'` 基线 1193 ms；`raku -e 'say 1+1'` 173 ms。
  → 对 rakuish 约 3.2×；对简单 raku -e 反而变慢（Raku shim 自身 ~300 ms 启动，
  Q-01 的代价，已记录）。
- 验收：五套 88 断言全绿（t/05-m1 21：降级、live eval、多行、shared 状态、die→exit 1、
  warm 中位 < 1s、PRECACHE_DISABLE、daemon 死后降级）。

## v0.8.1 / 集成实测修复（2026-12-16）

- doctor preload 摘要 `reach.unresolved=0` 被 `@(0).elems` 数成 1 条误报 → 改为
  区分 Positional / 数值；t/11 加回归断言（Rakuish 1.34.0 / Reku 集成实测发现）。
- daemon 主循环空转 `sleep 1` → `sleep 0.05`：消除新请求平均 0.5–1 s 的唤醒延迟，
  `t/05` warm 单次中位 1018 ms → 388 ms。
- 验收：Precache 全 11 套 226 断言全绿。

## M6 消费侧（v0.8.0，现随 0.8.1 发版；2026-12-16）

- **`Precache::Preload`（新模块）**：`resolve()` 三源清单——
  `PRECACHE_PRELOAD=Mod1,Mod2`（env）> 项目根 `precache.json` `preload:[...]`
  （config）> `precache.json` `reach: {entry, mode, reku?}`（调
  `reku reach <entry> <root> --mode=<mode> --json`，`reku` 路径：配置 >
  `PRECACHE_REKU` > PATH 的 `reku`；超时 `PRECACHE_REACH_TIMEOUT_S` 默认 180s）。
  返回 modules / source / fallback / reason / reach 摘要 / include
  （`-I`：配置 `include` > 默认 cwd/lib，再加 `PRECACHE_INCLUDE`）。
- **退化（§11.3）**：`confidence != certain` 或 reku 缺失/失败/输出非法 →
  `fallback=True` + reason，modules 空（全量语义）；resolve 绝不 die。
- **daemon**：启动解析一次 → 写 `preload.json`（`preload-file`，doctor 读）；
  spawn-worker argv = `raku [-I<include>…] worker.raku <wport> <token> <preload-csv>`；
  status op 带 `preload` 摘要；启动日志一行 preload。
- **worker**：argv[2] CSV → 逐个 `require ::($m)`（失败不致命，G5）；
  worker-hello 带 `preloaded` / `preload_failed`。
- **doctor check**：preload 段（来源/模块数/reach 摘要/退化原因）；无
  preload.json → 「preload: 无记录（daemon 未启动过）」。
- 验收：t/11-preload 33 断言（单元 env/config/reach certain/reach
  static-incomplete 退化/reku 失败退化/无配置 + 真 daemon e2e：worker 起时
  require 落 marker、EVAL 里 `use` 可用、doctor/status 展示）；十一套
  225 断言全绿；`raku-pm check Precache` ✓。
- **未达成（外部依赖）**：验收线「Tier 1 模块数 ≤ 12，冷启 ≤ 0.6 s」= rakuish
  源码重构（S-1..S-4），本版未动；实测 rakuish `-e '1+1'` 1.87–2.02 s、
  `-e` 路径静态可达 ~80 模块（provides 100、CLI 可达 86）。M6 只落消费侧 +
  Reku 清单产出方（Reku 1.4.0 `Reku::Reach` / `reku reach`）。
- **已发版 zef（2026-12-16）**：`raku-pm check Precache` ✓ → `publish Precache
  --remote --dry` 预检 → `publish Precache --remote` 成功（服务端 success true，
  上传到 42.zef.pm）；`42.zef.pm` 索引可见 `Precache:ver<0.8.1>:auth<zef:skyter10086>`。
- 实测坑：本版 Rakudo `Proc::Async.new(..., :cwd(...))` 不生效（子进程仍跟父
  进程 cwd）→ t/11 e2e 用 env 两开关驱动；`[ %(...) ]` 会把 Hash 摊成多元素
  （要 `[ (%(...),) ]`）——写 fake-reku 夹具踩过；Raku 字符类区间 `a..z`
  不是 `a-z`。

## v0.7.0 / 小项清理已完成（2026-12-16）

- daemon 主循环重写：accept 线程 + Channel（supervisor 阻塞 accept、主线程 poll +
  sleep 1 空转）。
- 空闲自杀：PRECACHE_IDLE_EXIT_S（默认 1800s，0 关）→ 达阈值杀 worker / 删
  runtime.json / exit 0。**坑**：退出路径 close listener 挂死（supervisor 还阻塞
  accept，close 不唤醒）→ 修复 = 不 close，直接 exit 0；打点验证 8s（5s 阈值）退净。
- 队列反压：在途连接 ≥ PRECACHE_BACKLOG_MAX（默认 32）→ busy 帧 → shim 降级直跑。
- recycle op：杀 shared worker → recycled 响应 → 下请求重拉。
- script 形态（precache <script> [args]）：shim 判文件存在 + 扩展名（raku/rakumod/
  pm6/p6/pl6/t）才接，否则降级；daemon 强制 isolated；worker 子进程 spawn
  `raku <script> args` 回传。**坑**：worker 内 EVALFILE/require 跑带 MAIN 的脚本，
  脚本 exit 直接杀 worker（CATCH 挡不住），MAIN 可能不触发——子进程 spawn 是唯一
  与直跑一致路径（实测 exit 7 一致）。
- shim autostart：PRECACHE_AUTOSTART=1（默认关）→ daemon 没起时 Proc::Async 脱手
  拉起 + sleep 2 重试一次。
- daemon 空闲自动快照：PRECACHE_AUTO_SNAPSHOT=1（默认关）→ 空闲 60s 给启动目录
  .precomp 打快照（source=auto-idle，已存在跳过）。
- 验收：t/10-cleanup 16 断言；十套 192 断言全绿；raku-pm check ✓。
- 交接注意：autostart 的 daemon stdout 会混进 shim 输出（listening 行），测试断言
  用 like 全文匹配；test 清理 daemon 优先 runtime.json pid，失败再用 PowerShell
  按命令行找 precache-daemon 补杀。

## v0.6.0 / M5 已完成（2026-12-16）

- **Precache::Metrics**（新模块）：metrics.jsonl 追加写。append 自动补 ts，
  `to-json(:!pretty)` 单行——pretty 多行 JSON 会把 jsonl 拆成花括号块逐行炸；
  read 坏行跳过；summarize 给 count/eval_count/degraded/avg_ms/p95_ms/last_reason。
  写失败静默吞（G5）。
- **写侧**：shim 降级三处（disabled_by_env / unsupported_form / connect_failed 与
  no_runtime）+ daemon 每个 eval 完成一行（op=eval, mode/exit_code/total_ms/degraded；
  exit 124/70 计 degraded=true）。
- **daemon status op**（§8.2）：pid / uptime_s / raku_version / worker(tier) /
  pending / served / degraded / metrics_count / avg_ms / p95_ms。主循环直收，
  不走 hello 握手。
- **doctor 完整版**（`Precache::Doctor` 模块 + CLI）：
  - check：home / daemon（running 带 pid/port/uptime/worker；runtime.json 残留 →
    not running + 残留 pid/port）/ metrics 段（eval 数、降级率、avg、p95）/
    snapshots（valid、files、KB、目录完整性）/ 版本漂移 WARN / disk 合计。
  - --why：最近 20 条按 reason 计数归因 + 人话解释 + 修复建议；exit 124 超时单独
    点名；无降级证据就明说「没有证据」（设计纪律：不许"可能有原因"）。
  - --gc：复用 Snapshot gc（--keep= / --max-mb=）。
- 验收：t/04 重写 6 断言；t/09-m5 40 断言（Metrics 本体 / check / --why 多原因 /
  CLI 端到端 / 真 daemon + status op / eval 指标入账 / shim 降级指标）；
  九套 176 断言全绿；raku-pm check ✓。
- 真机实测（m5-live）：daemon 起 → 3 请求（461/8/9 ms）→ --check 全段正确；
  杀 daemon → --check 报残留 pid/port；--why 按 2×/1× 归因 connect_failed /
  no_runtime / disabled_by_env。
- M5 踩坑（已录 raku-windows）：`to-json` 默认 pretty；`unit module` 的 our sub
  全限定调用必须带 `&` 槽（`Pkg::sym` 不带 & 编译期落到 GLOBAL:: 报符号不存在，
  bare 名 / `Pkg::<sym>` / `&::("Pkg::sym")` 三选一）；`%h.sort({%h{$^b}<=>$^a})`
  的 $^a/$^b 是 Pair 不是键值。

## v0.5.0 / M4 已完成（2026-12-16）

- `lib/Precache/Snapshot.rakumod`：content-digest（源文件排序 + sha1，nqp::sha1 需
  `use nqp`）、path-key（$*VM.osname 归一 win/mac + 绝对路径 sha1 前 8）、
  snapshot-id `v<ver>_<digest8>_<path-key>`、precomp-dirs（扫 ≤4 层找 .precomp）、
  create-snapshot / restore-snapshot（三键匹配才铺）/ list-snapshots /
  gc-snapshots(:keep,:max-mb) / rm-rf。
- `bin/precache-snapshot`（无扩展名，zef bin 约定同 rakuish）：create / restore / list / gc。
- META6：bin += precache-snapshot；provides += Precache::Snapshot。
- 验收：t/08-snapshot 24 断言；八套 135 断言全绿；CLI 冒烟过（create→list→
  restore after delete→gc）。
- 未做：daemon 自动后台预热/自动快照（§7.5 的 T3/T4）、真实 152 s 重建 ≤5 s 实测、
  "validated 后第一次成功运行才置真"（现在 create 即 validated=True）。
- 实测小坑：`$*VM.osname` 在这里是 "mswin32" 不是 "win"——已归一；
  `<[0-9a-f]>` 在 Raku 正则要写 `<[0..9 a..f]>`；IO::Path 无 rmtree 自写 rm-rf。
- **弹窗坑（2026-12-16 用户反馈）**：无控制台父进程（Hermes 网关/桌面后台）起
  raku.exe 会闪黑窗口；跑测试一轮几十个子进程 = 弹窗雨。产品里 daemon spawn
  worker、rss-mb 的 tasklist 同理。缓解思路：python subprocess 走
  creationflags=CREATE_NO_WINDOW / wscript 包裹 / 合并进程；尚未实现。

## v0.4.0 / M3 已完成（2026-12-16）

- 蓝绿轮换：worker 连接走独立监听口（$wserver）；触发 = shared 服务数 ≥
  PRECACHE_MAX_REQUESTS（默认 2000）或每 PRECACHE_RSS_EVERY（默认 25）查 RSS 超
  PRECACHE_MAX_RSS_MB（默认 500）→ start-rotation 后台线程 spawn 新 worker 进 $pending；
  下一个请求切换（新接管、旧立刻杀、$served=0）。
- 新模块 `Precache::Proc`：`rss-mb($pid)` 走 tasklist /FO CSV /NH 解析（失败=0）；
  worker-hello 帧带 pid。
- 验收：t/07-m3 10 断言；七套 111 断言全绿。
- 已知省略：请求串行处理，蓝绿切换发生在「下一请求进来时」（不是即时切流量）；
  旧 worker 在切换瞬间直接杀（没有排空窗口，因为串行无在途请求）。
- 未做（M4+）：快照（M4）、doctor --why/--gc（M5）、空闲自杀、队列反压、
  timing 字段、status/recycle op、daemon 自动拉起。

## v0.3.0 / M2 已完成（2026-12-16）

- daemon 接入 `Precache::Isolation::resolve-mode`（auto→classify）：
  shared 长期复用 / recycled 处理完强制轮换 / isolated 一次性 worker 用完即弃。
- 超时强杀：`relay-to-client` 用 Thread + `Promise.anyof` 计时（timeout_ms；
  shim 可用 `PRECACHE_TIMEOUT_MS` 指定，默认 30000）→ 杀 worker → exit 124。
- worker 死 → exit 70；写失败重拉一次；worker 非请求式重连存作共享 worker。
- 验收：t/06-m2 13 断言（shared 保留 / isolated 不泄漏 / recycled 轮换 /
  超时 124 且 2 s 返回 / 超时后恢复）；六套 101 断言全绿。
- 实现要点：请求处理时读 worker 用线程包（主线程 await anyof 计时），
  超时后 `$abandoned` 标记让读线程别再写客户端；`$shared` 与 %w 分开管理
  （isolated 的临时 worker 不放进 $shared）。
- 未做（M3+）：空闲自杀、队列反压、蓝绿双 worker、请求 timing 字段、
  status/recycle op、daemon 自动拉起、快照（M4）、doctor --why（M5）。

## M1 已知限界（M2 已收掉隔离调度与超时；其余仍在）

- 未做：隔离分级调度（Isolation 模块已有但未接入）、isolated 一次性 worker、超时强杀、
  空闲自杀、队列反压、蓝绿轮换、请求 timing 字段、`status`/`recycle` op、daemon 自动拉起
  （M1 需手动起 daemon，shim 不自动 spawn）。
- 已知坑（本机踩过）：
  - `IO::Socket::INET.recv` 默认返回 Str —— 必须 `recv(65536, :bin)` 拿 Buf
    （否则 append 到 Buf 报 expected uint8 but got Str）。
  - 脚本文件每次启动都重新编译（不走 precomp）；重逻辑要放模块里：
    bin/precache 573 ms → 拆 Shim 模块后 379 ms。
  - worker 里 `exit` 会直接杀 worker（隔离未做）；daemon 见 worker 断 → done exit 70。
  - Proc::Async.start 的 Promise 在 kill 后 await 会抛；验收测试里别 await。
  - EVAL 的结果不打印（与 `raku -e` 一致：sink context）。
- 验收线修正：设计文档 M1 写 P50 ≤ 100 ms 是「非 Raku shim」的假设；Q-01 定 Raku shim
  后实测 ~368 ms 受 shim 自身启动限制，daemon→worker 段仅数十 ms。

## 未决问题（设计文档 §15，原样保留）

Q-01 已定（Raku bin 脚本 + zef 生成可执行包装器，见上）· Q-02 shared 判定规则漏判率（M2 后）· Q-03 默认 worker
数 · Q-04 空闲自杀 30 min · Q-05 快照是否入库 · Q-06 文件监听预热 · Q-07 能否借用 REPL
进程做 worker · Q-08 多请求流水线。

## 环境

- Rakudo：`C:/rakudo/bin/raku.exe`（全路径；原生程序参数用 C:/ 正斜杠）
- 单测：`cd C:/Users/Administrator/Precache && C:/rakudo/bin/raku.exe -Ilib t/01-proto.rakutest`
- 全量：`for f in t/[0-9]*.rakutest; do …; done`（无 run-suite）
- 依赖：仅 JSON::Fast（Rakudo Star 自带）；META6 已声明
- git：本地仓已 init（初始提交）；**远端待建**（gitee skyter10086/precache 或 github zby83/Precache ——
  等用户确认后再加 remote 并双推）
