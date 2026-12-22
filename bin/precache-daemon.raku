#!/usr/bin/env raku
# precache-daemon —— 调度与生命周期（设计文档 §6.2；v0.4.0 / M3 版）。
#
# M2：隔离分级（shared / recycled / isolated）+ 超时强杀（exit 124）。
# M3：蓝绿轮换——
#   · 触发：shared worker 服务请求数 ≥ PRECACHE_MAX_REQUESTS（默认 2000）
#          或 每 PRECACHE_RSS_EVERY（默认 25）个请求查一次 RSS，超 PRECACHE_MAX_RSS_MB（默认 500）。
#   · 做法：触发后后台线程 spawn 新 worker（不阻塞主循环），标为 pending；
#          下一个请求到来时切换：新 worker 接管，旧 worker 立刻杀，计数清零。
#   · worker 连接走独立监听口 $wserver（后台 spawn 不和客户端 accept 抢 accept）。
# 未做（M4+）：空闲自杀、队列反压、请求 timing 字段、status/recycle op、快照。

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Proto;
use Precache::Paths;
use Precache::Isolation;
use Precache::Proc;
use Precache::Metrics;
use Precache::Preload;
use Precache::Manifest;
use Precache::Warm;
use Precache::WorkerProfile;
use JSON::Fast;

my $worker-file = $?FILE.IO.parent.add('precache-worker.raku').absolute;
my $raku = $*EXECUTABLE.Str;

# C4（0.23.0）：受控 worker profile 采集 —— 仅显式开启（--profile-out=DIR / PRECACHE_PROFILE_OUT）。
my Str $arg-profile-out = '';
{
    my @args = @*ARGS;
    my Int $i = 0;
    while $i < @args.elems {
        my Str $a = @args[$i].Str;
        if $a ~~ /^ '--profile-out=' (.*) $/ { $arg-profile-out = ~$0 }
        elsif $a eq '--profile-out' && $i + 1 < @args.elems { $i++; $arg-profile-out = @args[$i].Str }
        elsif $a eq '--help' || $a eq '-h' {
            say "用法: precache-daemon [--profile-out=DIR]";
            say "  --profile-out=DIR  开启受控 worker profile 采集（默认关闭；也可用 PRECACHE_PROFILE_OUT）";
            exit 0;
        }
        $i++;
    }
}
my Str $profile-out-dir = resolve-profile-dir(:arg($arg-profile-out));
my Int $profile-collected = 0;
my $profile-last = Nil;

# --- 单实例 -------------------------------------------------------------------
if runtime-file.e {
    my $old = try from-json(runtime-file.slurp);
    if $old.defined && $old ~~ Associative && ($old<port> // Nil).defined {
        my $probe = try IO::Socket::INET.new(:host<127.0.0.1>, :port($old<port>.Int));
        if $probe.defined {
            $probe.close;
            say "precache-daemon 已在运行（pid {$old<pid> // '?'}）";
            exit 0;
        }
    }
}

ensure-dirs;
my $server = IO::Socket::INET.new(:listen, :localaddr<127.0.0.1>, :localport(0));
my $port = $server.localport;
my $wserver = IO::Socket::INET.new(:listen, :localaddr<127.0.0.1>, :localport(0));
my $wport = $wserver.localport;
my $token = (^32).map({ (0..255).pick.fmt('%02x') }).join;

runtime-file.spurt(to-json(%(
    pid          => $*PID,
    port         => $port,
    token        => $token,
    proto        => PROTO-VERSION,
    started_at   => DateTime.now.Str,
    raku_version => $*RAKU.compiler.version.Str,
)), :enc('utf8'));

END {
    try { runtime-file.unlink if runtime-file.e && runtime-file.slurp.contains($*PID.Str) }
}

say "precache-daemon listening 127.0.0.1:$port pid=$*PID";

