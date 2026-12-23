# RakuPM × Reku × Precache 工具链整合与预编译加载实施路线图

> **后续（2026-12-23，Precache v0.24.0）**：本文是 2026-12-17 的历史实施计划（已实施）。Precache 已于 0.24.0 收窄为**预编译兜底工具集**（见 `STARTUP-AB-EVIDENCE.md`），文中「常驻加速层」措辞指收窄前假设，仅作历史上下文保留。

> 状态：已实施（2026-12-17）—— Reku 1.6.0 / RakuPM 1.14.0 / Precache 0.9.0 / Rakuish 1.35.2
> 验收：Windows 全套回归 + 真实 Rakuish 安装链路 + WSL 第二平台端到端均通过；
> 实施偏差备忘见文末“实施记录（2026-12-17）”。
> 适用对象：接手实施的 AI / 开发者
> 仓库：
> - RakuPM（包管理器 / 编排入口）：`C:\Users\Administrator\raku-pm`（基线 v1.12.2，commit `64e8e88`）
> - Reku（静态分析引擎）：`C:\Users\Administrator\Reku`（基线 v1.5.2，commit `6cd8546`）
> - Precache（预编译产物 / 常驻加速层）：`C:\Users\Administrator\Precache`（基线 v0.8.1，commit `0cba3f6`）
> - Rakuish（首个接入用例）：`C:\Users\Administrator\rakuish`（基线 v1.35.0，commit `0df0378`）
> - 运行环境：Windows 本机 `C:/rakudo/bin/raku.exe`；Linux/WSL 作为第二平台验收。

---

## 1. 背景与现状基线

### 1.1 已有事实

- **RakuPM 已有安装器 launcher**：
  - `lib/RakuPM/Installer.rakumod` 的 `write-dist-wrapper`（约 L1021）在安装时为每个 `bin` 入口生成启动器；
  - 模板在 `lib/RakuPM/Installer/ShellTemplates.rakumod`：
    `dist-bash-body`、`dist-win-bat-body`、`dist-win-ps1-body`；
  - 启动器已负责设置 `RAKULIB=inst#<prefix>/site`（保留用户原有 `RAKULIB`），并回退 PATH 的 `raku` 到安装时绝对路径；Windows `.bat` 已处理 `errorlevel` 1 不得误重试。
- **Reku 已被拆出 RakuPM**，现有 CLI 能力：`check` / `fmt` / `lint` / `types` / `reach`，其中 `reku reach <entry> <root> --mode=eval --json` 已被 Precache 消费；生产环境的 `reach` 输出包含 `reachable_modules` / `unreachable_modules` / `confidence` / `unresolved` / `content_digest`。
- **Precache 已有**：
  - `Precache::Preload`（source 优先级：`PRECACHE_PRELOAD` > `precache.json` 的 `preload` > `precache.json` 的 `reach`（调 Reku）> none）；
  - daemon + 常驻 worker：启动时解析 preload 并写 `preload.json`，worker argv 带 `-I<include…>` 与 preload CSV，逐个 `require ::($m)`；worker-hello 返回 `preloaded` / `preload_failed`；
  - `precache -e` / script 形态 shim；G5 任何失败透明降级直跑；
  - v0.8.1 已修：doctor `reach.unresolved=0` 误计数、daemon 主循环 `sleep 1 → 0.05` 唤醒延迟。
- **Rakuish 已完成 M6 Tier 1**：
  - 新增 `Rakuish::Tier1`（`bin/rakuish` 在 `require CLI` 前试跑 `run-e`）；
  - 简单 `-e '1+1'` 只加载 `Rakuish::Tier1` / `Rakuish::Audit` / `Rakuish::Startup` 3 个本地模块；
  - `rakuish/precache.json` 已存在，reach 入口为 `lib/Rakuish/Tier1.rakumod`，Reku 输出 3 可达 / `confidence=certain` / `unresolved=0`；
  - 实测：`rakuish -e '1+1'` 直跑约 0.97 s（此前基线）；Precache daemon 内 eval 6–7 ms，warm 端到端约 0.44–0.58 s。

### 1.2 当前缺口

