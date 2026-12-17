# Precache 语义 Profile 接入路线图（Rakuish 首个用例）

> 状态：已实施（2026-12-17）
> 关联：`docs/TOOLCHAIN-INTEGRATION-PLAN.md`（Phase 5 预留接口的落地细化）
> 目标：在“默认直跑、Precache 显式 opt-in”的前提下，让复杂项目（Rakuish）把
> 高频、受限语义入口（`rakuish -e '<Tier1 简单表达式>'`）常驻化，同时保持 Precache
> 核心通用、Rakuish 语义自足、任何失败只回退直跑一次。

## 1. 背景与结论

- 通用 `precache run --manifest` 脚本模式要保 `MAIN/exit/@*ARGS/cwd/stdin` 语义，
  worker 内 preload 传不到子 `raku` 进程；实测真实 Rakuish 安装后 launcher 直跑
  约 1.1 s、`run --manifest` warm 约 2.0 s（负收益）→ launcher 已改为默认直跑、
  显式 opt-in。
- 常驻 worker 内 EVAL 路径（`precache -e`）warm 约 0.41 s；Rakuish::Tier1::run-e
  在已加载进程内净开销约 22–26 ms，语义 profile 化后 warm 预期约 0.45–0.50 s。
- 通用 worker 的 preload 是运行期 `require ::($m)`，不会把模块内 `our sub` 绑定到
  EVAL 的编译期符号表（EVAL 里 `use/require` 每次 ~1.5 s）。因此需要 Precache 在
  worker 编译期生成 bootstrap 做 `use <adapter>` 绑定。

## 2. 双方职责（一起发力）

### Precache 侧（通用底座，不含 Rakuish 业务）

1. 读取/校验 manifest `profiles`（adapter module/handler、protocol、match、
   preload、isolation、warm）；adapter module 必须在 manifest `provides` 中。
2. 通用 `precache exec --manifest <path> --direct <entry-script> -- <argv...>`：
   按 manifest profile 的声明式 `match.argv` 匹配原始 argv；
   - 命中 → 请求 daemon `op=profile-exec`；
   - 不命中/校验失败/worker 失败/适配器返回 fallback → 只直跑原命令一次（G5）；
3. 生成 profile worker bootstrap 并在编译期 `use <adapter模块>` 绑定 Callable；
   profile worker 池复用、超时强杀、异常退出、轮换/清理；
4. 结构化协议：adapter 返回
   `%( fallback => True, reason => ... )` 或
   `%( fallback => False, exit => Int, out => Str, err => Str )`；
   流式 chunk → 客户端 stdout/stderr，done → exit code；
5. status/doctor/metrics 按 profile 展示 hits/fallbacks/last_reason/worker 数；
6. 不解析 Rakuish 的 CLI/渲染/Tier1 规则。

### Rakuish 侧（语义自足）

1. `Rakuish::Precache::exec-profile(%req)` 适配模块：
   - 自己捕获 `$*OUT/$*ERR`，调用 `Rakuish::Tier1::run-e`，返回结构化结果；
   - 保留 `Out[n] = ...` 渲染、错误文案、退出码、audit 行为；
   - `Tier1` 返回 `Nil` → `fallback => True`；`client_tty` 为真也回退（与 Tier1
     直跑在终端下走完整 CLI 的既有行为一致）；
2. `META6.json` 的 `raku-pm.precache.profiles` 声明 `tier1-eval`：
   ```json
   "profiles": {
     "tier1-eval": {
       "adapter": { "module": "Rakuish::Precache", "handler": "exec-profile" },
       "protocol": 1,
       "match": { "argv": ["-e", { "bind": "code" }], "exact": true },
       "isolation": "shared",
       "warm": true
     }
   }
   ```
3. 单测对拍直跑 `bin/rakuish -e` 的 stdout/stderr/exit；不接的输入回退。
4. Rakuish 不实现 socket/daemon/协议。

### RakuPM 侧（事实层与 launcher）

1. `raku-pm.precache.profiles` 校验并写入 `precomp-manifest.json`；`bundle-id`
   纳入 `profiles`（无 profiles 时保持旧 bundle_id 不变，兼容已有 bundle）；
2. launcher 显式 opt-in（`RAKUPM_PRECACHE` 非空且非 0）时调用通用
   `precache exec --manifest "$MANIFEST" --direct "$SRC" -- "$@"`；默认仍直跑；
3. `run --manifest` 保留为显式脚本接口（默认不被 launcher 使用）。

## 3. 分步实施

- **S0 契约与路线图** ✅：本文档 + manifest/profile schema + `precache exec` 契约；
  同步写入 `Precache/docs/HANDOFF.md` 与 `raku-pm/docs/precomp-manifest-contract.md`。
- **S1 Rakuish 适配模块** ✅：`Rakuish::Precache::exec-profile` 结构化结果 + META6
  `profiles.tier1-eval` + `t/128-precache-profile.t`（28 断言；含 `exit`/`quit`
  进程级退出回退，避免杀死常驻 worker）；Rakuish 1.35.3。
