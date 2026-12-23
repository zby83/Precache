# Precache 预编译方向突破设想

- 日期：2026-12-17
- 对象：Precache 0.10.2、RakuPM 预编译 manifest / bundle 体系、Reku 静态分析能力
- 性质：方向讨论文档，不是实施契约；不改变现有设计文档 G5（任何失败透明降级直跑）等硬约束
- 一句话：**Precache 已经把“常驻摊销”和“本机 precomp 缓存/包级 bundle”做扎实了；下一步的突破在空间（可分发制品）、进程（zygote/镜像）、调度（预测性预编译）、可解释性（X-Ray），以及 Reku 协同的自动减重和原生薄 shim。**

> **2026-12-23 定位收窄（v0.24.0）**：见 `STARTUP-AB-EVIDENCE.md` A/B 实测——常驻加速对「每次新进程短 `-e`」净慢 ~1.5 倍，Precache 收窄为**预编译兜底工具集**（预热/计划/快照/诊断/建议/差分基准为主路径）。本 roadmap 的 P2/P3/P4 是这些工具的深化能力（保留推进）；**P5 zygote 已止损、P6 原生薄 shim 随定位淡出**（不再需要「让 shim 变快」，因为 shim 本就不该是主路径）；P1 预编译制品分发层仍是主路径的自然延伸（工具 + 缓存健康）。