1. RakuPM 仍有从 Reku 拆出前的静态分析/源码扫描重复实现（候选：`SourceFiles` / `Lint` / `Fmt` / `Fmt::*`；`CliCheck` 是 RAKULIB 诊断，保留），尚未统一调用 Reku。
2. RakuPM 安装时没有生成**预编译包 manifest**，也没有按平台 tag 管理预编译产物。
3. RakuPM 生成的 `bin` 启动器只直跑 `raku`，没有 Precache 分派。
4. Precache 只认 `precache.json` / env / Reku reach，不认 RakuPM 安装 manifest；也没有“按 manifest 运行一个入口/脚本”的接口。
5. 还没有“常驻 Precace 服务按 RakuPM 规定好的包预加载并运行程序”的端到端闭环。

---

## 2. 总目标与验收指标

### 2.1 总目标

建立三层独立发行、统一编排的体系：

```
META6（作者写的包：标准字段 + 可选的加速意图）
  ↓ raku-pm install / precomp
RakuPM 生成的事实层：平台预编译 bundle + precomp-manifest.json + ledger/lock
  ↓ 安装时
RakuPM 生成的 bin launcher（bash/.bat/.ps1）→ Precache run --manifest ...
  ↓ 运行时
Precache 常驻 daemon + worker：校验 manifest，加载预编译包/preload，执行入口；失败 G5 回退 raku
```

### 2.2 必须满足的验收

- **RakuPM 去重**：RakuPM 自身不再保留 Reku 已承接的 `check/fmt/lint` 实现；旧 CLI 命令名保留为适配器转发；RakuPM 在 Reku 未安装时仍能正常安装/卸载其他包（不引入循环依赖）。
- **平台预编译**：`raku-pm install` 在当前环境按平台 tag 生成预编译 bundle + manifest；Windows 与 Linux/WSL 生成的 tag 不同；manifest 不匹配（Raku/Moar 版本、backend、OS/arch、source/deps digest）一律拒绝复用并回退现场编译。
- **bin 启动器注入**：为每个安装的 Raku `bin` 生成 bash / `.bat` / `.ps1` launcher，优先调 Precache；Precache 不可用、daemon 没起、manifest 失效或 `RAKUPM_PRECACHE=0`/`PRECACHE_DISABLE=1` 时透明直跑 `raku`，stdout/stderr/exit code/argv/cwd/stdin 语义不变。
- **Precache 常驻加载**：daemon 读取 RakuPM manifest（及项目 `precache.json`/Reku reach）得到 preload；worker 启动带预编译包 include/precomp，能做到跨请求命中；status/doctor 展示包/bundle/preload 摘要。
- **G5 回退**：任何加速层故障不得让程序运行失败或输出错乱；一次请求只运行一次（不能出现“失败后重复执行副作用”）。
- **不破坏现有保护**：
  - `rakuish -e '1+1'` 仍走 Tier 1 快路径（本地模块 3 个，不因接入 Precache 退化）；
  - RakuPM Windows `.bat` 必须 ASCII 注释、CRLF、正确处理 `errorlevel`；
  - 所有仓库按 semver 升版并保持各自的版本同步点/tests 绿色。

### 2.3 非目标（后续阶段）

- 不在本阶段实现跨机“Raku Wheel”市场：跨机器预编译产物分发、路径重定位、签名/信任链、CI 平台矩阵构建放到 Phase 5。
- 不改 Rakuish 的 Session/role 冻结结构；不为 Rakuish REPL 强行套 Precache，REPL 的 Eval worker 接线单独评估。

---

## 3. 架构与职责边界

| 组件 | 负责 | 不负责 |
|---|---|---|
| **RakuPM** | 包解析/安装/卸载、lock/ledger、前缀/store、校验作者 `META6` 扩展、安装时预编译与 manifest 生成、生成 bin launcher、维护预编译 GC、adapter 调用 Reku/Precache | 不实现静态分析算法；不实现 daemon/worker/eval 协议；不把 Reku/Precache 作为编译期硬依赖 |
| **Reku** | 源码文件枚举、解析、lint/fmt/types/check、`reach` 可达集 JSON；保持 CLI/JSON 契约 | 不碰包安装、不碰预编译产物与 daemon |
| **Precache** | 消费 manifest/preload/reach、常驻 daemon、worker 池与隔离/超时/轮换、manifest 校验、`run`/`-e`/script 执行、G5 回退、status/doctor | 不解析 META6、不决定装哪个版本、不写 ledger、不修改包源码 |

