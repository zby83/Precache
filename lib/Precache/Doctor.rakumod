unit module Precache::Doctor;

# doctor 诊断（设计文档 §6.6 / §7.6 / §10 / §13.1 M5）。
#
# 三个入口：
#   check()   —— 全检查项盘点（daemon 状态 / 命中情况 / 快照一致性 / 版本漂移 / 磁盘）
#   why()     —— 「为什么这次没加速」的确定归因（不许"可能有原因"）
#   gc()      —— 复用 Snapshot 的 gc
#
# 归因是「确定」的：只报有证据的结论；没证据就明说「最近没有降级记录」。

use Precache::Paths;
use Precache::Snapshot;
use Precache::Metrics;
use Precache::Proto;
use Precache::Warm;
use Precache::Explain;
use JSON::Fast;

#| runtime.json 摘要（坏文件 → Nil）。
my sub runtime-info() {
    return Nil unless runtime-file.e;
    my $j = try from-json(runtime-file.slurp(:enc('utf8')));
    return Nil unless $j.defined && $j ~~ Associative;
    $j;
}

#| daemon 是否活着（端口探测）；活着返回 runtime.json 内容，死了返回 Nil。
my sub daemon-alive() {
    my $info = runtime-info();
    return Nil unless $info.defined && ($info<port> // Nil).defined;
    my $probe = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return Nil unless $probe.defined;
    try $probe.close;
    $info;
}

#| 走 status op 拿 daemon 实时状态；失败 → Nil（daemon 太老没有 status op）。
my sub daemon-status() {
    my $info = runtime-info();
    return Nil unless $info.defined && ($info<port> // Nil).defined
                   && ($info<token> // Nil).defined;
    my $sock = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return Nil unless $sock.defined;
    LEAVE { try $sock.close }
    my $rd = FrameReader.new(sock => $sock);
    $sock.write(encode-frame(%( op => 'status', id => 1 )));
    my $f = $rd.next-frame;
    return Nil unless $f.defined && ($f<op> // '') eq 'status';
    $f;
}

#| 全检查项盘点 → 输出行 List（每行一条）。
our sub check(--> List) is export {
    my @out;
    my $root = precache-root;
    @out.push("home: {$root.Str}");

    # --- daemon 状态 ---
    my $info = runtime-info();
    my $alive = daemon-alive();
    if !$alive.defined {
        if $info.defined {
            # runtime.json 在但端口探测不过：残留文件（daemon 崩了/被杀）
            @out.push("daemon: not running（runtime.json 残留 pid={$info<pid> // '?'} port={$info<port> // '?'}, 探测失败 → 客户端降级 L2 直跑；下次起 daemon 会重建）");
        }
        else {
            @out.push('daemon: not running（无 runtime.json → 客户端降级 L2 直跑）');
        }
    }
    else {
        my %st = daemon-status();
        my $age = '';
        if %st.defined && %st.defined && (%st<uptime_s> // Nil).defined {
            my $s = %st<uptime_s>.Int;
            $age = $s < 90 ?? "{$s}s"
                !! $s < 5400 ?? "{$s div 60}m{$s % 60}s"
                !! "{$s div 3600}h{($s % 3600) div 60}m";
        }
        elsif ($alive<started_at> // Nil).defined {
            my $dt = try DateTime.new($alive<started_at>.Str);
            $age = $dt.defined ?? "{(time - $dt.posix).Int}s（按 started_at 估）" !! '';
        }
        my $w = %st.defined && %st<worker>.defined
            ?? "worker pid={%st<worker><pid> // '?'}"
            !! 'worker: 无（下次请求现起）';
        @out.push("daemon: running pid={$alive<pid>} port={$alive<port>} up {$age}, {$w}");
        @out.push('  pending: 有蓝绿新 worker 待接管')
            if %st.defined && (%st<pending> // False);
    }

    # --- 预加载（M6：消费 Reku 可达集清单，preload.json 由 daemon 启动时写）---
    my $pm-manifest;
    my $pf = preload-file();
    if $pf.e {
        my $st = try from-json($pf.slurp(:enc('utf8')));
        if $st.defined && $st ~~ Hash {
            my $src = ($st<source> // 'none').Str;
            my $n = @($st<modules> // ()).elems;
            my $reach = $st<reach>;
            $pm-manifest = $st<manifest> if $st<manifest> ~~ Hash;
            my $extra = '';
            if $pm-manifest.defined && $pm-manifest ~~ Hash {
                $extra ~= ", bundle={$pm-manifest<bundle_id> // '?'}"
                        ~ " platform={$pm-manifest<platform> // '?'}"
                        ~ " preload={$pm-manifest<preload> // 0}";
            }
            if $reach.defined && $reach ~~ Hash {
                # 0.8.1：reku-reach 的 reach.unresolved 是条数（数值），旧代码
                # `@(0).elems` 会把标量 0 数成 1 → doctor 误报「未解析 1 条」。
                my $u = $reach<unresolved>;
                my $unres = $u ~~ Positional ?? $u.elems !! ($u // 0).Int;
                $extra = ", 可达 {$reach<reachable>}/不可达 {$reach<unreachable>}"
                       ~ ", confidence=" ~ ($reach<confidence> // '?')
                       ~ ($unres ?? ", 未解析 {$unres} 条" !! '');
            }
            if ($st<fallback> // False) {
                @out.push("preload: 已退化为全量（source={$src}{$extra}）—— {$st<reason> // '?'}");
            }
            elsif $src eq 'none' {
                @out.push('preload: 无（未配置 precache.json / PRECACHE_PRELOAD）');
            }
            else {
                @out.push("preload: {$n} 模块（source={$src}{$extra}）");
            }
        }
        else {
            @out.push('preload: preload.json 损坏（忽略；daemon 下次启动重写）');
        }
    }
    else {
        @out.push('preload: 无记录（daemon 未启动过）');
    }

    # --- bundle 摘要（RakuPM 预编译 manifest；daemon 实时统计优先，否则 preload 摘要）---
    my @bundle-rows;
    if $alive.defined {
        my %bst = daemon-status();
        if %bst.defined && %bst<bundles> ~~ Positional {
            @bundle-rows = @(%bst<bundles>).grep(* ~~ Hash).List;
        }
    }
    if @bundle-rows.elems {
        @out.push("bundles: {+@bundle-rows} 个（daemon 统计）");
        for @bundle-rows -> %b {
            @out.push("  · {%b<package> // '?'}" ~ '@' ~ "{%b<version> // '?'} bundle_id={%b<bundle_id> // '?'}"
                ~ " platform={%b<platform> // '?'} preload={%b<preload_count> // 0}"
                ~ " hits={%b<hits> // 0} failures={%b<failures> // 0}"
                ~ ((%b<last_reason> // '').chars ?? " last={%b<last_reason>}" !! ''));
        }
    }
    elsif $pm-manifest.defined && $pm-manifest ~~ Hash {
        @out.push("bundles: 1 个（来自 preload.json manifest）");
        @out.push("  · {$pm-manifest<package> // '?'}" ~ '@' ~ "{$pm-manifest<version> // '?'}"
            ~ " bundle_id={$pm-manifest<bundle_id> // '?'}"
            ~ " platform={$pm-manifest<platform> // '?'}"
            ~ " preload={$pm-manifest<preload> // 0} hits=0 failures=0");
    }
    else {
        @out.push('bundles: 无');
    }

    # --- 命中情况（metrics.jsonl）---
    my %sum = Precache::Metrics::summarize();
    if %sum<count> == 0 {
        @out.push('metrics: 无记录（还没跑过 precache 命令）');
    }
    else {
        my $pct = %sum<eval_count> > 0
            ?? sprintf('%.1f', %sum<degraded> / %sum<eval_count> * 100)
            !! '0.0';
        @out.push("metrics: eval {%sum<eval_count>} 次, 降级/异常 {%sum<degraded>} ({$pct}%), avg {%sum<avg_ms>}ms, p95 {%sum<p95_ms>}ms");
    }

    # --- 快照一致性 ---
    my @snaps = Precache::Snapshot::list-snapshots();
    @out.push("snapshots: {+@snaps} 个");
    for @snaps -> $s {
        my $dir = snapshots-dir.add($s<id>);
        my $ok = $dir.add('manifest.json').e && $dir.add('precomp').d;
        my $valid = ($s<validated> // False) ?? 'valid' !! 'unvalidated';
        my $kb = (($s<size_bytes> // 0).Int div 1024);
        @out.push("  · {$s<id>} {$valid}, {$s<file_count>} files, {$kb}KB" ~ ($ok ?? '' !! ' (目录不完整!)'));
    }

    # --- 版本漂移 ---
    my $ver = Precache::Snapshot::raku-version();
    for @snaps -> $s {
        if ($s<raku_version> // '') ne $ver {
            @out.push("WARN: 快照 {$s<id>} 由 raku {$s<raku_version>} 生成，当前 {$ver} —— 铺开会因版本键不匹配跳过");
        }
    }

    # --- 磁盘占用 ---
    my $total = 0;
    $total += ($_<size_bytes> // 0).Int for @snaps;
    @out.push("disk: 快照合计 {$total div 1024}KB（清理：precache-snapshot gc）");

    # --- P3 预热状态 ---
    my %warm = try { Precache::Warm::warm-status() } // %();
    my Str $warm-root-env = (%*ENV<PRECACHE_WARM_ROOT> // '').Str;
    if (%warm<exists> // False) {
        my %lp = %(%warm<last_plan> // %());
        my Str $ch-str = @(%lp<changed> // ()).join(',');
        my Str $af-str = @(%lp<affected> // ()).join(',');
        @out.push("warm: root={%warm<root> // '?'} gen={%warm<generation> // 0} files={%warm<file_count> // 0} "
            ~ "last_plan=changed({$ch-str})/affected({$af-str}) done={%lp<done> // 0} failed={%lp<failed> // 0}");
    }
    elsif $warm-root-env.chars {
        @out.push("warm: enabled root={$warm-root-env}（暂无 warm-state.json；daemon 周期轮询后将生成）");
    }
    else {
        @out.push('warm: 未启用（PRECACHE_WARM_ROOT 未设置）');
    }

    @out.List;
}

#| --why：对最近一次「没加速」给确定归因。返回原因行 List。
our sub why(--> List) is export {
    my @rows = Precache::Metrics::read;
    my @out;

    # 最近 20 条里找降级证据
    my @recent = @rows.tail(20).List;
    my @degr = @recent.grep({ ($_<degraded> // False) ?? True !! False }).List;

    if !+@degr {
        if !+@rows {
            @out.push('最近没有 precache 运行记录，没法归因。先跑一次 precache -e … 再看。');
        }
        else {
            @out.push("最近 {+@rows} 条请求无降级 —— 加速正常，没有「为什么没加速」的证据。");
        }
        return @out.List;
    }

    # 计数最近的降级原因
    my %by-reason;
    for @degr -> $r {
        my $k = ($r<reason> // 'unknown').Str;
        %by-reason{$k} = (%by-reason{$k} // 0) + 1;
    }
    @out.push("最近降级 {+@degr} 次，按原因：");
    my %REASONS = %(
        no_runtime         => '无 runtime.json：daemon 没起 → L2 直跑（手动起：raku bin/precache-daemon.raku）',
        connect_failed     => '连不上 daemon（端口失效/daemon 崩了）→ L2 直跑',
        disabled_by_env    => 'PRECACHE_DISABLE=1 生效 → 强制直跑',
        unsupported_form   => '命令形态不走加速（支持 -e / 脚本 / run --manifest；-I/-M 等降级）',
        daemon_not_running => '无 runtime.json：daemon 没起 → L2 直跑',
        version_drift      => 'raku 版本变了，快照键不匹配 → 重建',
        manifest_missing   => 'run --manifest 指定的 manifest 文件不存在 → 源码直跑',
        manifest_corrupt   => 'manifest 损坏/不是合法 JSON → 拒绝复用，源码直跑',
        manifest_schema    => 'manifest schema 不是 1（版本契约不兼容）→ 源码直跑',
        manifest_fields    => 'manifest 缺少必须字段 → 源码直跑',
        manifest_bundle_id => 'manifest bundle_id 复算不一致（被篡改/旧缓存）→ 源码直跑',
        manifest_platform  => 'manifest 平台（raku/moar/backend/os/arch/tag）与当前运行时或目录 tag 不匹配 → 重编/直跑',
        manifest_no_precomp => 'bundle 无预编译产物（precomp_ok=false / 编译失败）→ 源码直跑',
        manifest_invalid   => 'manifest 无效 → 源码直跑',
        precomp_missing    => 'manifest 的 provides.precomp 文件或 include 目录缺失 → 源码直跑',
        script_missing     => '入口脚本不存在 → 直跑 raku 保留同样报错',
        worker_spawn_failed => '预编译 worker 无法启动 → 校验阶段失败，安全回退直跑',
        worker_died        => 'worker 执行中异常退出（脚本可能已产生副作用，不重复执行）',
        timeout            => 'worker 执行超时被强杀（exit 124；不重复执行）',
        busy               => 'daemon 反压拒绝（busy）→ 本次直跑',
        protocol_error     => 'daemon 协议错误/提前断开 → 本次直跑',
        daemon_fallback    => 'daemon 校验未通过并返回 fallback → 源码直跑',
    );
    for %by-reason.sort({ $^b.value <=> $^a.value }) -> $p {
        my $k = $p.key.Str;
        my $n = $p.value.Int;
        @out.push("  {$n}× {$k} —— {%REASONS{$k} // $k}");
    }

    # 超时单独点名（用户最关心的「这次还是慢」）
    my @timeouts = @degr.grep({ ($_<exit_code> // 0).Int == 124 }).List;
    @out.push("其中 {+@timeouts} 次是请求超时（exit 124，代码跑超 PRECACHE_TIMEOUT_MS）—— 不是没连上，是代码本身慢。")
        if +@timeouts;

    # 版本漂移的静态检查
    my $ver = Precache::Snapshot::raku-version();
    my @drift = Precache::Snapshot::list-snapshots().grep({ ($_<raku_version> // '') ne $ver }).List;
    @out.push("另外：{+@drift} 个快照版本漂移（当前 raku {$ver}），恢复时会跳过。")
        if +@drift;

    @out.List;
}

#| --json check：结构化体检（Datum doctor observation 消费）。
our sub check-json(--> Hash:D) is export {
    my $info = runtime-info();
    my %info = $info.defined ?? %($info) !! %();
    my $alive = daemon-alive();
    my $st-raw = $alive.defined ?? daemon-status() !! Nil;
    my %st = $st-raw.defined ?? %($st-raw) !! %();
    my %sum = Precache::Metrics::summarize();
    my @snaps = Precache::Snapshot::list-snapshots();
    my Str $ver = Precache::Snapshot::raku-version();
    my @snap-items = @snaps.map(-> $s {
        my $dir = snapshots-dir.add(($s<id> // '').Str);
        my Bool $complete = $dir.add('manifest.json').e && $dir.add('precomp').d;
        %(
            id           => ($s<id> // '').Str,
            raku_version => ($s<raku_version> // '').Str,
            validated    => ?($s<validated> // False),
            file_count   => ($s<file_count> // 0).Int,
            size_bytes   => ($s<size_bytes> // 0).Int,
            complete     => $complete,
            drift        => (($s<raku_version> // '') ne $ver),
        );
    }).List;
    my %warm = try { Precache::Warm::warm-status() } // %();
    my Str $warm-root = (%*ENV<PRECACHE_WARM_ROOT> // '').Str;
    my Int $eval-n = (%sum<eval_count> // 0).Int;
    my Int $deg-n = (%sum<degraded> // 0).Int;
    %(
        schema  => 'precache-doctor-1',
        kind    => 'check',
        ok      => True,
        home    => precache-root.Str,
        daemon  => %(
            running         => ?$alive.defined,
            runtime_present => ?%info.elems,
            pid             => ($alive.defined ?? ($info<pid> // Nil) !! Nil),
            port            => ($alive.defined ?? ($info<port> // Nil) !! Nil),
            pending         => ?(%st<pending> // False),
            status          => %st,
        ),
        metrics => %(
            count          => (%sum<count> // 0).Int,
            eval_count     => $eval-n,
            degraded       => $deg-n,
            degraded_rate  => ($eval-n > 0 ?? (100e0 * $deg-n / $eval-n).round(0.01) !! 0e0),
            avg_ms         => (%sum<avg_ms> // 0),
            p95_ms         => (%sum<p95_ms> // 0),
            last_reason    => (%sum<last_reason> // ''),
        ),
        snapshots => %(
            count        => @snaps.elems,
            raku_version => $ver,
            drift_count  => @snap-items.grep(*<drift>).elems,
            items        => @snap-items,
        ),
        preload => %( present => ?preload-file().e ),
        warm    => %(
            enabled => ?($warm-root.chars || (%warm<exists> // False)),
            root    => ($warm-root.chars ?? $warm-root !! (%warm<root> // '')),
            state   => %warm,
        ),
    );
}

#| --json why：结构化降级归因。
our sub why-json(--> Hash:D) is export {
    my @rows = Precache::Metrics::read;
    my @recent = @rows.tail(20).List;
    my @degr = @recent.grep({ ($_<degraded> // False) ?? True !! False }).List;
    my %by-reason;
    for @degr -> $r {
        my Str $k = ($r<reason> // 'unknown').Str;
        %by-reason{$k} = (%by-reason{$k} // 0) + 1;
    }
    my @timeouts = @degr.grep({ ($_<exit_code> // 0).Int == 124 }).List;
    my Str $ver = Precache::Snapshot::raku-version();
    my @drift = Precache::Snapshot::list-snapshots().grep({
        ($_<raku_version> // '') ne $ver
    }).List;
    my Str $msg;
    if !+@degr {
        $msg = !+@rows ?? '最近没有 precache 运行记录，没法归因'
            !! "最近 {+@rows} 条请求无降级 —— 加速正常";
    }
    else {
        $msg = "最近降级 {+@degr} 次";
    }
    %(
        schema         => 'precache-doctor-1',
        kind           => 'why',
        ok             => True,
        total          => @rows.elems,
        recent         => @recent.elems,
        degraded       => @degr.elems,
        by_reason      => %by-reason,
        timeouts       => @timeouts.elems,
        snapshot_drift => @drift.elems,
        raku_version   => $ver,
        message        => $msg,
    );
}

#| --gc：复用 Snapshot 的 gc；返回被删 id 列表。
our sub gc(:$keep = 3, :$max-mb = 100 --> List) is export {
    Precache::Snapshot::gc-snapshots(keep => $keep.Int, max-mb => $max-mb.Int);
}

#| --precomp：与 precache explain 共用的 precomp 归因整合（doctor schema）。
our sub precomp(
    Str:D :$module-log = '',
    Str:D :$startup-json = '',
    Str:D :$root = '',
    Str:D :$manifest = '',
    Str:D :$facts = '',
    --> Hash:D
) is export {
    my %r = Precache::Explain::explain(
        :$module-log, :$startup-json, :$root, :$manifest, :facts-file($facts),
    );
    %(
        schema        => 'precache-doctor-1',
        kind          => 'precomp',
        ok            => True,
        generated_at  => DateTime.now.Str,
        primary_cause => %r<primary_cause>,
        summary       => %r<summary>,
        attributions  => %r<attributions>,
        precomp       => %r,
    );
}