> **2026-12-18 实验更新**：V1/V2/V3 判定实验已完成，见 [`PRECOMP-EXPERIMENTS-2026-12-18.md`](PRECOMP-EXPERIMENTS-2026-12-18.md)。
> 结论要点：`.precomp` 不可直接跨路径重定位（含绝对路径；需上游相对化或统一路径）；同路径产物字节级确定；用户态 POSIX fork+EVAL 连续 6–11 轮间歇挂死（naive zygote 不可直接产品化）。
>
> **实施状态（2026-12-23，Precache 0.24.0；Prof 0.7.0；Reku 1.21.0）**（2026-12-23 0.24.0：定位收窄为预编译兜底工具集——预热/计划/快照/诊断/建议/差分基准为主路径，常驻 daemon/shim 降为实验路径，见 `STARTUP-AB-EVIDENCE.md`；2026-12-22 0.23.1：文档更新——README / HANDOFF 加入《Raku 工具链使用手册》入口（Datum 仓 `docs/TOOLCHAIN-MANUAL.md`，7 仓协作）与版本守卫 `t/30-version-guard.rakutest`，无功能变更；2026-12-22 0.23.0：C3 一键写建议/差分基准/只读消费 precomp plan + C4 受控 worker profile 契约；2026-12-21 0.21.0：真 OS 监听 + 更多事件源；2026-12-22 0.22.0：预热任务合并/取消/优先级/可配并行/队列+ETA 可观测）（2026-12-18 契约适配：Precache CLI `--json` + metrics 事件统一 `schema_version`/`tool`/`ok`，新增 `precache-doctor --json` 与独立 `precache status --json`（`precache-status-1`）；2026-12-21 `precache-suggest` 的 `profiles_draft` 自动生成可执行 profile 绑定与项目本地 adapter 源，`precache exec` 全链路透传 `direct`；见各项目 Changes）
>
> - ✅ **P2 最小版已落地**：`Precache::XRay` + `bin/precache-xray`（v0.11.0；`--module-log/--startup-json/--compile-profile/--prof/--json`，schema `precache-xray-1`，`t/14-xray.rakutest` 35 断言）。已与 Prof 联动：`precache-xray --startup-json=<prof startup --json>` / `--compile-profile` 经 Prof CLI 转换，消费 `prof-json-1`。
> - ✅ **P3 基础 + 增强已落地**：`Precache::Warm` + `bin/precache-warm`（依赖扫描/反向闭包/拓扑计划/串行预热/状态，失败不推进 hash，`t/15-warm.rakutest` 49 断言，v0.12.0）；daemon 集成（`PRECACHE_WARM_ROOT` + `PRECACHE_WARM_INTERVAL_S` 后台触发、不阻塞主循环、`status.warm`、`doctor warm:`，`t/16-daemon-warm.rakutest` 24 断言，v0.13.0）；worker 蓝绿联动（预热 `done>0` 触发 `start-rotation()`、`refresh_count`/`last_refresh_at`）、文件指纹轮询（`file-stamp`/`stamp-diff`，无变化不 spawn）、`watch-warm`（去抖/`--max-ticks`/`--debounce`）、Reku 依赖图优先（`reku deps --json`，`deps_source`，回退内部 use/require，`t/17-worker-warm.rakutest` 28 断言，v0.14.0）。
> - ◐ **P2 待补齐**：`precache bench --assert` CI 门禁、`precache explain`/`doctor --precomp` 的可执行归因整合、两次运行 diff 视图、JSON 路径脱敏 `--redact`、10 类失效场景 fixture/准确率验收（当前为独立 `precache-xray` CLI）。
> - ✅ **P3 余项已落地（v0.21.0）**：`Precache::Watch` 真 OS 文件监听（Windows `ReadDirectoryChangesW`、Linux `inotify`、`poll` 降级，`t/25` 38 断言）；`Precache::Events` 更多事件源（git HEAD/loose/packed/index、lockfile、RakuPM install/upgrade、Rakudo/Moar 版本）；接入 `Warm`（`source-stamp`/`source-diff`、`watch-warm` 默认消费事件源、runtime 版本变化 `force-all`、`watch-once events=True`），`t/26` 51 断言。
> - ✅ **P3 C2 收尾已落地（v0.22.0）**：`Precache::Schedule`（`CancelToken`、`event-priority`/`module-priorities`、`TaskQueue`）；`run-warm`/`watch-warm` 可配并行（按依赖 + 传递闭包资源避让、子进程可取消并回收）、窗口内任务/事件合并（`merged`/`coalesced_windows`）、优先级调度、队列/进行中/完成/合并/峰值并行与 ETA 可观测（无完成样本不报 ETA）；CLI `--parallel/--priority/--heat/--cancel-file`；结果/`warm-status` 暴露 `queue`/`last_queue`；`t/27-warm-schedule.rakutest` 114 断言。
> - ✅ **P4 余项 C3 已落地（v0.23.0）**：`Precache::ApplyDraft` + `precache-suggest --write`（默认 dry-run；显式 opt-in 落盘 adapter/META6，保护/备份/原子写）；`Precache::DiffBench` + `precache-diff`（stdout/stderr/exit 字节等价 + 耗时/模块加载数对比，`--assert`）；`Precache::PrecompPlan` + `precache-plan`（只读消费 `raku-pm/precomp-plan` v1，校验 writes 为空）；`t/28` 126 断言。
> - ✅ **C4 受控 worker profile 已落地（v0.23.0）**：daemon `--profile-out=DIR`/`PRECACHE_PROFILE_OUT` + `profile-collect`/`worker-profile` op；短命专用 `raku --profile` worker，`shutdown` 优雅退出落盘，隔离于常驻 worker，失败不影响服务；CLI `precache-profile`；契约 `docs/WORKER-PROFILE-CONTRACT.md`；`t/29` 78 断言；不改 Prof。
> - ◐ **P3 待补齐**：低 CPU 限制（`--parallel` 可配并发已落地；空闲/限速策略待做）。
> - ⬜ **P1 未完成且受阻**：V1/V2 已完成（不可跨路径直接重定位；同路径字节确定）；下一步待办：**复核 RakuPM `generate-bundle` 从临时目录 rename 到最终路径后 precomp 是否真正命中**（实验报告 §1.3-3）；中期走 Rakudo precomp 相对化 RFC/补丁，或先做“统一安装路径”的受限远端/本地 CAS；锁文件 `precomp_bundles`、签名/信任链/smoke test、CI 平台矩阵、Top N/LRU/GC 均未开始。
> - ◐ **P4 大部分完成（v0.20.0 / Reku 1.19.0）**：`Precache::Suggest` + `precache-suggest`（多入口 shared/union、重模块诊断、META6 草稿、eval/version/script-run/subcommand 模板，`t/18` 94 断言）；**argv/分支细化**：Reku Reach 区分 eager（顶层 `use`/相位 require）与 lazy（routine/block 内 `require`），输出 `eager_reachable_modules`/`lazy_reachable_modules`/`lazy_requires`（含 routine），`profile-suggest` preload 改用 eager 闭包，Precache 透传 lazy 边界与 warning；实测 Rakuish preload 99→eager 1/lazy 98，raku-pm 43→eager 15/lazy 28；**延迟加载 codemod**：Reku 新增 `reku lazy`（保守 auto + review，子进程 Parse 验证；`t/29` 76 断言含写后 stdout/stderr/exit 与直跑一致）；**可执行 profile 绑定（v0.20.0）**：`profiles_draft` 自动生成 `bindings`/`profiles` + 项目本地 adapter 源（`exec-profile` 按 `req<direct>` 执行入口并返回结构化 out/err/exit），`meta6_draft` 自动带 `provides`/`profiles`，`precache exec` 全链路透传 `direct`，`t/21` 33 断言含真实 daemon e2e。**剩余**：`raku-pm precomp plan` 深度消费建议、真正一键写入 META6/文件、Precache 侧自动化差分基准/耗时对比、复杂导出的延迟加载手工迁移模板。
> - ⛔ **P5 已判定止损**：V3 完成——单纯 fork+exit 50/50 通过，但 fork 后子进程 EVAL 连续 6–11 轮间歇挂死；naive 用户态 zygote 不产品化。仅保留上游研究项：MoarVM atfork/线程静默支持，或 heap/startup snapshot RFC + 原型（Windows 只能等后者）。
> - ⬜ **P6 未开始**：原生薄 shim（Rust/Go/C 小客户端：runtime.json → loopback TCP 帧转发/降级 exec，启动+握手 <20ms）、签名/多平台构建分发、Raku shim 保留回退。

---

## 0. 摘要

现有体系：

```
RakuPM 安装 → 生成平台 precomp bundle + precomp-manifest.json
          → 生成 launcher（显式 opt-in 才是 Precache）
Precache  → 校验/消费 manifest → 常驻 daemon/worker（shared/recycled/isolated）
          → 语义 profile worker（如 Rakuish tier1-eval）
          → 快照（同路径/同版本/同内容摘要）与 doctor/status/metrics
```

下一步六个方向，按建议优先级：

