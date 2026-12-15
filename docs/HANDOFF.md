# HANDOFF —— Precache 交接

**当前版本：0.1.2（骨架）** · 2026-12-16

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

## 下一步 = M1 骨架（设计文档 §13.1）

M1 内容：client + daemon + 单 worker(shared) + eval 协议；验收 `rakuish -e '1+1'`
落地 P50 ≤ 100 ms。拆解建议：

1. **Q-01 已定（2026-12-16 用户拍板）：客户端 shim 用 Raku 写**，就是本模块的 bin
   脚本 `bin/precache`（shebang `#!/usr/bin/env raku`），META6 加
   `"bin": ["bin/precache"]`——zef 安装时自动生成 .exe 包装器（同 rakuish.exe 模式：
   包装脚本 MAIN 里 `CompUnit::RepositoryRegistry.run-script("precache")`）。
   代价要知道：shim 自身仍是 Raku 启动成本（实测 rakuish --version 0.615s、
   raku -e '1' 0.213s）→ 加速后约 1.7s → 0.4~0.6s（~3-4 倍），不是 20 倍；
   要 20 倍以后再换原生 shim（协议不变）。
2. `lib/Precache/Daemon.rakumod` + `bin/precache-daemon.raku`：单实例锁、
   绑 127.0.0.1:0 写 runtime.json（pid/port/token/proto/started_at/raku_version）、
   accept 循环、hello 握手校验 token、请求队列、超时强杀、空闲自杀（30 min）。
3. `lib/Precache/Worker.rakumod` + `bin/precache-worker.raku`：作为子进程起 Rakuish
   （**必须走 Rakuish Cell/Eval 层**，不能裸 EVAL；见 §6.3 硬性要求 1）；流式 chunk 帧。
   ⚠ Rakuish 已有 `Rakuish::Eval::Server`（stdin/stdout JSON 行协议）可参考，但其协议
   是行 JSON 不是本项目的长度前缀帧——worker 适配层要自己写。
4. client shim（按 Q-01 决定）：读 runtime.json → TCP 连 200 ms 超时 → 发帧 → 转发
   stdout/stderr/exit code；任何异常 exec `raku bin/rakuish <argv>`（G5 降级）。
5. 测试：M1 验收 = 1000 次 `-e '1+1'` 的 P50/P95；降级路径测试（daemon 不在 → 结果
   与直跑一致）。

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
