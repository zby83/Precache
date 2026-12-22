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
use JSON::Fast;

my $worker-file = $?FILE.IO.parent.add('precache-worker.raku').absolute;
my $raku = $*EXECUTABLE.Str;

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