| 优先级 | 方向 | 状态（2026-12-18） | 定位 | 关键前置验证 |
|---|---|---|---|---|
| P1 | 预编译制品分发层（Raku Wheel / 远端 Precomp Cache） | ⬜ 未完成且受阻：V1/V2 已判定（跨路径不可直接重定位、同路径字节确定）；待复核 RakuPM `generate-bundle` 最终路径命中，并走上游相对化 RFC 或受限同路径缓存 | 把本机缓存变成可跨机分发、可复现、可验证的制品供应链 | `.precomp` 可重定位性；产物确定性；签名信任链 |
| P2 | 预编译 X-Ray（可解释性 + CI 门禁） | ◐ 最小版已落地：`Precache::XRay` + `precache-xray`（v0.11.0，t/14，已消费 Prof `startup --json`/compile profile）；待补 `bench --assert`、explain/doctor 整合、diff、脱敏 | 低投入、高信任，反哺其他方向 | 失效原因数据来源（日志/元数据）是否够用 |
| P3 | 事件驱动的预测性预编译调度 | ◐ 大部分完成（v0.12.0–v0.14.0、v0.21.0、v0.22.0，t/15–t/17、t/25–t/27）：`Precache::Warm`/`precache-warm`/daemon 轮询/worker 蓝绿联动/watch-warm/Reku deps 优先；真 OS 监听与事件源（git/lockfile/RakuPM/runtime）；任务合并/取消/优先级/可配并行/队列+ETA 可观测（`Precache::Schedule`+`TaskQueue`+`CancelToken`）；剩低 CPU 限制策略 | 让 152s 全量重建不再被用户撞上 | 文件监听/依赖图/取消语义 |
| P4 | Reku × Precache 自动 profile 与自动减重 | ◐ 大部分完成：Reku `reach --profile-suggest` + eager/lazy 闭包 + `reku lazy` codemod（1.19.0）+ Precache `precache-suggest`（v0.20.0，多入口/重模块/META6 草稿/4 模板/lazy 边界/自动生成可执行 profile 绑定与 adapter 源）；实测 Rakuish preload 99→1、raku-pm 43→15；剩余：真正一键写 META6/文件、Precache 自动差分基准、`raku-pm precomp plan` 消费 | 降低单次冷启动固定成本，惠及非 daemon 场景 | Reku reach/依赖图对新入口的覆盖度 |
| P5 | Zygote / 进程镜像（POSIX fork 池，远期 MoarVM heap snapshot） | ⛔ 止损：V3 完成，单纯 fork 安全，但 fork 后子进程 EVAL 连续 6–11 轮挂死，naive 用户态 zygote 不产品化；仅保留上游 atfork / heap snapshot 研究 | 让新进程也跳过反序列化，打破 1.5s 地板 | MoarVM 加载后 fork 的安全性；Windows 边界 |
| P6 | 原生薄 shim（<20ms 客户端） | ⬜ 未开始 | 打通 G1 最后一公里，让 Precache 有资格默认开启 | 跨平台原生客户端维护成本 |

---

## 1. 现状基线与约束（来自现有文档的实测）

### 1.1 已具备的能力

- **Precache 0.10.2**：daemon + worker 常驻、隔离三档（shared/recycled/isolated）、超时强杀 exit 124、蓝绿轮换、RSS 观测、快照 create/restore/list/gc、doctor `--why`/`--gc`、metrics。
- **Manifest 消费**：`Precache::Manifest` 校验平台五元组、`bundle_id`、`precomp_ok`、`provides.*.precomp`、`precomp_include`；`precache run --manifest` 与 `precache exec --manifest`（语义 profile）。
- **预加载管线**：`PRECACHE_PRELOAD` > `precache.json preload` > `reku reach` > RakuPM manifest；`confidence != certain` 退化全量。
- **RakuPM 侧**：安装期生成 `<prefix>/precomp/<platform.tag>/<pkg>-<ver>-<src8>/` bundle + `precomp-manifest.json`（schema=1），校验 `source_digest` / `deps_digest` / `bundle_id`；支持 `warmup` 与 `warmup-code` 安装期预热；平台 tag 区分 `win-x64` / `linux-x64` 等。
- **语义 profile**：manifest `profiles`（adapter/match.argv/isolation/preload/warm），worker 编译期 bootstrap `use <adapter>`，结构化 fallback 保证 G5。
- **Reku 1.6.0**：`reku reach --json` 可达集、`reku check/lint/fmt/types` JSON 契约。

### 1.2 已锁定的实测事实

| 事实 | 数值 | 对突破方向的含义 |
|---|---|---|
| 启动固定成本 | 约 1.715s；其中裸 Rakudo 地板 0.318s、入口脚本编译 0.394s、模块加载/反序列化约 1.32s（77%） | 只优化“编译”无用；要摊销或消除反序列化 |
| 全量 precomp 重建 | 152.171s；产物约 15.6MB（265 文件） | 制品可分发/可复用价值极高（15MB 换 152s） |
| precomp 热启 | 约 1.511s | 仍高于用户对 CLI 的期望 |
| 常驻 worker 内 eval | 6–7ms（daemon 内），但 warm 端到端约 0.5s（Raku shim 占大头） | shim 成本是 G1（P50 ≤80ms）的主要障碍之一 |
| worker 内存 | 约 350–450MB/worker；峰值 362MB；每次求值缓慢 +0.6MB | Zygote/fork 共享内存或减少 worker 数收益大 |
| 真实 Rakuish 安装 | 默认 launcher 直跑中位 0.946s；Precache warm 0.508s；冷 5.3s（约 12 次回本） | 摊销成立，但 opt-in 门槛和脚本模式负收益待解决 |
| 快照路径绑定 | 快照按 `path_key`（OS/架构/绝对路径）+ 版本 + 内容摘要三键匹配 | 跨机/跨路径复用是当前最大空白 |
| Precomp bundle 现状 | RakuPM 在临时目录编译后 rename 到最终 bundle 路径 | 同机 rename 通过不等于跨机/跨路径可移植，必须单独验证 |

### 1.3 不可破坏的约束

