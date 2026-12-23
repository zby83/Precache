# Precache 启动优化 A/B 证据（2026-12-23）

> **后续（2026-12-23，v0.24.0）**：本 A/B 结论（常驻 shim 对「每次新进程短命令」净慢 ~1.5 倍）直接导致 Precache 定位收窄为**预编译兜底工具集**（预热/计划/快照/诊断/建议/差分基准为主路径）；daemon/worker/shim 保留为实验路径。下文「加速层」措辞均指收窄前假设。

> 目标：用 Datum/RakuBench 同源工具链，量化「Precache 加速层对 Raku 进程启动的真实收益」，
> 给出可复现的 A/B 数字与诚实结论。
> 方法学模板：以后任何「套优化层是否值得」的假设都按这个套路出等价性 + median + Δ% + 诚实结论。

## 方法

对被测命令 `raku -e 'say 1+1'` 做 A/B：

- **base**：裸 `raku -e 'say 1+1'`（进程启动 + setting + 编译 + 求值 + 退出）
- **new**：`precache -e 'say 1+1'`（Raku shim → loopback TCP → 常驻 daemon → worker）
- 工具：`precache-diff`（Precache 自带差分基准：交错采样、输出等价性、median/p95、improved/regressed）
- 环境：隔离 `PRECACHE_HOME`，daemon 已就绪；5 次采样 + 1 次预热；Rakudo 2026.11 / Windows 11

## 结果

| 指标 | base（裸 raku） | new（precache） | Δ |
|---|---|---|---|
| median | **200.9 ms** | 497.3 ms | **+147.6%**（更慢） |
| mean | 201.6 ms | 495.6 ms | +146% |
| p95 | 247.7 ms | 570.3 ms | +130% |
| min | 173.2 ms | 448.5 ms | +159% |

**输出等价性**：✅ stdout/stderr/exit 全部逐字节一致（`2\n`，digest 相同，无抖动）
**模块加载**：base 7 events / 0 files；new 14 events / 1 file（Shim.rakumod）

## 诚实结论

对「每次新进程跑一个短 `-e` 命令」这个形态：

1. **Precache 反而更慢（~1.5 倍）**。根因：Raku 写的 shim 自身要启动 ~0.3s，加上 daemon 握手/帧转发，**省下的编译/模块加载成本（~200ms）盖不住 shim 自身开销**。
2. **输出等价性没问题**——Precache 的 G5（结果一致）在此形态得到验证，值得肯定。
3. **Precache 的真实收益不在这个形态**。它赢在：
   - **常驻复用**：同一 daemon/worker 内连续多次 eval，启动成本摊薄（rakuish backend-pool 场景）；
   - **预编译 bundle**：冷 precomp 1.75s → 热 0.37s（W0 数据，**~4.7 倍**）；
   - **长生命周期进程**（Notebook/MCP/后端池）而非短 CLI 命令。

## 对「优化 Raku 启动成本」的启示

- 如果要优化**每次进程启动**（`raku script` / `raku -e`），Raku shim 方案本身是瓶颈；
  → 正确方向是**原生 shim**（C/Rust，协议不变）或**预编译全局缓存**（Precache 语义 profile / raku-pm warmup）。
- 如果要优化**交互/长驻场景**，Precache daemon + 常驻 worker 才是甜点区。

## 复现

```bash
cd C:/Users/Administrator/Precache
export PRECACHE_HOME="$LOCALAPPDATA/Temp/pc-ab"
mkdir -p "$PRECACHE_HOME"
raku -Ilib bin/precache-daemon.raku &   # 等 runtime.json 出现
raku -Ilib bin/precache-diff \
  --base='raku -e "say 1+1"' \
  --new='raku -Ilib bin/precache -e "say 1+1"' \
  --samples=5 --warmup=1 --timeout=60 --json
# 结束后 kill daemon（Windows: MSYS_NO_PATHCONV=1 taskkill /PID <pid> /F）
```