### 3.1 依赖方向（禁止反转）

```
RakuPM ──CLI/JSON──> Reku
RakuPM ──生成的 manifest / launcher──> Precache（运行时）
Precache ──CLI/JSON──> Reku（仅现有 reach 解析时需要）
RakuPM 不 `use Reku` / 不 `use Precache` 作为强制编译依赖（可做可选探测/子进程）
```

`raku-pm install Reku` / `install Precache` 必须在它们未安装时也能工作。

---

## 4. 数据契约（权威定义，实施时按此实现）

### 4.1 包作者：`META6.json` 可选扩展

在包的 `META6.json` 中允许可选键 `raku-pm`（RakuPM 校验，zef/Rakudo 忽略未知键）：

```json
{
  "raku-pm": {
    "precache": {
      "entry": "lib/Rakuish/Tier1.rakumod",
      "mode": "eval",
      "preload": ["Rakuish::Audit", "Rakuish::Startup", "Rakuish::Tier1"],
      "isolation": "auto",
      "warm": true
    }
  }
}
```

字段定义：

| 字段 | 类型 | 默认 | 约束 |
|---|---|---|---|
| `entry` | Str | 无 | 相对包根、必须位于本包 `provides` 或 `bin` 入口范围内；存在才可用于 Reku reach / precompile 入口 |
| `mode` | Str | `eval` | 目前允许 `eval`（透传 Reku） |
| `preload` | Array<Str> | `[]` | 模块名；安装后可校验是否在本包 `provides` 或依赖闭包中，不在则警告不致命 |
| `isolation` | Str | `auto` | `auto|shared|recycled|isolated`；**只是作者提示**，Precache 静态分级仍可降级为更安全模式 |
| `warm` | Bool | `false` | 安装后是否允许/建议立即预热 |

无该扩展块时 RakuPM 仍生成 manifest（`preload` 默认由 `provides` / Reku reach 推导）。

### 4.2 生成的预编译包 manifest：`precomp-manifest.json`

存放位置（实现可微调目录名，但必须是稳定根 + 平台 tag + bundle_id 三层）：

```
<prefix>/precomp/
  raku-<rakuver>_moar-<moarver>_<backend>_<os>-<arch>/
    <package>-<version>-<src-digest8>/manifest.json
    .../precomp/...（Raku precomp 缓存文件）
```

最小字段（`schema: 1`）：

```json
{
  "schema": 1,
  "package": "Rakuish",
  "version": "1.35.0",
  "auth": "zef:skyter10086",
  "bundle_id": "sha1-or-sha256:...",
  "platform": {
    "raku": "2026.11",
    "moar": "2026.11",
    "backend": "moar",
    "os": "win",
    "arch": "x64",
    "tag": "raku-2026.11_moar-2026.11_moar_win-x64"
  },
  "install_root": "C:/Users/Administrator/.raku-pm/site",
  "source_digest": "sha1:...",
  "deps_digest": "sha1:...",
  "entry": "lib/Rakuish/Tier1.rakumod",
  "mode": "eval",
  "preload": ["Rakuish::Audit", "Rakuish::Startup", "Rakuish::Tier1"],
  "isolation": "auto",
  "provides": {
    "Rakuish::Tier1": {
      "source": "lib/Rakuish/Tier1.rakumod",
      "precomp": "precomp/<relpath>"
    }
  },
  "bins": [
    { "name": "rakuish", "source": "bin/rakuish" }
  ],
  "created_at": "2026-12-17T..."
}
```

规则：

- `platform.tag` 必须包含 Rakudo 版本、MoarVM 版本、backend、OS、arch；OS 名称归一化（Windows `win`、Linux `linux`、macOS `mac`，参考 Precache `Snapshot` 现有归一化）。
- `provides.source` / `precomp` 相对包/store 根，**禁止**把机器绝对路径写进必须字段之外；`install_root` 只作校验/诊断用。
- 校验键：`raku`、`moar`、`backend`、`os`、`arch`、`source_digest`、`deps_digest` 必须全部相等；任一不等 = cache miss（回退现场编译，不报错中断）。
- 写入必须原子：临时目录写完后 rename；manifest 最后落盘；校验和写入/校验。
- 平台不匹配的 bundle 不得被 Precache 加载。

### 4.3 项目运行配置