- **G5**：Precache 是加速层不是依赖层，任何失败透明降级直跑且不重复执行副作用。
- **不改 Rakudo / MoarVM 源码**（现有非目标；跨机重定位若必须上游支持，则走 RFC/grant 另立项，不在本仓库偷偷改）。
- **不重做 precomp 失效判定**（原生内容 hash 单文件粒度已足够；本方向只做调度/制品/分析）。
- **不改变语义**，不消除 BEGIN/constant/trait 的编译期执行。
- **RakuPM 不强依赖 Reku/Precache**，依赖方向保持 CLI/JSON 子进程边界。

---

## 2. 方向一（P1）：预编译制品分发层（Raku Wheel / 远端 Precomp Cache）

### 2.1 机会

Precache 现在是“本机缓存 + 本机快照”；RakuPM 已经为每个包生成了带平台 tag 和 `bundle_id` 的预编译 bundle。把它们连成供应链，就是从“本机优化器”升级为“Raku 生态基础设施”：

- 新机器 / CI 冷跑 / Docker 镜像：152s 重建 → 下载并铺开几秒；
- 重型发行版安装体验质变（类比 Python wheels vs sdist、Nix binary cache、Bazel remote cache）；
- Raku 生态首次拥有“按平台分发的预编译制品”标准。

### 2.2 设想形态

1. **内容寻址制品库**
   - 坐标：`bundle_id`（已由 RakuPM `bundle-id()` 从 schema/package/version/auth/platform/source_digest/deps_digest/entry/mode/preload/isolation/provides/bins/profiles 复算）+ `platform.tag`；
   - 存储可为本地 CAS（`~/.precache/store/<bundle_id>/` 或 `<prefix>/precomp-cache`）与远端（GitHub Releases / OCI registry / 对象存储 + 索引）；
   - `raku-pm install` 顺序：本地已装/已缓存 → 远端匹配 bundle（下载、校验、铺开）→ miss 则本地编译并可选上传/回传；
   - `precache` 校验逻辑复用 `Precache::Manifest`，新增“从远端拉取/回源”只作为 RakuPM/独立同步工具职责，不放进 daemon 执行路径（保持 daemon 不做网络/不执行用户代码的边界可讨论）。
2. **CI 平台矩阵构建**
   - 触发：发行版发布、Rakudo/Moar 新版本、定时刷新；
   - 矩阵：`win-x64` / `linux-x64` / `mac-arm64`（按需求增减）× Rakudo/Moar 版本（当前+上一个 LTS/稳定版）；
   - 产物：bundle 压缩包 + manifest + 签名；
   - 优先做生态 Top N（例如 Top 50–100 常用/重型发行版），不做全量长尾。
3. **锁文件记录预编译制品**
   - `raku-pm.lock` 增加按平台的 `precomp_bundles` 映射（bundle_id / 源 digest / 平台 tag / 可选签名 key id）；
   - `install --frozen`、离线安装、CI 缓存 key 均可直接引用；
   - 索引/回退策略：版本精确匹配优先；无匹配时透明回退本地编译（不报错）。
4. **信任与校验**
   - 预编译字节码是可执行制品：签名（如 Ed25519）+ 发布者/构建者身份；可选 attestation（哪个 CI、哪个 commit、哪台 builder）；
   - 下载后校验 `bundle_id`、digest、平台、`precomp_ok`，首次使用做 smoke test（例如 `--version`/短`-e` 输出与预期一致）；失败即隔离并回退本地编译；
   - 默认不接受未签名远端源（或至少显式配置信任源）；本地 cache 也做完整性校验防损坏。

### 2.3 必须先验证的三个问题（决定架构形态）

| # | 验证 | 方法 | 若失败的退路 |
|---|---|---|---|
| V1 | **`.precomp` 可重定位性** | 在 Windows/Linux 各做：A 路径编译 bundle → 拷贝到 B 路径/另一用户/另一台同版本机器 → 用 Precache/RakuPM 铺开并运行；检查 `.precomp` 内的 repo-id、绝对路径、源文件引用是否随路径失效 | ① 给 Rakudo 提 RFC/补丁让 precomp 路径相对化/支持 relocation（另立项）；② 混合方案：安装后重新编译关键模块或只对“路径无关模块”做分发；③ 只做同路径键的 CI 缓存（如固定挂载点） |
| V2 | **产物确定性/可复现** | 同源码 + 同 Rakudo/Moar + 同平台，在不同目录、不同时间、不同用户编译两次，比较 `.precomp` 内容与 `bundle_id`；查找时间戳、绝对路径、哈希顺序、临时名等噪声 | 能规范化的规范化（打包前统一；manifest 已不含 `created_at`）；不能规范化的模块排除出远端缓存或只做“同 builder 复用” |
| V3 | **体积/版本矩阵/淘汰** | 统计 Top N bundle 压缩前后大小与数量；平台×版本矩阵增长模型 | 只保留当前+上一版本；按热度分级；bundle 去重（共享依赖已由包级重复？可后续做项目级 bundle）；LRU/过期清理 |

### 2.4 边界与风险

- **安全**：远端预编译产物是供应链入口；必须签名、可追溯、默认本地生成并显式开启远端源。
- **版本漂移**：Rakudo/Moar 升级即矩阵失效；需要“旧版本仍可用旧 bundle”与“升级后后台预热新 bundle”的协同。
- **平台一致性**：libc/ABI/CPU（x64/arm64, windows/glibc/musl）必须进 tag；不要跨平台混用。
- **不是 zef 替代**：先做 RakuPM 生态内的增强，zef 用户可继续源码编译；接口按 manifest 契约定，不绑死包管理器。

