# Worker Profile 契约（Precache 侧 · 0.23.0 · C4）

面向：下一轮 AI-Prof（消费 profile 数据）与 Precache 用户。
范围：**只改 Precache**；Prof 代码零修改。实现：`bin/precache-daemon.raku`、
`bin/precache-worker.raku`、`bin/precache-profile`、`lib/Precache/WorkerProfile.rakumod`；
测试：`t/29-worker-profile.rakutest`。

> 一句话：daemon 显式开启 `--profile-out=DIR` 后，可用协议 op `profile-collect`
> （别名 `worker-profile`）或 CLI `precache-profile` 请求一次**受控**采集：daemon 临时拉起
> 一个带 `raku --profile=FILE` 的专用短命 worker，执行 `runs` 次代码后**优雅退出**，
> 返回 JSON 回执与 profile 文件路径。常驻 shared worker 不受影响，任何失败都不影响服务。

---

## 1. 开启方式（全部显式 opt-in，默认关闭）

| 入口 | 方式 | 说明 |
|---|---|---|
| daemon 启动参数 | `precache-daemon --profile-out=DIR`（也支持 `--profile-out DIR`） | 开启 profile 采集，默认输出目录 `DIR`（不存在会自动创建） |
| daemon 环境变量 | `PRECACHE_PROFILE_OUT=DIR` | 等价于 `--profile-out=DIR`（启动参数优先） |
| 单次请求覆盖 | 请求字段 `out` 指定文件路径，或以 `/`、`\` 结尾/已存在的目录 | 不改变 daemon 默认目录 |
| CLI | `precache-profile ...` | 优先走 daemon 的 `profile-collect`；daemon 未运行/未开启时透明回退本地直跑 profiled raku |
| CLI 直跑 | `precache-profile --direct ...` | 强制本地 `raku --profile=FILE`，不连 daemon |

未开启时 daemon 对 `profile-collect` 返回 `ok=false, status="disabled"`，
不启动任何 profiled worker、不写任何文件。`git`/测试/普通 `precache` 调用完全不受影响。

**为什么不能对常驻 worker 热 attach？**
MoarVM 的 `--profile` / `--profile-kind` 只能在进程启动命令行上给出，运行中的进程无法中途开启
instrumented/heap profiler。因此本机制采用“专用短命 worker 附加到同一 daemon/项目上下文”的方式：
`target` 默认且仅支持 `dedicated`；传 `target="resident"` 等会返回
`status="unsupported", error="attach_unsupported"`，且不影响服务（见 §5）。

---

## 2. 怎么取数据

### 2.1 CLI（推荐）

```bash
# 1) 启动 daemon（开启采集；目录自定；测试请隔离 PRECACHE_HOME）
PRECACHE_HOME=/tmp/precache-home precache-daemon --profile-out=/tmp/precache-profiles &

# 2) 采集：执行 2 次代码，instrumented profile 写到指定文件（--json 便于程序消费）
precache-profile -e 'say 6 * 7' --runs=2 \
  --out=/tmp/precache-profiles/app.sql --json > /tmp/profile-result.json

# 3) 读回执 -> profile_file 就是 MoarVM profile 文件（.sql）
jq -r '.profile_file, .status, .profile_bytes' /tmp/profile-result.json
```

- `--out` 省略时写到 `PRECACHE_PROFILE_OUT`（daemon 侧）或 `PRECACHE_PROFILE_OUT` / 系统临时目录
  `precache-profiles/`（本地直跑），文件名 `worker-<epoch-ms>-<pid>.sql`。
- `--kind=instrumented`（默认，`.sql`）或 `--kind=heap`（`.mvmheap`，daemon 侧传 `--profile-kind=heap`）。
- `--file=SCRIPT` 从文件读要 EVAL 的代码；`--no-preload` 关闭 daemon preload 清单预加载。
- 文本模式打印摘要；`--json` 输出 `contract-json` 包裹的同一 schema（追加 `schema_version`、`tool`）。
- `--redact` 在输出前对 token/password 等做脱敏（不修改 profile 文件本体）。
- 退出码：`0` = `ok=true`；`1` = 采集失败（`profile_lost`/`timeout`/...）；`2` = 用法错误。

### 2.2 直接连 daemon 协议（loopback TCP，帧格式同 `Precache::Proto`）

读 `PRECACHE_HOME/runtime.json` 得 `{port, token, proto}`，依次发送 JSON 帧：

```json
{"op":"hello","token":"<runtime.token>","proto":"1"}
```
收到 `{"op":"ack","proto":"1"}` 后发送（`profile-collect` 亦可写作 `worker-profile`）：

```json
{"op":"profile-collect","id":1,"code":"say 6 * 7","runs":2,"kind":"instrumented",
 "out":"/tmp/precache-profiles/app.sql","timeout_ms":30000,
 "hello_timeout_ms":15000,"preload":true,"target":"dedicated"}