复用现有项目根 `precache.json`（Precache 已读它，不新增必选文件）：

```json
{
  "reach": { "entry": "lib/Rakuish/Tier1.rakumod", "mode": "eval" },
  "include": ["lib"],
  "precache": {
    "isolation": "shared",
    "autostart": false,
    "fallback": "direct",
    "preload": ["Rakuish::Audit", "Rakuish::Startup", "Rakuish::Tier1"]
  }
}
```

优先级与兼容：

- 现有 `Precache::Preload` 的优先级保持：`PRECACHE_PRELOAD` > `precache.json` `preload` > `precache.json` `reach` > RakuPM manifest > none；
  新增 RakuPM manifest 来源应作为 fallback/补充（当项目/环境未显式给清单时使用）；
- `precache.autostart` / `isolation` / `fallback` 只影响本项目的 Precache 行为，不写入包 manifest 的事实字段。

### 4.4 Precache 新接口契约：`precache run`

在现有 shim 能力（`-e`、script）之外新增按 manifest 启动入口：

```
precache run --manifest <path/to/precomp-manifest.json> -- <entry-script> [args...]
```

要求：

- 客户端：解析 `--manifest` 存在性；请求 daemon；daemon 不在/协议错/超时 → 直接执行
  `raku <entry-script> [args...]`（或调用方传入的 `--raku` 路径）并保留 exit code；不 die。
- daemon 侧新增 op（如 `run-manifest` / `exec-manifest`）：
  - 校验 manifest（schema/版本/平台/source digest/文件存在）；
  - 计算/读取 preload 模块列表（若项目配置中有 reach/preload 则合并）；
  - 启动或复用匹配 isolation 的 worker：argv 带 manifest 的 include/precomp 路径与 preload CSV；
  - 执行入口（脚本/表单按现有 script 路径 `raku <entry> args` 语义，输出/错误/exit code 原样回传）；
  - 校验失败或执行异常 → 回退直跑并记 metrics；
- 已有 `precache -e`、`precache <script>` 行为不变；status/doctor 增加 bundle/manifest 摘要（至少：bundle_id/package/platform/preload 数/命中/失败）。

---

## 5. 安装流程与 launcher 设计

### 5.1 `raku-pm install` 时序（目标）

1. 解析/下载/安装源码包（保持现有流程与 ledger/lock）。
2. 读取 `META6.precache`（可选）与 `provides`/`bin`。
3. 计算 `source_digest`、`deps_digest`（基于安装 resolve 后的依赖版本/摘要；算法写进文档/测试固定）。
4. 计算当前平台 tag。
5. 选择 precompile 模式：`auto`（默认）/`all`/`none`：
   - `auto`：`preload`/`entry` 存在则用 Reku `reach --json` 圈定启动闭包（Reku 不可用则退化为 `preload`/entry 单入口或 `provides`，并打日志）；否则 `provides` 列表；
   - `all`：预编译所有 `provides`；
   - `none`：跳过预编译（仍生成 manifest 的 source/provides 字段，precomp 为空）。
6. 以安装前缀的 `RAKULIB` 环境预编译（本地编译当且仅当无匹配预构建 bundle；Phase 2 先本地编译，Phase 5 再支持从仓库拉匹配 tag 的 bundle）。
7. 原子写入 `precomp` 目录与 `precomp-manifest.json`。预编译失败：记录 warning，写“无 precomp”的 manifest 或保留源码直跑；**不得导致 install 失败**。
8. 写/刷新 `bin/` 启动器（见 5.2），绑定本次 manifest 路径。
9. 更新 ledger/lock、可选通知 Precache 失效旧缓存；`raku-pm precomp` 可显式重建，`raku-pm gc`/卸载清理孤立 bundle。

### 5.2 生成的 bin 启动器（唯一改模板，不改 store 里的 bin 源码）

在 `lib/RakuPM/Installer/ShellTemplates.rakumod` 扩展 `dist-bash-body` / `dist-win-bat-body` / `dist-win-ps1-body`（以及 `write-dist-wrapper` 调用参数）：