### 2.5 成功指标

- 新机器/CI 冷跑安装 Top N 重型包：从“全量重建 152s”降到“下载 + 校验 + 铺开 ≤ 10s”；
- 同平台同版本 bundle 复用率 ≥ 80%（对已发布目标包）；
- 错误/不匹配 bundle 拒绝率 100%，零错用缓存；G5 回退保持 100%。

---

## 3. 方向二（P2）：预编译 X-Ray（可解释性 + CI 门禁）

### 3.1 机会

现在 precomp 失效和启动慢对用户是黑盒；`precache-doctor --why` 已经能解释“为什么这次没加速”，下一步把“precomp 层为什么重编/加载了哪些模块/各花多少”变成可读报告。它投入小、对所有 Raku 用户独立有价值，也能反哺 P1/P3/P4。

### 3.2 设想形态

- `precache explain [path|module]` / `precache doctor --precomp`：
  - 每个模块命中/未命中及原因：源码 hash 变化、依赖变化、Rakudo/Moar 版本不同、路径/repo-id 不同、precomp 格式/设置变化、找不到依赖、条件加载/动态 require；
  - Top N 耗时/体积模块（编译时长、`.precomp` 文件大小、反序列化成本估算）；
  - 冷/热/半热预算：当前项目预计启动各阶段耗时；
  - 对比两次运行或升级前后差异（diff 视图）。
- `precache bench --assert`：
  - 固定负载（`-e` 启动、模块加载、典型项目入口）跑基线并与上次/阈值比较，CI 上拦截启动回归；
  - 可选输出 JSON 供仪表盘。
- 数据来源：
  - `RAKUDO_MODULE_DEBUG=1` 的 `Loading precompiled` / `Precompiling` 日志、`.precomp` 元数据/索引、`CompUnit::PrecompilationRepository` 可观测信息；
  - Precache metrics/doctor 现有数据；
  - Reku 源文件清单与依赖图补全“变化来源”。

### 3.3 关键点与边界

- 不依赖改 Rakudo：优先用日志与现有元数据；若信息不足，用受控实验（清一个模块缓存、改一个文件）验证归因逻辑。
- 输出必须可执行：给出建议（清理哪个快照/预热哪个模块/避开什么路径），而不只是报数字。
- 隐私：bench/explain 可能包含本机绝对路径，JSON 导出需可脱敏。

### 3.4 成功指标

- 10 类降级/失效场景归因准确率 100%（沿用 M5 doctor 的验收方法）；
- 新增 CI 门禁可稳定检测 ≥ 10% 的启动回归；
- 用户不需要打开 `RAKUDO_MODULE_DEBUG` 原始日志即可理解原因。

---

## 4. 方向三（P3）：事件驱动的预测性预编译调度

### 4.1 机会

设计目标 G3（全量重建前台阻塞 ≤ 3s）与 Q-06（文件监听）目前尚未落到 daemon；用户仍可能撞上 152s 重建。把“失效后被动重建”改成“变化发生时后台消化”。

### 4.2 设想形态

- **事件源**：
  - 项目源文件变化（文件监听，防抖 3–5s；避免编辑器/IDE 冲突）；
  - git 分支切换/提交（可选检测 `.git/HEAD` 或调用 hook）；
  - lockfile/依赖变化、`raku-pm install/upgrade/uninstall` 事件；
  - Rakudo/Moar 版本变化（检测到即后台预热新版本产物）。
- **任务编排**：
  - 用 Reku 依赖图（不仅 reachable 列表，还需模块→依赖/反向依赖边）定位受影响闭包与拓扑顺序；
  - 仅重编受影响模块/闭包（原生 precomp 已按内容 hash 判断，调度层负责排序/并行/优先级）；
  - 低优先级后台任务、限并发、过期任务取消/合并；避免与前台调用争抢资源（可降优先级/限 CPU）；
  - 预热队列与 worker 联动：受影响项目对应 profile worker 后台重建（蓝绿切换），前台请求走旧 worker 或直跑。
- **状态可见**：doctor/status 显示预热队列、进行中任务、预计完成、最近一次全量/增量时间。

### 4.3 关键点与风险

- 监听成本与编辑器冲突：默认关闭或项目级 opt-in；可配置忽略目录（`.precomp`、`.git`、临时文件）。
- 重编风暴：批量安装/切分支时合并任务、节流；支持取消旧 generation。
- 不保证实时：预测失败仍按 G5 降级直跑。
- Windows 文件监听可用 ReadDirectoryChangesW 绑定或轻量轮询；Raku 生态无成熟绑定时可退化为轮询/事件触发命令（如 `precache warm --watch`）。

### 4.4 成功指标

- 单文件修改后 ≤ 10s 内对应 worker 重新就绪（以典型模块计），下一次调用命中 warm；
- 全量失效场景用户前台等待占比显著下降（目标：常规编辑/切分支场景不再出现 > 10s 前台阻塞）；
- 监听/调度自身 CPU/内存开销可忽略（< 2% CPU 空闲占用，daemon 常驻内存不显著增加）。

---

## 5. 方向四（P4）：Reku × Precache 自动 profile 与自动减重

### 5.1 机会

冷启动的另一半是“加载了什么”。当前语义 profile（如 Rakuish `tier1-eval`）仍需作者手写 `META6`，且 Tier 1 减重依赖源码重构。Reku 已有 reach/解析/符号分析，可以把它自动化并扩展到更多包。

### 5.2 设想形态

