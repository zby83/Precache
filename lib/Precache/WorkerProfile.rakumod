unit module Precache::WorkerProfile;

# C4（0.23.0）：常驻 worker 的可控 profile 采集。
# 纯辅助函数：路径/类型/结果 schema；真正的进程与 socket 编排在 daemon/CLI。
# 契约见 docs/WORKER-PROFILE-CONTRACT.md。

use JSON::Fast;

our constant PROFILE-SCHEMA is export = 'precache-worker-profile-1';
our constant DEFAULT-HELLO-TIMEOUT-MS is export = 15000;
our constant DEFAULT-RUN-TIMEOUT-MS is export = 30000;
our constant MAX-RUNS is export = 1000;

our sub profile-kind-valid(Str:D $kind --> Bool:D) is export {
    $kind eq 'instrumented' || $kind eq 'heap';
}

our sub profile-extension(Str:D $kind --> Str:D) is export {
    $kind eq 'heap' ?? '.mvmheap' !! '.sql';
}

#| 从 daemon 启动参数/环境解析 profile 输出目录；空串表示未开启（disabled）。
our sub resolve-profile-dir(Str:D :$arg = '', Str:D :$env-name = 'PRECACHE_PROFILE_OUT' --> Str:D) is export {
    return $arg.trim if $arg.trim.chars;
    my Str $e = (%*ENV{$env-name} // '').Str.trim;
    $e;
}

#| 解析/生成 profile 文件路径：
#|   :out 显式文件或目录（目录：已存在目录，或以 / 或 \ 结尾）；
#|   :dir 目录（用于未给 out 或 out 是目录时生成唯一文件名）；
#|   :kind instrumented|heap；:pid 用于文件名。
our sub resolve-profile-path(
    Str:D :$out = '',
    Str:D :$dir = '',
    Str:D :$kind = 'instrumented',
    Int:D :$pid = 0,
    --> Str:D
) is export {
    my Str $k = profile-kind-valid($kind) ?? $kind !! 'instrumented';
    my Str $ext = profile-extension($k);
    my Str $o = $out.trim;
    my $is-dir = $o.chars && ($o.ends-with('/') || $o.ends-with('\\') || ($o.IO.e && $o.IO.d));
    if $o.chars && !$is-dir {
        my $p = $o;
        $p ~= $ext if !($p.ends-with($ext)) && !($p ~~ / \. (sql|mvmheap|json) $ /);
        return $p.IO.absolute.Str;
    }
    my Str $d = $o.chars ?? $o !! $dir.trim;
    $d = $*TMPDIR.add('precache-profiles').Str unless $d.chars;
    my Str $stamp = (now * 1000).floor.Str;
    my Str $name = "worker-{$stamp}-" ~ ($pid > 0 ?? $pid !! $*PID) ~ $ext;
    my $path = $d.IO.add($name);
    $path.absolute.Str;
}

#| 生成统一结果结构（daemon/CLI 共用）。字段冻结，见契约文档。
our sub profile-result(
    Str:D :$op = 'profile-result',
    Int:D :$id = 0,
    Bool:D :$ok = False,
    Str:D :$status = 'error',
    Str:D :$error = '',
    Str:D :$profile-file = '',
    Str:D :$profile-kind = 'instrumented',
    Int:D :$profile-bytes = 0,
    Str:D :$profile-digest = '',
    Int:D :$runs = 0,
    Int:D :$runs-ok = 0,
    Int:D :$worker-pid = 0,
    Int:D :$collect-ms = 0,
    Int:D :$last-exit-code = -1,
    Int:D :$last-out-bytes = 0,
    Int:D :$last-err-bytes = 0,
    Str:D :$last-out = '',
    Str:D :$last-err = '',
    Str:D :$terminated = 'none',
    Str:D :$mode = 'daemon',
    Str:D :$window-started = '',
    Str:D :$window-finished = '',
    Bool:D :$includes-worker-startup = True,
    Bool:D :$includes-preload = False,
    Str:D :$reason = '',
    List:D :$warnings = (),
    --> Hash:D
) is export {
    %(
        schema => PROFILE-SCHEMA,
        op => $op,
        id => $id,
        ok => $ok,
        status => $status,
        reason => $reason,
        error => $error,
        profile_file => $profile-file,
        profile_kind => $profile-kind,
        profile_bytes => $profile-bytes,
        profile_digest => $profile-digest,
        runs => $runs,
        runs_ok => $runs-ok,
        worker_pid => $worker-pid,
        collect_ms => $collect-ms,
        terminated => $terminated,
        mode => $mode,
        last_result => %(
            exit_code => $last-exit-code,
            out_bytes => $last-out-bytes,
            err_bytes => $last-err-bytes,
            out => $last-out,
            err => $last-err,
        ),
        window => %(
            started_at => $window-started,
            finished_at => $window-finished,
            includes_worker_startup => $includes-worker-startup,
            includes_preload => $includes-preload,
            runs => $runs,
        ),
        service_preserved => True,
        warnings => $warnings.List,
    );
}

our sub truncate-text(Str:D $s, Int:D :$max = 4096 --> Str:D) is export {
    return $s if $s.chars <= $max;
    $s.substr(0, $max) ~ '…';
}

#| 文件内容 FNV-1a 32bit 指针（非安全用途，仅回执校验）。
our sub file-digest(IO::Path:D $path, Int:D :$max-bytes = 16777216 --> Str:D) is export {
    return '' unless $path.e;
    my $buf = try $path.slurp(:bin) // Buf.new;
    my uint32 $h = 2166136261;
    my Int $n = 0;
    for $buf.list -> $b {
        $h +^= $b.uint32;
        $h *= 16777619;
        $n++;
        last if $n >= $max-bytes;
    }
    sprintf('%08x', $h);
}