- 保留现有 `RAKULIB` 逻辑、store 入口缺失检查、raku 绝对路径回退；
- 增加 `MANIFEST='<绝对 manifest 路径>'`（或 manifest 相对 target 的路径）；安装/升级时重生成 launcher；
- 启动分派顺序：
  1. `RAKUPM_PRECACHE=0` 或 `PRECACHE_DISABLE=1` → 直跑 `raku "$SRC" "$@"`；
  2. 找到 precache 客户端（顺序：`$RAKUPM_PRECACHE` → `<target>/bin/precache` → PATH 的 `precache`）；
  3. 若 manifest 存在：`precache run --manifest "$MANIFEST" -- "$SRC" "$@"`；Precache 自己保证失败回退；
  4. 否则直跑 `raku "$SRC" "$@"`。
- **bash**：用 `command -v`/`[ -f ]` 检查；`exec` 保持 exit code；支持路径含空格/中文引用。
- **Windows `.bat`**：
  - 注释必须 ASCII（cmd OEM 代码页），CRLF；
  - 用 `goto` 标签结构，避免括号块里 `%errorlevel%` 提前展开；
  - 现有 errorlevel 9009 回退检查保留，但注意一次运行只执行一次（Precache 客户端内部处理 G5；bat 只在 precache 不存在时直跑）；
  - `.ps1` 同步实现，使用 `&` 传 `@args`。
- 不在启动器里解析 JSON/硬编码 daemon 端口/token；不在 store 源码里插入任何 Precache 语句。
- `is-raku-script` 判定逻辑不变；非 Raku 可执行 bin（若有）不要包 Precache。

---

## 6. 分阶段任务路线（给实施 AI）

> 每个任务都有明确仓库、验收物。先做契约和 adapter，再做产 precomp，最后接 Precache 与 launcher。
> 每个仓库改动必须按其现有纪律：semver 升版、版本同步点、测试全绿、发布/提交流程。

### Phase 0 — 契约固化（无破坏性，先行）

- **T0.1（RakuPM/Precache 文档）**：把 §4.2 `precomp-manifest.json` schema、§4.4 `precache run` 接口、`META6.precache` 扩展写成契约文档/JSON 样例（可放本文档或各仓库 docs）；给出 2 个 fixture manifest（one valid / one platform-mismatch）。
- **T0.2（Reku）**：检查并固定 RakuPM 需要的 CLI/JSON 契约：
  - `reku check --json`、`reku lint --json`（若有）、`reku fmt --check`、`reku reach <entry> <root> --mode=eval --json`；
  - 若 RakuPM 需要源码文件枚举（替换 `SourceFiles`），评估新增 `reku files --json` 或复用现有命令；加 schema/字段稳定性测试。
  - 验收：契约测试 + 现有 Reku 测试全绿；版本按 semver 升（minor 若新增命令/字段）。
- **T0.3（RakuPM）**：加可选 adapter 骨架模块（如 `RakuPM::Reku`、`RakuPM::Precache`）：
  - 可执行文件查找顺序（env → 配置 → prefix/bin → PATH）；
  - 版本/命令探测、超时、JSON 解析、错误降级（不 die）；
  - 单测：缺失/超时/非法 JSON/旧版本时的行为。

### Phase 1 — RakuPM 去重：全部静态能力委托 Reku

- **T1.1（RakuPM）**：盘点重复模块与调用点：
  - 已知候选：`lib/RakuPM/SourceFiles.rakumod`、`Lint.rakumod`、`Fmt.rakumod`、`Fmt/*`；
  - 保留 `CliCheck`（RAKULIB 劫持诊断，属包管理器运行环境）；
  - 列出 CLI 子命令与内部调用点，形成清单写入 PR/提交说明。
- **T1.2（RakuPM）**：`raku-pm check` / `lint` / `fmt` 改为通过 adapter 调 Reku；旧参数/退出码尽量保持；Reku 缺失时给明确提示（如 `raku-pm install Reku`）且不崩其他命令。
- **T1.3（RakuPM）**：删除/重定向重复实现与相关测试；测试迁移到 Reku 或改为 adapter 行为测试；确认无残留 `use RakuPM::Lint`/`Fmt`/`SourceFiles` 引用。
- **T1.4（RakuPM）**：更新 help/docs/version（如 v1.13.0），跑全套测试、发版（按 RakuPM 现有发布流程）。

### Phase 2 — RakuPM 平台预编译包与 manifest