1. **自动生成 profile / preload 建议**
   - 输入：包的 `bin` 入口、`-e`/`--version`/`help`/子命令等 argv 形态、作者可选提示；
   - 过程：Reku reach 按形态计算可达模块闭包 + 过滤 `compile_time_effects`；生成 manifest `profiles` 与 `preload` 草稿（`confidence` 不足则只给建议不写入）；
   - 输出：`raku-pm precomp plan` / `reku reach --profile-suggest` 人类可读报告 + JSON，作者一键接受写入 `META6` 扩展。
2. **重模块诊断**
   - 报告：`-e '1+1'` 加载 80 个模块，但入口 reachable 仅 12 个；哪些顶层 `use` 导致多余加载、哪些模块只在冷门子命令用；
   - 给模块作者看“你的 CLIs 热路径负担”。
3. **自动减重补丁（接 Reku Fix 方向）**
   - 对 `use` → 函数内 `require`/延迟加载生成 codemod 建议（必须语义审查；不确定的只 review）；
   - 应用后 Precache 差分验证：stdout/stderr/exit 与直跑逐字节一致 + 启动耗时/加载模块数对比；
   - 成功案例可沉淀为清单/模板（如 CLI 包 lazy-load 最佳实践）。
4. **包级/项目级常用 profile 模板**
   - 对常见框架入口（CLI、REPL、脚本命令）给出 profile 模板，减少作者理解 `match.argv`/adapter 协议的成本。

### 5.3 边界

- 静态分析只作“分区/建议”，不作正确性依据（沿用 DESIGN §11.3 硬边界）；
- 延迟加载会改变编译期副作用时机（BEGIN/trait），codemod 必须保守；
- 不侵入包源码，只在用户显式执行建议/补丁时改工作区（或输出 diff）。

### 5.4 成功指标

- 新接入包生成可用的 profile/preload 草稿 ≥ 80% 无需手改即可通过 manifest 校验；
- 典型 CLI 包应用建议后热/冷路径加载模块数下降 ≥ 30%，Precache 差分验证 100% 一致；
- 作者从“需要读懂全部协议”降到“确认一份建议”。

### 5.5 已落地（v0.16.0 → v0.17.0，2026-12-18）

- **Reku 侧（1.19.0）**：
  - `reku reach` 区分 eager（顶层 `use` / 顶层或 BEGIN/CHECK/INIT 相位 `require`）与 lazy（routine/block 内 `require`）闭包，输出 `eager_reachable_modules` / `lazy_reachable_modules` / `lazy_requires`（含 `routine`）；
  - `reach --profile-suggest`：`preload` 使用 eager 闭包，保留 `reachable_modules` 全量并给出 lazy 边界与 warning；
  - 新增 `Reku::Lazy` + `reku lazy <文件|目录> [--check] [--write] [--diff] [--json]`：保守延迟加载 codemod（模块无导出/无编译期副作用/仅 routine body 内限定调用 → 移除顶层 use + routine 开头 require；其他仅 review；子进程 Parse 验证）；
  - 测试：`t/29-lazy-codemod.rakutest` 76 断言（含写后 stdout/stderr/exit 与直跑一致）。
- **Precache 侧（0.17.0）**：`Precache::Suggest` + `precache-suggest`：
  - 消费 eager/lazy 字段并聚合 `lazy_reachable_modules` / `lazy_requires`（附 entry/routine）；`preload` 仅覆盖 eager 闭包；
  - `heavy_modules` 增加 `eager`/`eager_in`；`profiles_draft` 增加 `subcommand` argv 分支模板（共 4 个）；lazy warning；
  - 多入口 shared/union、META6 草稿（`write_ready` 仅 confidence=certain）、Reku 缺失/失败透明降级保持；
  - 测试：`t/18-suggest.rakutest` 94 断言。
- **Precache 侧（0.20.0）**：`profiles_draft` 自动生成可执行 profile 绑定：
  - 按 META6 包名生成项目本地 adapter 模块（`<Pkg>::PrecacheAdapter`，`exec-profile` handler 通过 `req<direct>` 执行入口并返回结构化 out/err/exit）；
  - `profiles_draft` 新增 `executable`/`adapter`（`module`/`handler`/`file`/`provides`/`source`）/`bindings`（4 模板）/`profiles`（可直接落入 `raku-pm.precache.profiles`）；
  - `meta6_draft` 自动包含 adapter `provides` 与 `profiles`（仍不自动写文件；warning 提示落地 `adapter.source` 并合并 provides）；
  - `precache exec`（shim → daemon → ProfileWorker）透传 `direct` 入口绝对路径，旧 adapter 忽略该字段保持兼容；
  - 测试：新增 `t/21-suggest-bindings.rakutest`（33 断言，含 manifest 校验与真实 daemon `precache exec` e2e）。
- **实验 6 复测**：见 [`PRECOMP-EXPERIMENTS-2026-12-18.md`](PRECOMP-EXPERIMENTS-2026-12-18.md) §5；Rakuish preload 99→eager 1/lazy 98，raku-pm 43→eager 15/lazy 28；confidence 仍为 `static-incomplete`，故只作建议草稿，不自动写 META6。

---

## 6. 方向五（P5）：Zygote / 进程镜像——突破 1.5s 地板

### 6.1 为什么这是天花板方向

实测显示 77% 启动成本是模块反序列化，预编译文件消不掉每次新进程的反序列化。常驻 worker 只救“重复调用”，救不了 `raku script.raku` 这类一次性进程。要提升全生态地板，需要进程级复用：