```

daemon 回一帧 `op="profile-result"`（字段见 §3）。`status` 查询（`{"op":"status"}`）的返回里
`worker_profile` 子对象给出：`enabled`、`out_dir`、`collected`、`last`、`schema`。

### 2.3 请求字段

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `code` | string | 必填（非空） | 在该专用 worker 内 `EVAL` 的 Raku 代码 |
| `runs` | int | `1` | 1..1000；同一 worker 上顺序执行 `runs` 次，每次独立 `eval` 请求 |
| `kind` | string | `instrumented` | `instrumented`（.sql）或 `heap`（.mvmheap） |
| `out` | string | 空 | 显式文件路径，或以 `/`、`\` 结尾/已存在目录（目录内自动命名） |
| `timeout_ms` | int | `30000` | 单次 eval 超时；超时立即杀专用 worker → `status="timeout"` |
| `hello_timeout_ms` | int | `15000` | 等专用 worker 握手（worker-hello）超时 |
| `preload` | bool | `true` | 是否把 daemon 解析的 preload 清单传给该 worker（计入采集窗口） |
| `target` | string | `dedicated` | 仅支持 `dedicated`；其它值返回 `unsupported/attach_unsupported` |

---

## 3. 回执 JSON / 文件字段（`schema = "precache-worker-profile-1"`）

```jsonc
{
  "schema": "precache-worker-profile-1",
  "op": "profile-result",          // CLI 直跑/回退时也是 profile-result
  "id": 1,
  "ok": true,                      // status=="ok" 时为 true
  "status": "ok",                  // ok | profile_lost | timeout | worker_died |
                                   // spawn_failed | spawn_timeout | proto_error |
                                   // disabled | invalid_request | unsupported | error
  "reason": "",                    // 机器可读短码（如 daemon_not_enabled / attach_unsupported）
  "error": "",                     // 人类可读错误（成功为空）
  "profile_file": "C:/.../worker-...sql",   // 产物绝对路径；失败时仍尽量给出尝试路径
  "profile_kind": "instrumented",  // instrumented | heap
  "profile_bytes": 1803562,        // 文件大小；0 表示未生成
  "profile_digest": "88e59340",    // 文件内容 FNV-1a 32bit hex（非安全校验）
  "runs": 2,                       // 请求次数
  "runs_ok": 2,                    // 实际收到 done 帧的次数
  "worker_pid": 44424,             // 专用 worker 进程 pid（直跑模式为 0）
  "collect_ms": 12724,             // 整个采集（含启动/握手/运行/退出/落盘检查）耗时
  "terminated": "graceful",        // graceful | killed | none
  "mode": "daemon",                // daemon | direct_fallback
  "service_preserved": true,       // 失败不影响 daemon 服务的契约标记（恒 true）
  "last_result": {                 // 最后一次 eval 的结果（输出截断至 4096 字符）
    "exit_code": 0, "out_bytes": 3, "err_bytes": 0, "out": "42\n", "err": ""
  },
  "window": {                      // 采集窗口
    "started_at": "...", "finished_at": "...",
    "includes_worker_startup": true,   // daemon 模式 true；直跑 false（只含脚本进程）
    "includes_preload": true,          // 是否包含 preload 清单加载
    "runs": 2
  },
  "worker_meta": { ... },          // daemon: preloaded/preload_failed/profile_enabled/
                                   // running_preload_worker；直跑: direct_executable/script_cleaned
  "warnings": [],
  "fallback_from": "daemon_unavailable"  // 仅 CLI 回退时出现：daemon_unavailable | daemon_disabled
}
```

- profile 文件：MoarVM 原生格式（`instrumented` 为 `.sql` 文本/可被 Rakudo profiler 工具读取；
  `heap` 为 `.mvmheap`）。Precache 不解析、不改写，只落盘并给路径/字节/摘要。
- `profile_kind`、`profile_file` 即使失败也会返回尝试路径（除非请求校验阶段就失败）。
- 输出大小：`last_result.out/err` 截断到 4096 字符；`out_bytes/err_bytes` 为完整字节数。

---

## 4. 采集窗口（重要）

- 窗口 = **专用 worker 进程启动**（raku 启动 + worker 脚本 + `preload` 清单 require + 连接握手）
  → **执行 `runs` 次 `EVAL`** → **收到 `shutdown` 后正常退出** → MoarVM 写 profile 文件。
- `runs` 次调用共享同一个 profiled worker（同一进程）；每次是独立 `eval` 帧。代码里的
  `exit` 会结束该 worker（若因此无法优雅退出则回退为 `profile_lost`/`worker_died` 类失败）。
- 首次包含 precomp/编译开销；如需纯热路径，先在别的进程预热 precomp 再采集，或多次采集对比。
- `preload=false` 可去掉 daemon preload 清单，缩短窗口（`window.includes_preload=false`）。
- 常驻 shared worker 从不带 `--profile`；它的启动/请求不受采集窗口影响、也不会被强杀。

---

## 5. 失败回退 / 不影响服务

| 场景 | 行为 | 回执 |
|---|---|---|
| daemon 未开启 | 不启动任何进程、不写盘 | `status="disabled"`, `ok=false` |
| 非法的 code/runs/kind | 直接拒绝 | `status="invalid_request"` |
| `target != dedicated`（如尝试 attach 常驻 worker） | 明确拒绝，不触碰常驻 worker | `status="unsupported"`, `error="attach_unsupported"` |
| profiled worker 启动失败/握手超时 | 杀掉专用进程；daemon 继续服务 | `spawn_failed` / `spawn_timeout` / `proto_error` |
| eval 超时 | 杀专用 worker；profile 不完整/缺失 | `status="timeout"`, `profile_lost` 语义 |
| worker 中途死亡 / 非优雅退出 | 不留孤儿；profile 可能缺失或不完整 | `worker_died` / `profile_lost` |
| 产物文件缺失或 0 字节 | 如实报告，不伪造 | `status="profile_lost"`, `ok=false` |
| CLI：daemon 未运行或未开启 | CLI 自动回退本地 `raku --profile=FILE`（`mode="direct_fallback"`，`fallback_from=...`） | 正常结果或直跑失败 |
| CLI：daemon 采集失败（timeout 等） | **不**回退直跑（避免掩盖问题）；如需重试用 `--direct` | 原样返回失败结果 |

- 采集走独立监听端口 + 独立 worker，不持有 shared/pending worker，不参与蓝绿轮换计数。
- 失败路径的 accept 线程/端口在极端启动失败时可能遗留到 daemon 退出（不阻塞主循环与服务；
  daemon 空闲自杀/退出走硬退出会带走它）。这是已知边界，正常成功/超时路径会关闭 socket。
- `status` 的 `worker_profile.collected/last` 记录最近一次采集，便于 Prof/doctor 观察。

---

## 6. 可运行的受控集成测试示例命令（隔离环境）

Linux/macOS（Windows Git-Bash 把 `/tmp/...` 换成 `C:/Users/<you>/AppData/Local/Temp/...` 并在原生
`raku` 参数里用正斜杠路径即可）：

```bash
set -e
ROOT=/path/to/Precache
TMP=/tmp/precache-prof-demo-$$
mkdir -p "$TMP/home" "$TMP/out"
cd "$ROOT"