- **T2.1（RakuPM）**：平台 tag 工具（复用到 `Platform.rakumod` 或新增模块）：Rakudo/MoarVM 版本、backend、OS/arch 归一化、tag 字符串；单测覆盖 win/linux 样例（Windows 实机 + WSL）。
- **T2.2（RakuPM）**：安装期预编译 runner：
  - 在 `<prefix>/precomp/<tag>/...` 生成预编译缓存；使用安装前缀 `RAKULIB`；
  - 并发/失败安全；失败不阻断安装；
  - precompile 模式 `auto|all|none`，`auto` 可调 Reku reach（Reku 不可用则回退）。
- **T2.3（RakuPM）**：manifest 生成/读取/校验模块（schema/字段/原子写/平台与 digest 校验）与 `precomp-manifest.json` 落盘；测试平台不匹配、source/deps digest 不匹配拒绝。
- **T2.4（RakuPM）**：`install` 集成 + `precomp`/`gc`/卸载清理命令；ledger/lock 更新；升级/重装覆盖旧 launcher/manifest；发布 v1.14.0。
- **T2.5（验收）**：Windows 本机安装至少一个含 bin 的 Raku 包（可用 Rakuish 或自造 fixture 包）→ manifest 存在、平台 tag 为 win-x64、预编译目录存在；复制到模拟错误平台 tag → 被拒绝/回退编译；卸载后孤 bundle 可 GC。

### Phase 3 — Precache 消费 manifest 与常驻运行接口

- **T3.1（Precache）**：manifest reader/validator：
  - 平台/版本/digest/文件存在性校验；合法 → bundle 摘要；非法 → fallback reason/metrics；
  - 单测 + fixture。
- **T3.2（Precache）**：`Precache::Preload` 增加 RakuPM manifest 来源（保持现有优先级并兼容 `precache.json`/reach）；worker 启动 `-I` 覆盖 manifest `install_root`/lib 与 precomp 路径；hello/status 报告 preloaded/failed。
- **T3.3（Precache）**：新增客户端 `precache run --manifest <path> -- <entry> [args...]`：
  - daemon 新 op（校验 manifest、确定 isolation、选择/拉起 worker、执行入口、流式输出/退出码）；
  - 脚本形态与 `MAIN`/`exit`/`@*ARGS`/cwd/stdin 语义与直跑一致（现有脚本走子进程模式，优先保一致）；
  - 任何失败透明直跑 `raku`（G5），不重复执行；metrics/status/doctor 增加 bundle 字段。
- **T3.4（Precache）**：测试：
  - manifest 合法/过期/错误平台/缺失 precomp；daemon 不在；worker 死/超时；`-e` 与旧 script 形态回归；
  - `status`/`doctor`/`--why` 展示与归因。
- **T3.5（Precache）**：版本升 minor（如 v0.9.0），发版/测试全绿。

### Phase 4 — bin launcher 接线与端到端验收

- **T4.1（RakuPM）**：扩展 `ShellTemplates` 三个模板 + `write-dist-wrapper`：
  - 传 manifest 绝对路径；按 §5.2 生成 bash/.bat/.ps1；
  - 保留 RAKULIB、store 缺失检查、PATH 回退、Windows errorlevel 规则；
  - launcher 生成单测（字符串断言）覆盖 Windows/Linux 模板。
- **T4.2（RakuPM）**：install/precomp/upgrade/uninstall 维护 launcher 与 manifest 绑定；`promote-to-site-bin` 同步。
- **T4.3（端到端，Windows）**：
  - 安装 fixture 包 → 运行其 bin：有 Precache daemon 时走 `precache run`（worker 日志/status 可见 preload），stdout/exit code 与直跑一致；
  - 关 daemon / 设 `PRECACHE_DISABLE=1` / 设 `RAKUPM_PRECACHE=0` → launcher 直跑成功；
  - 参数含空格/中文、stdin 管道、exit 1/42、错误输出、cwd 正确；
  - 升级/重装后 launcher 指向新 manifest；卸载清理。
- **T4.4（端到端，Linux/WSL）**：重复 T4.3 的 bash 路径；确认 Linux 安装生成的 tag 与 Windows 不同、不串用。
- **T4.5（Rakuish 实测）**：
  - 用 RakuPM 安装 Rakuish/或使用其 `precache.json` 配置；测量 `rakuish -e '1+1'` 直跑/Precache warm；确认 Tier 1 实际加载模块仍 ≤12（当前 3），Precache 只预加载 3 模块；记录冷/热耗时、命中率、降级率；
  - 验证 Rakuish bin 启动器（如果通过 RakuPM 安装）与 `bin/rakuish` 直跑行为一致。
