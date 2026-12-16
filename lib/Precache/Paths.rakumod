unit module Precache::Paths;

# 磁盘布局（设计文档 §9）：
#   ~/.precache/
#     ├── runtime.json      由 daemon 写：{pid, port, token, proto, started_at, raku_version}
#     ├── daemon.lock       单实例锁
#     ├── daemon.log        滚动日志
#     ├── metrics.jsonl     每请求一行
#     └── snapshots/<ver>_<digest>_<path-key>/{manifest.json, precomp/}
#
# PRECACHE_HOME 环境变量可覆盖根目录（测试隔离 / 调试用）。

#| Precache 根目录（默认 ~/.precache）。
our sub precache-root(--> IO::Path:D) is export {
    my $env = %*ENV<PRECACHE_HOME>;
    return $env.IO.absolute.IO if $env.defined && $env.chars;
    $*HOME.add('.precache');
}

our sub runtime-file(--> IO::Path:D) is export { precache-root.add('runtime.json') }
our sub lock-file(--> IO::Path:D) is export { precache-root.add('daemon.lock') }
our sub log-file(--> IO::Path:D) is export { precache-root.add('daemon.log') }
our sub metrics-file(--> IO::Path:D) is export { precache-root.add('metrics.jsonl') }
our sub snapshots-dir(--> IO::Path:D) is export { precache-root.add('snapshots') }
# M6：daemon 启动时解析的预加载状态（doctor 展示用；不参与调度的只读快照）。
our sub preload-file(--> IO::Path:D) is export { precache-root.add('preload.json') }

#| 建好必须存在的目录（幂等）。
our sub ensure-dirs(--> Nil) is export {
    precache-root.mkdir;
    snapshots-dir.mkdir;
}