- **A. POSIX zygote / fork 池（用户态可行，Precache 体系内可交付）**
  - daemon 内（或独立 zygote 服务）加载基础树：CORE setting + 项目 preload/常见模块；
  - 每个 isolated 请求 `fork()` 子进程执行，完成后退出；写时复制共享已反序列化堆；
  - 预期：隔离请求启动从 ~1.5s 降到毫秒–几十毫秒级；多请求共享内存显著降低 350–450MB/worker × N 的常驻成本；
  - 作为 `zygote` 隔离档位与现有 shared/recycled/isolated 并列：比 shared 安全（子进程用完即弃，父进程不被污染），比 isolated 快（无需重新加载）；
  - 适用平台：Linux / macOS / WSL（先做）；Windows 无 fork，保持现有模式或等 heap snapshot。
  - **关键可行性验证**：MoarVM 在加载 setting 后是否允许安全 fork？运行时可能有 GC/事件循环/调度线程/文件句柄/锁状态，子进程内 EVAL 是否稳定；需要原型验证（单请求、超时、崩溃、并发、文件描述符清理）。如果不安全，则只能在启动后、起线程前的受限时机 fork，或放弃转 B。
- **B. MoarVM startup / heap snapshot（上游级，长期）**
  - 加载后堆镜像序列化（类似 Smalltalk image / V8 startup snapshot / SBCL core），新进程 mmap 恢复；
  - 使每个 `raku` 进程（包括直接调 `raku`、非 Precache 用户）跳过 setting 构建 + precomp 反序列化；
  - 难点：对象图/GC roots/代码对象/JIT 状态/原生句柄/线程/FFI/动态符号；只适合作为 RFC + 小原型争取上游合作或 grant，不要在没有上游参与时承诺。
- **C. 其他进程级思路（备选）**
  - Windows：研究 Job Object/进程挂起无法实现 COW fork，只能依赖 B 或继续 spawn；
  - 常驻进程“预热池”扩容 + 蓝绿已有；zygote 主要解决隔离/内存/冷隔离请求。

### 6.2 成功指标与风险

- Zygote 原型（Linux）：fork 子进程内执行 1000 次不同 EVAL/脚本片段，输出与直跑逐字节一致，0 状态泄漏；隔离请求延迟 ≤ 100ms（不含客户端）；
- 内存：N 个并发 zygote 子进程总 RSS 增量远小于 N × 400MB（COW 共享生效）；
- 风险：fork 安全性、与 daemon 多线程模型冲突、Windows 不可用、维护分支复杂；以实验报告决定是否产品化。

---

## 7. 方向六（P6）：原生薄 shim——打通 G1 的最后一公里

### 7.1 现状痛点

- warm 端到端 ~0.5s 中，Raku 写的 shim 占 0.3–0.5s；daemon 内 eval 只需 6–7ms；
- 脚本模式 `precache run --manifest` warm ~2.0s 反而比直跑 ~1.1s 慢（shim + 子进程）；launcher 只能默认直跑、Precache 必须 opt-in；
- 设计 G1 的 P50 ≤ 80ms 目前被客户端成本卡住，而不是 daemon/worker。

### 7.2 设想

- 用 Rust/Go/C 写一个跨平台小客户端（Windows `.exe`，Linux/macOS 同二进制），仅做：读 runtime.json → loopback TCP 握手/发送帧/流式转发/降级 exec；
- 目标自身启动 + 握手 < 20ms；不加载任何 Raku 模块；
- 分发：GitHub Releases / RakuPM 可选安装，Raku 脚本 shim 保留作兼容回退（找不到原生客户端时仍可用）；
- 一旦实现：
  - `-e` warm 有望 ~0.1–0.15s，逼近 68ms eval 天花板；
  - 脚本/launcher 模式可能转正，Precache 才可能从 opt-in 变默认；
  - `precache doctor/status` 的冷启动体验同步改善。
- 风险：多语言维护、签名/杀软误报、跨平台构建矩阵；先做最小协议客户端（仅 hello/eval/profile-exec/run-manifest 转发），协议不变。

### 7.3 成功指标

- shim 自身耗时（空载握手+返回）P95 ≤ 20ms；
- `-e` warm 端到端中位 ≤ 150ms（目标逼近 G1 80–100ms）；
- 脚本/launcher 模式不再出现“走 Precache 比直跑慢”的负收益场景（至少常见短脚本场景持平或更快）。

---

## 8. 建议的验证顺序（先做实验，不先承诺）