- **T4.6（发布）**：按顺序发版：Reku（若有变更）→ RakuPM → Precache；版本同步/测试/发布记录；更新各仓库 Changes/README/HANDOFF。

### Phase 5 — 后续（本路线图不强制，但预留接口）

- **T5.1 跨机器预编译包（Raku Wheel）**：CI 按 platform tag 构建 bundle 并随 repo 发布；RakuPM 安装时优先拉匹配 tag bundle，否则本地编译；路径重定位/绝对路径重写；bundle 校验/签名；repo index 字段；`raku-pm publish` 可选上传平台 bundle。
- **T5.2 Rakuish REPL 接入 Precache Eval worker**：单独设计会话状态/隔离，不强塞进本路线。

---

## 7. 测试与验收矩阵（实施时必须覆盖）

| 类别 | 用例 |
|---|---|
| Adapter | Reku/Precache 不存在、版本过旧、超时、非法 JSON、非零退出；其他命令不受影响 |
| Manifest | 合法；平台不匹配；raku/moar/backend 不匹配；source/deps digest 不匹配；precomp 文件缺失；manifest 损坏；原子写/中断重装 |
| 平台 | Windows `win-x64` 与 Linux `x64` 的 tag 不同且互不命中；预编译目录分离；同一平台重复安装命中已有 bundle |
| Launcher | bash / `.bat` / `.ps1` 均含 Precache 分派与直跑回退；`RAKUPM_PRECACHE=0`；`PRECACHE_DISABLE=1`；Precache 不在 PATH；daemon 没起；manifest 失效；参数空格/中文；cwd/stdin/exit；exit 1 不重跑；升级/卸载 |
| Precache `run` | worker 预加载 manifest preload；`-e`/旧 script 回归；worker 死/超时/轮换；streaming 输出；异常回退不重复副作用；status/doctor/`--why` |
| Rakuish | `rakuish -e '1+1'` 输出/退出码一致；Tier 1 加载模块仍 3 个；`precache.json` reach 入口 Tier1 输出 3 可达/certain；Precache preload 3 模块 |
| 回归 | 各仓库现全套测试；Windows 行尾/编码；PowerShell/CMD 批处理限制；发布流程 |

---

## 8. 风险与防坑清单

1. **不要改 store 里的 bin 源码**：只改安装生成的 `<prefix>/bin` launcher；否则包校验/升级/发布被污染。
2. **循环依赖**：RakuPM 不得 `use Reku` / `use Precache` 强依赖；`raku-pm install Reku` 必须在 Reku absent 时可用；adapter 子进程化 + 超时 + 降级。
3. **G5 回退与“只跑一次”**：Precache 客户端内部处理回退；launcher 不要做两层“失败重试直跑”（同一脚本可能被跑两次，副作用重复）；Windows `.bat` 保持现有 `errorlevel 9009` 判别经验并使用 `goto` 避免括号块变量提前展开。
4. **Windows `.bat`/`.ps1`**：`.bat` 注释 ASCII、CRLF；`.ps1` 不能假定 cmd 语义；路径引号/中文/空格测试必须做。
5. **precomp 路径绑定**：Raku precomp 含绝对路径/仓库 id；本机固定前缀先通，跨机再重定位；任何 digest/版本不匹配必须重编而不是硬载。
6. **预编译范围不要默认全量**：Rakuish `provides` 近百模块，全量 precompile 冷缓存可达 ~70 s；默认 `auto` 按 `preload`/entry + Reku reach 圈定的启动闭包（Rakuish 仅 3 模块）。
7. **Reach 静态闭包含方法体内 require**：Reku `reach` 是保守全闭包（快路径入口 Tier1 已能压到 3）；选择 reach 入口时不要选含大量方法内 require 的模块（例如 CLI 入口）作为 Tier 1 manifest 入口，除非接受更大清单。
8. **Precache shim 启动成本**：`precache` 自身是 Raku 脚本，约 0.3–0.5 s；launcher 调 `precache run` 时对“每次执行很短命令”可能抵消收益——以热 worker eval（6–7 ms）+ 连续调用为主场景，并保留直跑开关；必要时 Phase 5 再优化 shim（原生启动器/更薄脚本）。
9. **版本/发布纪律**：每个仓库按 semver 升版；RakuPM 现有版本同步测试、Rakuish t/51/t/53/t/120 之类守卫不要绕过；Windows 测试结束清理 daemon/worker 进程和临时 `PRECACHE_HOME`。
10. **审计/状态**：RakuPM 安装/预编译写入 manifest 的 `bundle_id` 必须可复算/校验；Precache doctor 要能说清“用的哪个 bundle、为何退化”，禁止静默错用旧缓存。