# 1) 隔离 HOME 启动开启采集的 daemon
PRECACHE_HOME="$TMP/home" PRECACHE_IDLE_EXIT_S=120 \
  raku -Ilib bin/precache-daemon.raku --profile-out="$TMP/out" \
  >"$TMP/daemon.log" 2>&1 &
DPID=$!
for i in $(seq 1 30); do [ -f "$TMP/home/runtime.json" ] && break; sleep 1; done

# 2) 采集一次（runs=1，约 5-10s；--json 便于断言）
PRECACHE_HOME="$TMP/home" raku -Ilib bin/precache-profile \
  -e 'say 6 * 7' --runs=1 --out="$TMP/out/demo.sql" --json >"$TMP/result.json"

# 3) 断言：ok、文件存在、大小 > 0、状态位
raku -Ilib -MJSON::Fast -e '
  my %r = from-json(slurp($*ARGS[0])); say %r<status>, " ", %r<profile_bytes>, " ", %r<mode>;
  die "not ok" unless %r<ok> && %r<profile_bytes> > 0 && %r<profile_file>.IO.e;
' "$TMP/result.json"

# 4) 清理
kill "$DPID" 2>/dev/null || true
```

对应自动化测试：`raku -Ilib t/29-worker-profile.rakutest`（覆盖 daemon 成功采集、attach 拒绝、
超时后服务仍可用、disabled、CLI 回退、worker shutdown 握手、状态字段）。

---

## 7. 给 AI-Prof 的消费建议

1. 启动/确认 daemon：`PRECACHE_PROFILE_OUT=<dir> precache-daemon`（或 `--profile-out=<dir>`）。
2. 用 CLI `precache-profile -e '<code>' --runs=N --out=<file> --json` 或协议 `profile-collect`
   获取回执；检查 `ok && status=="ok" && profile_file`，再按 MoarVM 能力读取 `.sql` / `.mvmheap`。
3. 若要对照多个代码片段的 profile：每次请求独立采集文件（文件名含时间戳/pid），不要共享 `out`。
4. 不能在常驻 worker 上热 attach；若 Prof 需要长期常驻且可采样，请在 Prof 侧设计采样策略或
   多次调用 `profile-collect`（每次专用 worker，结果可对比）。Precache 不会修改 Prof 源码。
5. 版本：Precache `0.23.0`；schema `precache-worker-profile-1`；字段增删遵循 `schema`/`schema_version`。