- **S2 RakuPM 事实层** ✅：`Precomp` / `PrecompManifest` 透传/校验 profiles 与
  条件 bundle_id；`t/precomp-profiles.t`（14 断言）；RakuPM 1.15.0。
- **S3 Precache 消费侧** ✅：`Precache::Manifest` 校验 profiles + `match-profile`；
  `Precache::ProfileWorker` 结构化协议；daemon `profile-exec`；shim
  `precache exec`；status/doctor/metrics；`t/13-profile-exec.rakutest`（38 断言）；
  Precache 0.10.0（保留 `run --manifest` 兼容）。
- **S4 launcher 接线** ✅：bash/.bat/.ps1 opt-in 分派到 `precache exec --manifest
  --direct`；默认仍直跑；`t/precomp-install.t` 与模板测试更新。
- **S5 真实 Rakuish 端到端与基准** ✅：见 §5。
- **S6 收口** ✅：版本/Changes/README/HANDOFF 更新；RakuPM `t/*.t` 108 套全绿；
  Precache `t/01–t/13` 全绿；WSL（FedoraLinux-45）抽测 Precache `t/13`
  38/38、RakuPM `t/precomp-profiles` 14/14。注：RakuPM 1.14.0 已提交的
  `xt/41` 基线未在本次改动后重跑（本次仅改 ShellTemplates 模板与 Precomp 计划字段）。

## 4. 验收矩阵

| 类别 | 用例 |
|---|---|
| Adapter | `1+1` → `Out[1] = 2`/exit 0；`say 6*7` → `42`；运行期错误输出/exit 与直跑一致；`ls`/`;`/声明 → fallback；tty → fallback |
| Manifest | 合法 profiles 通过；adapter 不在 provides → 拒绝；非法 handler/protocol/match → 拒绝；无 profiles 时旧 bundle_id 不变 |
| Exec | 命中 profile 走 worker；无匹配/坏 manifest/daemon 不在 → 直跑一次且 exit/参数/cwd/stdin 正确；adapter fallback 不重复副作用 |
| Launcher | 默认直跑；opt-in 走 `precache exec`；`RAKUPM_PRECACHE=0`/`PRECACHE_DISABLE=1` 直跑；exit 42 不重跑 |
| 运维 | status/doctor 显示 profile/worker/hits/fallbacks/last_reason；metrics 记录 op=profile-exec |
| 性能 | 真实 Rakuish `-e '1+1'` warm 中位、冷启动、回本点；与直跑对比 |

## 5. 实施结果与实测（2026-12-17，Windows / Rakudo 2026.11）

真实安装：从 `C:\Users\Administrator\rakuish`（v1.35.3，含 `Rakuish::Precache`
与 `profiles.tier1-eval`）用 RakuPM 安装到临时 target；`manifest.json` 带
`profiles.tier1-eval`（adapter=`Rakuish::Precache::exec-profile`、protocol=1、
match=`["-e", {bind:"code"}]` exact、preload 继承 3 模块、isolation=shared），
`precomp_ok=true`；RakuPM 生成 `.bat` launcher 含
`precache exec --manifest "$MANIFEST" --direct "$SRC" -- "$@"`。

| 项 | 结果 |
|---|---|
| 直跑默认 launcher `-e '1+1'`（5 次） | 0.897–0.954 s，中位 **0.946 s**；输出 `Out[1] = 2`、exit 0 |
| opt-in `RAKUPM_PRECACHE=<precache 客户端>` `-e '1+1'` 冷启动 | **5.315 s**（首次拉起 profile worker） |
| 同上 warm（7 次） | 0.485–0.540 s，中位 **0.508 s**、最小 0.485 s；输出/exit 一致 |
| 语义对拍 `say 6*7` | exit 0、输出 `42` |
| 语义对拍 `1/0` | stdout/stderr/exit 与直跑逐字节一致（错误由 adapter 结构化返回） |
| `-e 'exit 42'` | adapter 判定 process_exit_fallback → 直跑一次，exit **42**（worker 存活） |
| `-e 'ls'`（Tier1 不接） | adapter fallback → 直跑一次，输出/exit 与直跑一致 |
| 默认 launcher（未设 `RAKUPM_PRECACHE`） | 仍直跑，输出 `Out[1] = 2` |
| status | `hits=12 failures=2 profile_workers=1 last=profile_fallback`，bundle preload_count=3 |
| 测试 | Precache t/01–t/13 全绿（t/10 修 Windows 环境变量泄漏后 16/16）；RakuPM t/108 套全绿；Rakuish t/128 28/28，t/51/53/37/125 全绿；WSL 抽测 t/13 38/38 + precomp-profiles 14/14 |

结论：相对直跑 launcher，热路径约 **1.86×** 提速（省约 0.44 s/次）；冷启动
5.3 s 约需 12 次调用回本；失败/不接输入/进程级退出均只回退直跑一次，worker
保持可复用，符合 G5。