---

## 9. 建议的第一批任务（给实施 AI 的起点）

按顺序做这 3 件最小可交付：

1. **T0.1 + T0.3**：固化 `precomp-manifest.json` / `precache run` 接口契约 + RakuPM adapter 骨架（含缺失/超时/坏 JSON 测试）。
2. **T1.1–T1.4**：RakuPM 的 `check/fmt/lint` 改用 Reku；删除重复实现；全套测试 + semver 发版。
3. **T2.1–T2.3**：RakuPM 平台 tag + 安装预编译 + manifest 生成/校验（先用 fixture 包和 Windows 本机验证）。

Phase 3 与 Phase 4 在 Phase 2 manifest 稳定后并行推进：Precache 独立实现 `run --manifest` 客户端/daemon op，RakuPM 同步改 launcher 模板；最终用 §7 矩阵在 Windows 与 WSL 各跑一遍闭环验收。

---

*本文档为跨仓库实施契约与路线图；若实施中调整字段/命令名，先同步更新本文档与各仓库测试/文档，再继续编码。*

---

## 实施记录（2026-12-17）

- **版本**：Reku `1.6.0`、RakuPM `1.14.0`、Precache `0.9.0`、Rakuish `1.35.2`。
- **验证**：
  - Reku 13 套（279 断言）全过；RakuPM `t/` 108 + `xt/` 41 全过 + 具名实参/文档/个人痕迹检查全过；
    Precache 12 套（新 `t/12-manifest-run` 64 断言）通过；Rakuish `t/51/t/53/t/37/t/125` 通过。
  - Windows 真实闭环：RakuPM 安装 Rakuish `1.35.2` → manifest preload 3 模块 → launcher 直跑/opt-in Precache；
    Precache daemon `run-manifest` 输出/exit/stdin/cwd 正确，status `preload=3 / failures=0`。
  - WSL2（Linux x64，Rakudo 2026.11）：`linux-x64` tag 与 Windows 隔离，Launcher/manifest/bundle/Precache
    `run --manifest`/错误平台回退只跑一次全部通过（`WSL_E2E_ALL_OK`）。
- **与原文的偏差（实测后调整）**：
  1. **launcher 默认改直跑，Precache 改为显式 opt-in**（`RAKUPM_PRECACHE=<客户端路径|1>`；未设置/`0`/
     `PRECACHE_DISABLE=1` 直跑）。原因：真实 Rakuish 实测 `run --manifest` 脚本子进程模式 warm 中位
     2.0 s，直跑 launcher 1.1 s（shim 0.4–0.5 s + worker spawn 新 raku 子进程，preload 无法传递给子进程），
     属于风险 #8 所述场景；保留 opt-in 供 eval/预热/后续优化，默认避免负收益。
  2. **Rakuish 补 `META6.json` 的 `raku-pm.precache` 扩展**（entry=Tier1、preload 3 模块、isolation=auto、
     warm=true，版本 `1.35.2`），避免安装期 `auto` 退化为全量 provides 预编译（近百模块、冷编译很慢）。
  3. RakuPM `check` 保留为作者侧 META6 预检（非静态分析），`lint/fmt/preflight --lint` 委托 Reku；
     `raku-pm fmt/lint` 目标为 Reku 1.6.0 `--json` 契约。
  4. 契约文档与 fixture：`raku-pm/docs/precomp-manifest-contract.md`、`raku-pm/docs/fixtures/precomp-manifest.{valid,platform-mismatch}.json`。
  5. Precache `Preload` 在 Windows 下对默认 `reku` 的 `.bat/.ps1` 启动器增加解析（取包装的 `.raku` 直接执行）。