# --- M6：预加载清单（消费 Reku 可达集清单，设计 §11）——启动解析一次 ---------
# env PRECACHE_PRELOAD > precache.json preload > precache.json reach（调 reku）> 无。
# 失败一律退化（resolve 不 die，异常也兜住）：预加载是加速手段，不能把启动搞挂。
my %preload;
try {
    %preload = Precache::Preload::resolve();
    CATCH {
        default {
            %preload = %( modules => (), source => 'none', fallback => False,
                          reason => 'resolve 失败: ' ~ .message, reach => Nil,
                          include => () );
        }
    }
}
my @preload-inc = @(%preload<include> // ()).map(*.Str).List;
my $preload-csv = @(%preload<modules> // ()).join(',');
try { preload-file.spurt(to-json(%preload, :sorted-keys), :enc('utf8')) };
say "precache-daemon: preload " ~ (@(%preload<modules> // ()).elems)
  ~ " 模块（source={%preload<source> // 'none'}）"
  ~ ((%preload<fallback> // False) ?? " [退化: {%preload<reason>}]" !! '');

# --- 轮换阈值 / 空闲自杀 / 反压 -------------------------------------------------
my Int $max-req = (%*ENV<PRECACHE_MAX_REQUESTS> // '2000').Int;
$max-req = 2000 if $max-req <= 0;
my Int $max-rss = (%*ENV<PRECACHE_MAX_RSS_MB> // '500').Int;
my Int $rss-every = (%*ENV<PRECACHE_RSS_EVERY> // '25').Int;

# 空闲自杀（§6.2）：默认 30 分钟无请求自动退出；0 = 关。
my Int $idle-exit-s = (%*ENV<PRECACHE_IDLE_EXIT_S> // '1800').Int;
$idle-exit-s = 0 if $idle-exit-s < 0;
# 队列反压（§7.3）：正在服务的连接数（串行模型下即"队列长度"）超过则拒绝。
my Int $backlog-max = (%*ENV<PRECACHE_BACKLOG_MAX> // '32').Int;
$backlog-max = 32 if $backlog-max <= 0;
# 自动快照（§7.5 T3/T4 简化版）：空闲期把 cwd 的 .precomp 打快照；0 = 关。
my Int $auto-snapshot = (%*ENV<PRECACHE_AUTO_SNAPSHOT> // '0').Int;

my Lock $spawn-lock .= new;
my Lock $state-lock .= new;

my $shared;   # 长期 worker：%( sock, rd, proc, pid )
my $pending;  # 蓝绿：已就绪待接管的新 worker
my Bool $rotating = False;
my Int $served = 0;
my Int $degraded-count = 0;      # daemon 侧降级/异常请求数（status op 报告用）
my Int $started-at = time;       # uptime 计算
my Int $last-request-at = time;  # 空闲自杀计时基准（任何连接都算活动）
my %bundles;            # bundle_id => summary（给 status/doctor 展示）
my %manifest-workers;   # key => worker（按 manifest + preload + mode 复用）
my %profile-workers;    # key => worker（语义 profile：编译期绑定适配 Callable）

# --- P3 预热调度集成（PRECACHE_WARM_ROOT 非空时周期触发 precache-warm --once） ---
my Str $warm-root = (%*ENV<PRECACHE_WARM_ROOT> // '').Str;
my Int $warm-interval = (%*ENV<PRECACHE_WARM_INTERVAL_S> // '5').Int;
$warm-interval = 0 if $warm-interval < 0;
my Str $warm-state-file = Precache::Warm::default-state-file.Str;
my Str $warm-script = $?FILE.IO.parent.add('precache-warm').absolute.Str;
my Bool $warm-running = False;
my Int $last-warm-at = 0;
my $warm-last;
my Int $warm-refresh-count = 0;
my Str $warm-refresh-last = '';
my $warm-last-stamp;

sub spawn-worker(:@inc-dirs = @preload-inc, Str :$preloads = $preload-csv,
                 Str :$install-root = '', :@child-inc = () --> Hash) {
    # argv：raku [-I<include>...] worker.raku <wport> <token> <preload-csv> [child-include...]
    my @argv = ($raku, |@inc-dirs.map({ '-I' ~ $_ }), $worker-file,
                $wport.Str, $token, $preloads, |@child-inc);
    # 预编译包依赖装在 manifest.install_root（inst# 仓库）；worker 与脚本子进程都要继承。
    my $old-lib = %*ENV<RAKULIB>;
    if $install-root.chars {
        %*ENV<RAKULIB> = 'inst#' ~ $install-root
            ~ (($old-lib // '').chars ?? ',' ~ $old-lib !! '');
    }
    my $proc = Proc::Async.new(|@argv);
    try $proc.start;
    loop {
        my $conn = $wserver.accept;
        my $rd = FrameReader.new(sock => $conn);
        my $f = $rd.next-frame;
        if $f.defined && ($f<op> // '') eq 'worker-hello'
           && ($f<token> // '') eq $token {
            my %w = %( sock => $conn, rd => $rd, proc => $proc,
                       pid => ($f<pid> // 0).Int,
                       preloaded => @($f<preloaded> // ()).map(*.Str).List,
                       preload_failed => @($f<preload_failed> // ()).map(*.Str).List );
            if $install-root.chars {
                if $old-lib.defined { %*ENV<RAKULIB> = $old-lib } else { %*ENV<RAKULIB>:delete }
            }
            return %w;
        }
        try $conn.close;
    }
}

sub safe-spawn(*%args --> Hash) { $spawn-lock.protect({ spawn-worker(|%args) }) }

#| 语义 profile worker：启动一个 bootstrap 脚本，在编译期 use 适配模块并绑定
#| Callable（POC：Rakuish::Precache::eval-tier1 + Precache::ProfileWorker）。
sub spawn-profile-worker(Str:D $adapter, @inc-dirs, Str :$install-root = '' --> Hash) {
    die "bad adapter name: $adapter" unless $adapter ~~ /^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>*
        [ '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* ]* '::' <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* $/;
    my $idx = $adapter.rindex('::');
    my Str $mod = $adapter.substr(0, $idx);
    my Str $meth = $adapter.substr($idx + 2);
    my $pre-lib = $?FILE.IO.parent.parent.add('lib').absolute.Str;
    my $pdir = precache-root.add('profiles');
    try { $pdir.mkdir unless $pdir.e };
    my Str $boot = $pdir.add("boot-{$*PID}-" ~ (now * 1000000).Int ~ '.raku').absolute.Str;
    $boot.IO.spurt(
        "use {$mod};\nuse Precache::ProfileWorker;\n"
        ~ "Precache::ProfileWorker::serve(&{$mod}::{$meth}, "
        ~ q{port => @*ARGS[0].Int, token => (@*ARGS[1] // ''), adapter => '} ~ $adapter ~ q{');} ~ "\n",
        :enc('utf8'));
    my @argv = ($raku, '-I' ~ $pre-lib, |@inc-dirs.map({ '-I' ~ $_ }),
                $boot, $wport.Str, $token);
    my $old-lib = %*ENV<RAKULIB>;
    if $install-root.chars {
        %*ENV<RAKULIB> = 'inst#' ~ $install-root
            ~ (($old-lib // '').chars ?? ',' ~ $old-lib !! '');
    }
    my $proc = Proc::Async.new(|@argv);
    try $proc.start;
    loop {
        my $conn = $wserver.accept;
        my $rd = FrameReader.new(sock => $conn);
        my $f = $rd.next-frame;
        if $f.defined && ($f<op> // '') eq 'worker-hello'
           && ($f<token> // '') eq $token {
            my %w = %( sock => $conn, rd => $rd, proc => $proc,
                       pid => ($f<pid> // 0).Int,
                       preloaded => @($f<preloaded> // ()).map(*.Str).List,
                       preload_failed => @($f<preload_failed> // ()).map(*.Str).List );
            if $install-root.chars {
                if $old-lib.defined { %*ENV<RAKULIB> = $old-lib } else { %*ENV<RAKULIB>:delete }
            }
            return %w;
        }
        try $conn.close;
    }
}

sub safe-spawn-profile(Str:D $adapter, @inc-dirs, Str :$install-root = '' --> Hash) {
    $spawn-lock.protect({ spawn-profile-worker($adapter, @inc-dirs, :$install-root) })
}

sub kill-worker(%w --> Nil) {
    try { %w<proc>.kill if (%w<proc> // Nil).defined }
    try { %w<sock>.close if (%w<sock> // Nil).defined }
}

sub send-done($conn, Int $id, Int $code, Str $err --> Nil) {
    try $conn.write(encode-frame(%( op => 'done', id => $id, exit_code => $code, err => $err )));
}

#| 把 worker 的帧转给客户端，直到 done 或超时/死亡。返回 'done' | 'timeout' | 'died'。
sub relay-to-client($conn, %w, Int $timeout-ms --> Str) {
    my $result = Promise.new;
    my Bool $abandoned = False;
    my $t = Thread.start({
        my $res = 'done';
        loop {
            my $f = %w<rd>.next-frame;
            unless $f.defined { $res = 'died'; last }
            try { $conn.write(encode-frame($f)) unless $abandoned }
            my Str $fop = ($f<op> // '').Str;
            if $fop eq 'fallback' {
                $res = 'fallback';
                last;
            }
            last if $fop eq 'done';
        }
        $result.keep($res);
    });
    my $dl = Promise.in($timeout-ms / 1000);
    await Promise.anyof($result, $dl);
    if $result.status ~~ Planned {
        $abandoned = True;
        kill-worker(%w);
        sleep 0.05;
        return 'timeout';
    }
    $result.result;
}

#| 触发蓝绿预热（后台）：spawn 新 worker → 放进 $pending 等下一个请求来切换。
sub start-rotation(--> Nil) {
    $state-lock.protect: {
        return if $rotating || $pending.defined;
        $rotating = True;
    };
    my $t = Thread.start({
        my $w = safe-spawn();
        $state-lock.protect: {
            $pending = $w;
            $rotating = False;
        };
    });
}

my Int $in-flight = 0;    # 正在服务的连接数（串行模型 ≈ 队列长度）

sub send-fallback($conn, Int $id, Str $code, Str $reason --> Nil) {
    try $conn.write(encode-frame(%( op => 'fallback', id => $id, code => $code, reason => $reason )));
}

sub bundle-stat-for(%v, Str $fallback-key --> Hash) {
    my Str $bid = (%v<bundle_id> // '').Str;
    my $key = $bid.chars ?? $bid !! $fallback-key;
    %bundles{$key} //= %(
        bundle_id => $bid, package => (%v<package> // '').Str,
        version => (%v<version> // '').Str, platform => (%v<platform> // '').Str,
        preload_count => @(%v<preload> // ()).elems,
        hits => 0, failures => 0, last_reason => '',
        last_manifest => (%v<summary><manifest> // '').Str,
    );
    %bundles{$key};
}

sub handle-run-manifest($conn, %req --> Nil) {
    my $id = (%req<id> // 0).Int;
    my Str $mpath = (%req<manifest> // '').Str;
    my Str $script = (%req<script> // '').Str;
    my @sargs = @(%req<script_args> // ()).list;
    my Str $cwd = (%req<cwd> // '').Str;
    my Str $stdin = (%req<stdin> // '').Str;
    my Int $timeout = (%req<timeout_ms> // 30000).Int;
    $timeout = 30000 if $timeout <= 0;
    my $t0 = now;

    my %v = validate-manifest-file($mpath.IO);
    my $stat := bundle-stat-for(%v, $mpath);
    unless %v<ok> {
        my Str $code = (%v<code> // 'manifest_invalid').Str;
        my Str $reason = (%v<reason> // $code).Str;
        $stat<failures>++;
        $stat<last_reason> = $code;
        $degraded-count++;
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => (%v<bundle_id> // ''),
            package => (%v<package> // ''), platform => (%v<platform> // ''),
            exit_code => 0, total_ms => ((now - $t0) * 1000).Int,
            degraded => True, reason => $code ));
        send-fallback($conn, $id, $code, $reason);
        return;
    }

    unless $script.chars && $script.IO.f {
        $stat<failures>++;
        $stat<last_reason> = 'script_missing';
        $degraded-count++;
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, exit_code => 0,
            total_ms => ((now - $t0) * 1000).Int, degraded => True, reason => 'script_missing' ));
        send-fallback($conn, $id, 'script_missing', "入口脚本不存在：{$script}");
        return;
    }

    $stat<hits>++;
    my @pre-mod = (@(%preload<modules> // ()), |@(%v<preload> // ())).unique.List;
    my Str $pcsv = @pre-mod.join(',');
    my @inc-dirs = (@(%v<include> // ()), |@(%preload<include> // ())).unique.List;
    my Str $req-mode = (%req<isolation> // 'auto').Str;
    my Str $hint = (%v<isolation> // 'auto').Str;
    my Str $mode = 'shared';
    if $req-mode (elem) <shared recycled isolated> { $mode = $req-mode }
    elsif $req-mode ne 'auto' { $mode = $hint (elem) <shared recycled isolated> ?? $hint !! 'isolated' }
    else { $mode = $hint (elem) <shared recycled isolated> ?? $hint !! 'shared' }

    my Str $key = $mpath ~ "\0" ~ $pcsv ~ "\0" ~ @inc-dirs.join("\x1f") ~ "\0" ~ $mode;
    my %spawn-args = (
        inc-dirs => @inc-dirs, preloads => $pcsv,
        install-root => (%v<install-root> // '').Str, child-inc => @inc-dirs,
    );
    my %w;
    if $mode eq 'isolated' || !(%manifest-workers{$key}:exists) {
        %w = safe-spawn(|%spawn-args);
        %manifest-workers{$key} = %w unless $mode eq 'isolated';
    }
    else {
        %w = %manifest-workers{$key};
    }

    my $payload = encode-frame(%(
        op => 'script', id => $id, script => $script,
        script_args => [@sargs>>.Str], cwd => $cwd, stdin => $stdin,
        timeout_ms => $timeout,
    ));
    my Bool $sent = False;
    for 1..2 -> $attempt {
        my $okw = try { %w<sock>.write($payload); True } // False;
        if $okw { $sent = True; last }
        kill-worker(%w);
        %manifest-workers{$key}:delete unless $mode eq 'isolated';
        %w = safe-spawn(|%spawn-args);
        %manifest-workers{$key} = %w unless $mode eq 'isolated';
    }
    unless $sent {
        $stat<failures>++;
        $stat<last_reason> = 'worker_spawn_failed';
        $degraded-count++;
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, exit_code => 70,
            total_ms => ((now - $t0) * 1000).Int, degraded => True, reason => 'worker_spawn_failed' ));
        send-fallback($conn, $id, 'worker_spawn_failed', 'worker 无法启动');
        return;
    }

    my $res = relay-to-client($conn, %w, $timeout);
    my Int $total-ms = ((now - $t0) * 1000).Int;
    if $res eq 'timeout' {
        send-done($conn, $id, 124, "超时（>{$timeout} ms），已强杀 worker");
        $stat<failures>++; $stat<last_reason> = 'timeout'; $degraded-count++;
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, exit_code => 124,
            total_ms => $total-ms, degraded => True, reason => 'timeout' ));
        kill-worker(%w);
        %manifest-workers{$key}:delete unless $mode eq 'isolated';
    }
    elsif $res eq 'died' {
        send-done($conn, $id, 70, 'worker 异常退出');
        $stat<failures>++; $stat<last_reason> = 'worker_died'; $degraded-count++;
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, exit_code => 70,
            total_ms => $total-ms, degraded => True, reason => 'worker_died' ));
        kill-worker(%w);
        %manifest-workers{$key}:delete unless $mode eq 'isolated';
    }
    else {
        $stat<last_reason> = '';
        Precache::Metrics::append(%( op => 'run-manifest', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, exit_code => 0,
            total_ms => $total-ms, degraded => False ));
        if $mode (elem) <isolated recycled> {
            kill-worker(%w);
            %manifest-workers{$key}:delete;
        }
    }
}

#| 通用语义 profile-exec（Precache 侧，不含项目业务）：
#| manifest 校验 → 声明式 match.argv 命中 profile → 编译期绑定 adapter 的 worker →
#| adapter 返回结构化 fallback / out+err+exit → 转发给 shim。
sub handle-profile-exec($conn, %req --> Nil) {
    my $id = (%req<id> // 0).Int;
    my Str $mpath = (%req<manifest> // '').Str;
    my @argv = @(%req<argv> // ()).map(*.Str).List;
    my Str $cwd = (%req<cwd> // '').Str;
    my Bool $ctty = ?(%req<client_tty> // False);
    my Str $direct = (%req<direct> // '').Str;
    my Int $timeout = (%req<timeout_ms> // 30000).Int;
    $timeout = 30000 if $timeout <= 0;
    my $t0 = now;

    my %v = validate-manifest-file($mpath.IO);
    my $stat := bundle-stat-for(%v, $mpath);
    my sub fail-fallback(Str $code-name, Str $reason) {
        $stat<failures>++; $stat<last_reason> = $code-name; $degraded-count++;
        Precache::Metrics::append(%( op => 'profile-exec', bundle_id => (%v<bundle_id> // ''),
            package => (%v<package> // ''), platform => (%v<platform> // ''),
            profile => '', exit_code => 0, total_ms => ((now - $t0) * 1000).Int,
            degraded => True, reason => $code-name ));
        send-fallback($conn, $id, $code-name, $reason);
    }
    unless %v<ok> {
        fail-fallback((%v<code> // 'manifest_invalid').Str, (%v<reason> // 'invalid').Str);
        return;
    }
    my %match = match-profile(%v<manifest>, @argv);
    unless %match<ok> {
        fail-fallback('no_profile_match', 'argv 未匹配 manifest profiles');
        return;
    }
    my Str $pname = %match<name>.Str;
    my %prof = %(%match<profile> // %());
    my %ad = %(%prof<adapter> // %());
    my Str $adapter = (%ad<module> // '').Str ~ '::' ~ (%ad<handler> // '').Str;
    $stat<hits>++;
    my @inc-dirs = @(%v<include> // ()).map(*.Str).List;
    my Str $key = $mpath ~ "\0" ~ $pname ~ "\0" ~ $adapter ~ "\0" ~ @inc-dirs.join("\x1f");
    my %w;
    if %profile-workers{$key}:exists {
        %w = %profile-workers{$key};
    }
    else {
        try {
            %w = safe-spawn-profile($adapter, @inc-dirs, install-root => (%v<install-root> // '').Str);
            %profile-workers{$key} = %w;
            CATCH { default { %w = %() } }
        }
    }
    if !%w.defined || !%w.elems {
        fail-fallback('profile_worker_failed', "profile worker 无法启动（{$adapter}）");
        return;
    }
    my $payload = encode-frame(%(
        op => 'profile-exec', id => $id, profile => $pname, argv => [@argv],
        binds => (%match<binds> // %()), cwd => $cwd, client_tty => $ctty,
        direct => $direct, timeout_ms => $timeout,
    ));
    my Bool $sent = False;
    for 1..2 -> $attempt {
        my $okw = try { %w<sock>.write($payload); True } // False;
        if $okw { $sent = True; last }
        kill-worker(%w);
        %profile-workers{$key}:delete;
        try {
            %w = safe-spawn-profile($adapter, @inc-dirs, install-root => (%v<install-root> // '').Str);
            %profile-workers{$key} = %w;
            CATCH { default { %w = %() } }
        }
    }
    unless $sent {
        fail-fallback('profile_worker_failed', "profile worker 写入失败（{$adapter}）");
        return;
    }
    my $res = relay-to-client($conn, %w, $timeout);
    my Int $total-ms = ((now - $t0) * 1000).Int;
    if $res eq 'timeout' {
        send-done($conn, $id, 124, "超时（>{$timeout} ms），已强杀 worker");
        $stat<failures>++; $stat<last_reason> = 'timeout'; $degraded-count++;
        Precache::Metrics::append(%( op => 'profile-exec', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, profile => $pname,
            exit_code => 124, total_ms => $total-ms, degraded => True, reason => 'timeout' ));
        kill-worker(%w); %profile-workers{$key}:delete;
    }
    elsif $res eq 'died' {
        send-done($conn, $id, 70, 'profile worker 异常退出');
        $stat<failures>++; $stat<last_reason> = 'worker_died'; $degraded-count++;
        Precache::Metrics::append(%( op => 'profile-exec', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, profile => $pname,
            exit_code => 70, total_ms => $total-ms, degraded => True, reason => 'worker_died' ));
        kill-worker(%w); %profile-workers{$key}:delete;
    }
    elsif $res eq 'fallback' {
        $stat<failures>++; $stat<last_reason> = 'profile_fallback'; $degraded-count++;
        Precache::Metrics::append(%( op => 'profile-exec', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, profile => $pname,
            exit_code => 0, total_ms => $total-ms, degraded => True, reason => 'profile_fallback' ));
    }
    else {
        $stat<last_reason> = '';
        Precache::Metrics::append(%( op => 'profile-exec', bundle_id => %v<bundle_id>,
            package => %v<package>, platform => %v<platform>, profile => $pname,
            exit_code => 0, total_ms => $total-ms, degraded => False ));
    }
}
#| C4（0.23.0）：受控 profile 采集。每次请求独立起一个带 --profile 的短命专用 worker，
#| 跑完 runs 次 eval 后发 shutdown 让它优雅退出（MoarVM 才落盘 profile），与常驻 shared
#| worker 完全隔离；任何失败只影响本次请求，daemon 服务继续。契约见 docs/WORKER-PROFILE-CONTRACT.md。
sub handle-profile-collect($conn, $req --> Nil) {
    my Int $id = ($req<id> // 0).Int;
    my $reply = sub (%res) { try $conn.write(encode-frame(%res)) };

    if !$profile-out-dir.chars {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('disabled'),
            :error('profile_not_enabled'),
            :reason('daemon 未开启 profile 采集（启动参数 --profile-out=DIR 或环境变量 PRECACHE_PROFILE_OUT）')));
        return;
    }

    my Str $code = ($req<code> // '').Str;
    if !$code.chars {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('invalid_request'),
            :error('code 不能为空'), :reason('code_missing')));
        return;
    }

    my Str $target = ($req<target> // 'dedicated').Str;
    if $target ne 'dedicated' {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('unsupported'),
            :error('attach_unsupported'),
            :reason('MoarVM profiler 只能在进程启动时开启，不能 attach 到已常驻 worker；请用 target=dedicated'),
            :profile-kind((($req<kind> // 'instrumented').Str))));
        return;
    }

    my Str $kind = ($req<kind> // 'instrumented').Str;
    unless profile-kind-valid($kind) {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('invalid_request'),
            :error("不支持的 kind: $kind（支持 instrumented | heap）"), :reason('invalid_kind')));
        return;
    }

    my Int $runs = ($req<runs> // 1).Int;
    if $runs < 1 || $runs > MAX-RUNS {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('invalid_request'),
            :error("runs 超出范围 1.." ~ MAX-RUNS ~ ": $runs"), :reason('invalid_runs'), :profile-kind($kind)));
        return;
    }
    my Int $run-timeout = ($req<timeout_ms> // DEFAULT-RUN-TIMEOUT-MS).Int;
    $run-timeout = DEFAULT-RUN-TIMEOUT-MS if $run-timeout <= 0;
    my Int $hello-timeout = ($req<hello_timeout_ms> // DEFAULT-HELLO-TIMEOUT-MS).Int;
    $hello-timeout = DEFAULT-HELLO-TIMEOUT-MS if $hello-timeout <= 0;
    my Bool $use-preload = (($req<preload> // True) ?? True !! False);
    my Str $out-spec = ($req<out> // '').Str;

    my Str $path = resolve-profile-path(:out($out-spec), :dir($profile-out-dir), :kind($kind), :pid($*PID));
    my $ppath = $path.IO;
    try { $ppath.parent.mkdir; CATCH { default { } } }
    try { $ppath.unlink if $ppath.e; CATCH { default { } } }

    my $plisten = try IO::Socket::INET.new(:listen, :localaddr<127.0.0.1>, :localport(0));
    unless $plisten.defined {
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('error'),
            :error('无法创建 profile worker 专用监听端口'), :reason('listener_failed'), :profile-file($path), :profile-kind($kind)));
        return;
    }
    my Str $pport = $plisten.localport.Str;
    my Str $ptoken = (^16).map({ (0..255).pick.fmt('%02x') }).join;
    my Str $preloads = $use-preload ?? $preload-csv !! '';

    my @argv = ($raku, '--profile=' ~ $path);
    @argv.push('--profile-kind=heap') if $kind eq 'heap';
    @argv.append(@preload-inc.map({ '-I' ~ $_ }).List);
    @argv.append($worker-file, $pport, $ptoken, $preloads);

    my $t0 = now;
    my Str $started-at = DateTime.now.Str;
    my $proc;
    my $start-prom;
    my Str $spawn-err = '';
    {
        my $p;
        try {
            temp %*ENV<PRECACHE_WORKER_PROFILE_FILE> = $path;
            temp %*ENV<PRECACHE_WORKER_PROFILE_KIND> = $kind;
            $p = Proc::Async.new(|@argv);
            $start-prom = $p.start;
            $proc = $p;
            CATCH { default { $spawn-err = .message.Str } }
        }
    }
    unless $proc.defined && $start-prom.defined {
        try { $proc.kill('KILL') } if $proc.defined;
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status('spawn_failed'),
            :error("无法启动 profiled worker: $spawn-err"), :reason('spawn_failed'),
            :profile-file($path), :profile-kind($kind), :terminated('none')));
        return;
    }

    # 等 worker 连上专用端口并发 worker-hello（带超时，失败不阻塞服务）
    my $hello-prom = Promise.new;
    my $acc-thread = Thread.start({
        my $c = try $plisten.accept;
        if $c.defined {
            my $rd0 = FrameReader.new(sock => $c);
            my $f = $rd0.next-frame;
            $hello-prom.keep(%( conn => $c, rd => $rd0, frame => $f ));
        }
        else {
            $hello-prom.keep(Nil);
        }
    });
    await Promise.anyof($hello-prom, Promise.in($hello-timeout / 1000));
    my $hello = ($hello-prom.status ~~ Kept) ?? $hello-prom.result !! Nil;
    my %hframe = %();
    my Bool $have-hello = False;
    if $hello.defined && ($hello<frame> // Nil).defined {
        %hframe = %($hello<frame>);
        $have-hello = ((%hframe<op> // '') eq 'worker-hello') && ((%hframe<token> // '') eq $ptoken);
    }
    unless $have-hello {
        my Str $st = $hello.defined ?? 'proto_error' !! 'spawn_timeout';
        try { $proc.kill('KILL'); CATCH { default { } } }
        $reply(profile-result(:op('profile-result'), :$id, :ok(False), :status($st),
            :error($st eq 'spawn_timeout' ?? "profiled worker 未在 {$hello-timeout}ms 内连上" !! 'profiled worker 握手失败'),
            :reason($st), :profile-file($path), :profile-kind($kind), :terminated('killed'),
            :window-started($started-at), :window-finished(DateTime.now.Str),
            :collect-ms(((now - $t0) * 1000).Int), :includes-preload($use-preload)));
        return;
    }

    my %w = %( sock => $hello<conn>, rd => $hello<rd>, pid => (%hframe<pid> // 0).Int );
    my Bool $is-preloaded = @(%hframe<preloaded> // ()).grep({ $_ ~~ /^ 'Precache' / }).elems > 0;

    my Int $runs-ok = 0;
    my Int $last-code = -1;
    my Str $last-out = '';
    my Str $last-err = '';
    my Str $fail-status = '';
    my Str $fail-error = '';
    for 1..$runs -> $i {
        my Bool $sent = False;
        try {
            %w<sock>.write(encode-frame(%( op => 'eval', id => $i, code => $code, timeout_ms => $run-timeout )));
            $sent = True;
            CATCH { default { } }
        }
        unless $sent {
            $fail-status = 'worker_died';
            $fail-error = '无法向 profiled worker 写入 eval 帧';
            last;
        }
        my $rp = Promise.new;
        Thread.start({
            my Str $o = '';
            my Str $e = '';
            my Int $cr = -1;
            my Bool $got = False;
            loop {
                my $f = %w<rd>.next-frame;
                last unless $f.defined;
                my Str $fop = ($f<op> // '').Str;
                if $fop eq 'chunk' {
                    if (($f<stream> // '') eq 'err') { $e ~= ($f<data> // '').Str }
                    else { $o ~= ($f<data> // '').Str }
                }
                elsif $fop eq 'done' {
                    $cr = ($f<exit_code> // 0).Int;
                    $got = True;
                    last;
                }
            }
            $rp.keep(%( got => $got, out => $o, err => $e, exit_code => $cr ));
        });
        await Promise.anyof($rp, Promise.in($run-timeout / 1000));
        if $rp.status ~~ Planned {
            $fail-status = 'timeout';
            $fail-error = "eval 超时（>{$run-timeout} ms），已中止 profiled worker";
            last;
        }
        my %rr = $rp.result;
        unless (%rr<got> // False) {
            $fail-status = 'worker_died';
            $fail-error = 'profiled worker 未回 done 帧';
            last;
        }
        $runs-ok++;
        $last-code = (%rr<exit_code> // -1).Int;
        $last-out = (%rr<out> // '').Str;
        $last-err = (%rr<err> // '').Str;
    }

    my Str $terminated = 'none';
    my Bool $file-ok = False;
    my Int $bytes = 0;
    my Str $digest = '';

    if $fail-status.chars {
        $terminated = 'killed';
        try { $proc.kill('KILL'); CATCH { default { } } }
        await Promise.anyof($start-prom, Promise.in(2));
        try { %w<sock>.close; CATCH { default { } } }
        $file-ok = $ppath.e && $ppath.s > 0;
        $bytes = $ppath.e ?? $ppath.s !! 0;
        $digest = $file-ok ?? file-digest($ppath) !! '';
    }
    else {
        my Bool $sent-sd = False;
        try {
            %w<sock>.write(encode-frame(%( op => 'shutdown', id => 1000000 )));
            $sent-sd = True;
            CATCH { default { } }
        }
        await Promise.anyof($start-prom, Promise.in(10));
        if $start-prom.status ~~ Planned {
            $terminated = 'killed';
            try { $proc.kill('KILL'); CATCH { default { } } }
            await Promise.anyof($start-prom, Promise.in(2));
        }
        else {
            $terminated = 'graceful';
        }
        try { %w<sock>.close; CATCH { default { } } }
        $file-ok = $ppath.e && $ppath.s > 0;
        $bytes = $ppath.e ?? $ppath.s !! 0;
        $digest = $file-ok ?? file-digest($ppath) !! '';
    }

    my Int $collect-ms = ((now - $t0) * 1000).Int;
    my Bool $ok = $fail-status.chars == 0 && $file-ok && $terminated eq 'graceful' && $runs-ok == $runs;
    my Str $status = $ok ?? 'ok' !! ($fail-status.chars ?? $fail-status !! ($file-ok ?? 'profile_lost' !! 'profile_lost'));
    my Str $error = $ok ?? '' !! ($fail-error.chars ?? $fail-error
        !! ($file-ok ?? 'profiled worker 非优雅退出，profile 可能不完整' !! '未生成 profile 文件（MoarVM --profile 需要优雅退出）'));

    my %res = profile-result(
        :op('profile-result'), :$id, :$ok, :$status, :$error,
        :profile-file($path), :profile-kind($kind), :profile-bytes($bytes), :profile-digest($digest),
        :runs($runs), :runs-ok($runs-ok), :worker-pid(%w<pid>), :collect-ms($collect-ms),
        :last-exit-code($last-code),
        :last-out-bytes($last-out.encode('utf8').elems),
        :last-err-bytes($last-err.encode('utf8').elems),
        :last-out(truncate-text($last-out)), :last-err(truncate-text($last-err)),
        :$terminated, :mode('daemon'),
        :window-started($started-at), :window-finished(DateTime.now.Str),
        :includes-worker-startup(True), :includes-preload($use-preload),
    );
    %res<worker_meta> = %( preloaded => @(%hframe<preloaded> // ()).List,
                            preload_failed => @(%hframe<preload_failed> // ()).List,
                            profile_enabled => ((%hframe<profile><enabled> // False) ?? True !! False),
                            running_preload_worker => $is-preloaded );
    $profile-collected++;
    $profile-last = %( at => DateTime.now.Str, ok => $ok, status => $status,
                       profile_file => $path, profile_bytes => $bytes, runs => $runs );
    $reply(%res);
}

sub serve-client($conn, FrameReader $rd --> Nil) {
    $conn.write(encode-frame(%( op => 'ack', proto => PROTO-VERSION )));
    loop {
        my $req = $rd.next-frame;
        return unless $req.defined;
        my $op = $req<op> // '';
        if $op eq 'ping' {
            $conn.write(encode-frame(%( op => 'pong', id => ($req<id> // 0) )));
            next;
        }
        if $op eq 'run-manifest' {
            handle-run-manifest($conn, $req);
            next;
        }
        if $op eq 'profile-exec' {
            handle-profile-exec($conn, $req);
            next;
        }
        if $op eq 'profile-collect' || $op eq 'worker-profile' {
            handle-profile-collect($conn, $req);
            next;
        }
        unless $op eq 'eval' | 'script' {
            send-done($conn, ($req<id> // 0), 2, "未知 op: $op");
            return;
        }
        my $id = $req<id> // 0;
        my $code = $req<code> // '';
        my $timeout = ($req<timeout_ms> // 30000).Int;
        $timeout = 30000 if $timeout <= 0;
        # script 请求（precache <file> args）：脚本顶层/MAIN 必然污染 worker
        # （MAIN 注册、exit 杀进程），一律强制 isolated（§7.1 保守优先）。
        my $mode = $op eq 'script'
            ?? 'isolated'
            !! resolve-mode(($req<isolation> // 'auto'), $code);

        my $t0 = now;   # timing：total_ms（设计 §8.4 可观测字段）
        my %w;
        if $mode eq 'isolated' {
            %w = safe-spawn();
        }
        else {
            # 蓝绿切换：pending 就绪 → 新 worker 接管、旧 worker 立刻杀、计数清零
            if $pending.defined {
                my $old = $shared;
                $shared = $pending;
                $pending = Nil;
                $served = 0;
                kill-worker($old) if $old.defined;
            }
            $shared = safe-spawn() unless $shared.defined;
            %w = $shared;
        }

        my $payload = $op eq 'script'
            ?? encode-frame(%( op => 'script', id => $id,
                               script => ($req<script> // ''),
                               script_args => ($req<script_args> // []),
                               timeout_ms => $timeout ))
            !! encode-frame(%( op => 'eval', id => $id, code => $code, timeout_ms => $timeout ));
        my Bool $sent = False;
        for 1..2 -> $attempt {
            my $okw = try { %w<sock>.write($payload); True } // False;
            if $okw { $sent = True; last }
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
            if $mode eq 'isolated' { %w = safe-spawn() }
            else { $shared = safe-spawn(); %w = $shared }
        }
        unless $sent {
            send-done($conn, $id, 70, 'worker 无法启动');
            $degraded-count++;
            Precache::Metrics::append(%( op => 'eval', mode => $mode, exit_code => 70,
                      total_ms => ((now - $t0) * 1000).Int, degraded => True ));
            return;
        }

        my $res = relay-to-client($conn, %w, $timeout);
        my $total-ms = ((now - $t0) * 1000).Int;
        my Int $exit-code = 0;

        if $res eq 'timeout' {
            send-done($conn, $id, 124, "超时（>{$timeout} ms），已杀 worker");
            $exit-code = 124; $degraded-count++;
            $shared = Nil unless $mode eq 'isolated';
        }
        elsif $res eq 'died' {
            send-done($conn, $id, 70, 'worker 意外退出');
            $exit-code = 70; $degraded-count++;
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
        }
        elsif $res eq 'done' {
            # done 帧里带真实 exit_code（relay 已转发给客户端）；
            # worker 的 done 只有 exit_code / err，取不到就在 relay 里读不到——
            # 这里不重新读帧，只记「完成了」，exit_code 从帧流无法回取时记 0。
            $exit-code = 0;
        }

        Precache::Metrics::append(%( op => 'eval', mode => $mode, exit_code => $exit-code,
                  total_ms => $total-ms,
                  degraded => ($exit-code != 0) ));

        if $mode eq 'isolated' || $mode eq 'recycled' {
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
        }
        $served = 0 if $mode eq 'recycled';

        # --- M3 蓝绿触发 ---
        if $mode eq 'shared' && $res eq 'done' {
            $served++;
            my Bool $need = $served >= $max-req;
            if !$need && $rss-every > 0 && $served % $rss-every == 0
               && $shared.defined && ($shared<pid> // 0) > 0 {
                $need = True if rss-mb($shared<pid>) > $max-rss;
            }
            start-rotation() if $need;
        }
    }
}

sub handle-status($conn, FrameReader $rd --> Nil) {
    my $up = time - $started-at;
    my %sum = Precache::Metrics::summarize();
    my %warm-status = try { Precache::Warm::warm-status(:state-file($warm-state-file)) } // %();
    my %info = %(
        op            => 'status',
        proto         => PROTO-VERSION,
        pid           => $*PID,
        uptime_s      => $up,
        raku_version  => $*RAKU.compiler.version.Str,
        worker        => ($shared.defined
                           ?? %( pid => ($shared<pid> // 0), tier => 'shared' )
                           !! Nil),
        pending       => $pending.defined ?? True !! False,
        served        => $served,
        degraded      => $degraded-count,
        metrics_count => %sum<eval_count>,
        avg_ms        => %sum<avg_ms>,
        p95_ms        => %sum<p95_ms>,
        preload       => %( count    => @(%preload<modules> // ()).elems,
                            source   => (%preload<source> // 'none'),
                            fallback => (%preload<fallback> // False) ?? True !! False,
                            reason   => (%preload<reason> // '').Str ),
        bundles       => [%bundles.values],
        manifest_workers => %manifest-workers.elems,
        profile_workers => %profile-workers.elems,
        worker_profile => %(
            enabled     => $profile-out-dir.chars > 0 ?? True !! False,
            out_dir     => $profile-out-dir,
            collected   => $profile-collected,
            last        => $profile-last // Nil,
            schema      => PROFILE-SCHEMA,
        ),
        warm          => %(
            enabled    => ($warm-root.chars && $warm-interval > 0) ?? True !! False,
            root       => $warm-root,
            interval_s => $warm-interval,
            running    => $warm-running,
            state_file => $warm-state-file,
            status     => %warm-status,
            last       => $warm-last // Nil,
            refresh_count   => $warm-refresh-count,
            last_refresh_at => $warm-refresh-last,
        ),
    );
    try $conn.write(encode-frame(%info));
    try $conn.close;
}

#| recycle op（§8.2）：手动杀掉 shared worker，下一个请求重拉（省内存/救状态污染）。
sub handle-recycle($conn --> Nil) {
    my $old;
    $state-lock.protect: {
        $old = $shared;
        $shared = Nil;
    };
    kill-worker($old) if $old.defined;
    Precache::Metrics::append(%( op => 'recycle', degraded => False ));
    try $conn.write(encode-frame(%( op => 'recycled', pid => ($old<pid> // 0) )));
    try $conn.close;
}

#| 空闲自动快照（§7.5 T3/T4 简化版）：给 $cwd（daemon 启动目录）的 .precomp 打快照。
my $auto-snap-thread-done = False;
sub auto-snapshot-once(--> Nil) {
    return if $auto-snap-thread-done;
    $auto-snap-thread-done = True;
    my $dir = $*CWD.absolute.IO;
    return unless "$dir/lib/.precomp".IO.d || "$dir/.precomp".IO.d;
    my $id = Precache::Snapshot::snapshot-id($dir);
    my $dest = Precache::Paths::snapshots-dir.add($id);
    return if $dest.d;   # 已有 → 不重复
    try {
        my %m = Precache::Snapshot::create-snapshot($dir, :source<auto-idle>);
        say "precache-daemon: 空闲自动快照 {$id}（{%m<file_count>} files）";
        CATCH { default { Nil } }
    }
}

# --- 主循环（supervision + Channel，空闲自杀 / 反压） -----------------------------

# accept 线程把连接推进 Channel；主线程消费。空闲期（Channel 空）触发自杀/自动快照。
my $conn-chan = Channel.new;

my $supervisor = Thread.start({
    loop {
        my $conn = try $server.accept;
        last unless $conn.defined;
        $conn-chan.send($conn);
    }
    $conn-chan.close;   # accept 结束（daemon 退出）→ 关渠道让消费者收尾
});

my Bool $idle-snapshot-done = False;

loop {
    my Int $wait = $idle-exit-s > 0 ?? $idle-exit-s !! 30;
    my $conn = $conn-chan.poll;
    if $conn.defined {
        $last-request-at = time;
        $idle-snapshot-done = False;
        my $rd = FrameReader.new(sock => $conn);
        my $first = $rd.next-frame;
        unless $first.defined { try $conn.close; next }
        my $op = $first<op> // '';
        if $op eq 'hello' {
            if ($first<token> // '') ne $token { try $conn.close; next }
            # 反压（§7.3）：在途连接超限 → 快速拒绝，客户端降级直跑
            if $in-flight >= $backlog-max {
                $degraded-count++;
                Precache::Metrics::append(%( op => 'backpressure',
                    degraded => True, reason => 'backlog_full' ));
                try $conn.write(encode-frame(%( op => 'busy', retry_ms => 100 )));
                try $conn.close;
                next;
            }
            $in-flight++;
            serve-client($conn, $rd);
            $in-flight--;
            next;
        }
        if $op eq 'status' {
            handle-status($conn, $rd);
            next;
        }
        if $op eq 'recycle' {
            handle-recycle($conn);
            next;
        }
        # 其它（含旧式 worker-hello）：worker 只走 $wserver，这里一律关
        try $conn.close;
        next;
    }

    # --- Channel 空：空闲处理 ---
    if $idle-exit-s > 0 && (time - $last-request-at) >= $idle-exit-s {
        say "precache-daemon: 空闲 {$idle-exit-s}s，自杀退出（pid $*PID）";
        $*OUT.flush;
        # 不 close listener（close 在有线程阻塞 accept 时会挂死，实测）；
        # supervisor 线程留给 exit 硬退带走。
        # 先杀 worker 再 exit（exit 0 是硬退出，不跑 END 之后的代码；
        # worker 挂着会成为孤儿进程）
        $state-lock.protect: {
            kill-worker($shared) if $shared.defined;
            kill-worker($pending) if $pending.defined;
            kill-worker($_) for %manifest-workers.values;
            kill-worker($_) for %profile-workers.values;
            $shared = Nil; $pending = Nil; %manifest-workers = (); %profile-workers = ();
        };
        try runtime-file.unlink if runtime-file.e;
        # 直接 exit：阻塞在 accept 上的 supervisor 线程不挡进程退出（exit 是硬退出）
        exit 0;
    }
    # 空闲 60s 后触发一次自动快照（只空闲期做一次；开关开才有）
    if $auto-snapshot && !$idle-snapshot-done && (time - $last-request-at) >= 60 {
        $idle-snapshot-done = True;
        auto-snapshot-once();
    }
    # P3 预热：PRECACHE_WARM_ROOT 非空时周期文件轮询；仅 mtime/size 指纹变化才后台触发
    # precache-warm --once（去抖由 run-warm 的 hash 计划兜底；同一时刻仅一个任务，不阻塞主循环）
    if $warm-root.chars && $warm-interval > 0 && !$warm-running
       && (time - $last-warm-at) >= $warm-interval {
        $last-warm-at = time;
        my $cur-stamp = try { Precache::Warm::source-stamp(:root($warm-root)) };
        my Bool $need-run = True;
        my Bool $force-all = False;
        if $cur-stamp.defined && $warm-last-stamp.defined {
            my %sd = try { Precache::Warm::source-diff($warm-last-stamp, $cur-stamp) } // %( changed => True );
            $need-run = %sd<changed> ?? True !! False;
            $force-all = @(%sd<event_reasons> // ()).grep({ $_ eq 'runtime_version_changed' }).elems > 0;
        }
        if $need-run {
            $warm-last-stamp = $cur-stamp if $cur-stamp.defined;
            $warm-running = True;
            my Str $wroot = $warm-root;
            my Str $wstate = $warm-state-file;
            my Str $wscript = $warm-script;
            my Str $raku-bin = $raku;
            my Bool $force = $force-all;
            start {
                my %res;
                try {
                    my @cmd = ($raku-bin, $wscript, "--root=$wroot", '--once',
                        "--state-file=$wstate", '--json');
                    @cmd.push('--force-all') if $force;
                    my Str $warm-par = (%*ENV<PRECACHE_WARM_PARALLEL> // '').trim;
                    @cmd.push("--parallel=$warm-par") if $warm-par ~~ /^\d+$/ && $warm-par > 0;
                    my Str $warm-pri = (%*ENV<PRECACHE_WARM_PRIORITY> // '').trim;
                    @cmd.push("--priority=$warm-pri") if $warm-pri.chars;
                    my $proc = run @cmd.flat.List, :out, :err;
                    my Str $out-str = $proc.out.slurp(:close);
                    my Str $err-str = $proc.err.slurp(:close);
                    my $j = try { from-json($out-str) };
                    %res = ($j.defined && $j ~~ Hash)
                        ?? $j.Hash
                        !! %( ok => False,
                              error => $err-str.subst(/\s+/, ' ', :g).substr(0, 200),
                              exitcode => $proc.exitcode );
                    %res<exitcode> = $proc.exitcode unless (%res<exitcode>:exists);
                }
                CATCH {
                    default { %res = %( ok => False, exitcode => -1, error => .message.Str ) }
                }
                $warm-last = %res;
                # worker 联动：预热有产出（done>0）且存在/需要 worker 时，触发蓝绿轮换，
                # 让下一次请求切到重新加载新 precomp 的 worker；失败时清空 stamp 便于下轮重试。
                if !(%res<ok> // False) {
                    $warm-last-stamp = Nil;
                }
                elsif ((%res<done> // 0).Int > 0)
                      && ($shared.defined || $pending.defined || @(%preload<modules> // ()).elems > 0) {
                    $warm-refresh-count++;
                    $warm-refresh-last = DateTime.now.Str;
                    start-rotation();
                }
                $warm-running = False;
            }
        }
    }
    # 0.8.1：主循环空转从 sleep 1 改为 sleep 0.05 —— 旧值让每个新请求平均多等
    # ~0.5-1s（accept 线程把连接送进 Channel，主线程还在睡），warm 端到端被拖到
    # ~1.0s；50ms 粒度既能让热请求贴近 0 等待，又几乎不占 CPU（idle/自动快照检查
    # 仍每轮都做）。
    sleep 0.05;
}

# 收尾：杀 worker（自杀 / accept 线程终结路径都会走到）
$state-lock.protect: {
    kill-worker($shared) if $shared.defined;
    kill-worker($pending) if $pending.defined;
    kill-worker($_) for %manifest-workers.values;
    kill-worker($_) for %profile-workers.values;
    $shared = Nil; $pending = Nil; %manifest-workers = (); %profile-workers = ();
};
try runtime-file.unlink if runtime-file.e;
say "precache-daemon exited pid=$*PID";