| 顺序 | 实验 | 目的 | 产出 | 状态（2026-12-18） |
|---|---|---|---|---|
| 1 | `.precomp` 跨路径/跨机铺开实验（Windows ↔ WSL/Linux 各做 A→B 路径与跨目录复制） | 判断 P1 是“直接分发”还是“需上游相对化” | 实验记录 + 结论（含失败样本/路径字符串扫描） | ✅ 已完成：不可直接跨路径重定位（内嵌绝对路径；A→B 重新编译，旧 precomp 闲置）；见实验报告 §1 |
| 2 | 同源码不同目录/时间编译两次比较 `.precomp` 内容 | 判断可复现性 | 差异分类报告（时间戳/路径/顺序/其他） | ✅ 已完成：同路径重编字节一致；不同路径 76 字节差异（头部摘要 + 绝对路径）；见实验报告 §2 |
| 3 | `precache explain` 最小版：基于 `RAKUDO_MODULE_DEBUG=1` 日志 + `.precomp` 元数据还原一次重编原因 | 验证 P2 数据可得性 | 1 个项目的解释报告样例 | ✅ 已落地（超出最小版）：`Precache::XRay` + `precache-xray`（v0.11.0，schema `precache-xray-1`，t/14）；CI `bench --assert` 与 doctor/explain 整合待补 |
| 4 | POSIX fork 原型（单文件脚本简化版）：加载 setting 后 fork 子进程执行并退出 | 验证 P5 可行性 | 安全性/稳定性/延迟/内存记录；决定是否继续 | ✅ 已完成并判定止损：fork+exit 50/50 通过，fork+EVAL 第 6–12 轮挂死；见实验报告 §3 |
| 5 | 原生 shim 最小原型（仅 hello/eval/profile-exec 转发） | 验证 P6 收益 | 与 Raku shim 的耗时对比 | ⬜ 未开始 |
| 6 | Reku reach 对 1 个真实包的 argv 形态闭包分析 | 验证 P4 自动 profile 精度 | 闭包/confidence 报告 | ◐ 进展：Rakuish `bin/rakuish` 全量 99/106 → eager preload 1 / lazy 98 / lazy_requires 170；raku-pm 43/44 → eager 15 / lazy 28 / lazy_requires 14；仍因动态 require 为 `static-incomplete`；evolve：Reach 已区分 eager/lazy，`reku lazy` codemod 已落地（见实验报告 §5） |

每个实验都给“继续/止损”判据；未验证前不把任何方向写进稳定承诺。

---

## 9. 建议路线图（在现有 T5.1 之后的扩展版）

| 阶段 | 内容 | 主要交付 | 验收 | 状态（2026-12-18） |
|---|---|---|---|---|
| 近期（2–4 周） | 实验 1–4 + X-Ray 最小版 + 自动 profile 精度评估 | 实验报告；`precache explain` 原型；与上游沟通材料 | 明确 P1/P5 可行性结论 | ◐ 大部分完成：实验 1–4 完成并出报告（P1 受阻/P5 止损）；X-Ray 最小版已落地并超预期（独立 CLI，v0.11.0）；自动 profile 精度评估（实验 6）未做 |
| 中期（1–3 个月） | 若 V1/V2 通过：RakuPM 本地 CAS + 远端拉取/上传原型（Top N 包，先单平台）；X-Ray 接入 doctor/CI；事件监听原型；原生 shim MVP | RakuPM/Reku/Precache 各自 semver 更新；端到端演示 | 同平台 bundle 复用；CI 冷跑耗时下降；shim P95 达标 | ◐ 部分转向：V1/V2 判定不可直接分发，P1 远端/CAS 暂缓（待 RakuPM 最终路径复核 + 上游相对化）；已提前完成 P3 轮询/预热/worker 联动 + Reku deps + Prof 联动；X-Ray 未接 CI；真文件监听与原生 shim 未做 |
| 长期（3–6 个月+） | 远端制品库/签名/多平台矩阵；zygote 产品化（POSIX）；自动减重 codemod；MoarVM heap snapshot RFC/原型 | 生态级预编译制品服务或工具链标准 | 新机冷启动 ≤ 10s；隔离请求毫秒级；预编译回归可诊断 | ⬜ 未开始：zygote 用户态已止损（仅保留上游 atfork / heap snapshot 研究）；P1 远端、P4 自动减重、P6 原生 shim 待做 |

说明：你现有 `TOOLCHAIN-INTEGRATION-PLAN.md` 的 Phase 5 T5.1「跨机器预编译包（Raku Wheel）」就是 P1 的起点，本方案建议把它升级为正式主线并补齐确定性/签名/信任链；P2/P4/P6 是低成本高杠杆配套；P5 是研究型高天花板选项。

---

## 10. 风险与边界总表

| 风险 | 方向 | 缓解 |
|---|---|---|
| `.precomp` 路径绑定导致跨机不可用 | P1 | 先做 V1 实验；不行则走上游 RFC 或限定同路径 CI 缓存 |
| 产物非确定性/含本机信息 | P1 | V2 实验分类；manifest 排除非确定字段；不稳定模块不进远端缓存 |
| 预编译制品供应链攻击/损坏 | P1 | 签名 + digest + 平台校验 + smoke test + 默认仅信任本地/显式源 |
| 版本矩阵膨胀/磁盘占用 | P1 | 只做 Top N；当前+上一版本；LRU/GC；bundle 压缩/去重 |
| 监听成本/与编辑器冲突/重编风暴 | P3 | 默认关闭/项目 opt-in；忽略目录；防抖/合并/取消；低优先级 |
| Reku 静态分析不完整导致错误 profile | P4 | `confidence != certain` 只建议不写入；只作分区不作正确性依据；差分验证 |
| MoarVM fork 不安全/线程状态问题 | P5 | 先做原型验证；限定单线程/受限时机；不行则止损转 heap snapshot RFC |
| Windows 无 fork | P5 | 先 POSIX/WSL；Windows 保留现状或等上游镜像方案 |
| 原生 shim 维护成本/杀软误报 | P6 | 最小协议客户端 + Raku shim 保留回退；签名发布；CI 多平台构建 |
| 任何新路径破坏 G5/不重复副作用 | 全部 | 所有加速路径失败透明直跑；一次请求只执行一次；测试矩阵继续覆盖 |

---

## 11. 一句话结论

**预编译方向的下一跃，不是继续加缓存，而是：把预编译产物变成可分发、可验证、可复现的制品（P1）；把失效变成可解释、可预测、后台消化的过程（P2/P3）；把冷启动成本通过自动减重、zygote 和原生客户端推到新地板（P4/P5/P6）。** 先跑通第 8 节的 4 个关键实验，再决定哪个方向投入产品化。
