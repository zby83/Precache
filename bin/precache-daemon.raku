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

# --- 轮换阈值 -----------------------------------------------------------------
my Int $max-req = (%*ENV<PRECACHE_MAX_REQUESTS> // '2000').Int;
$max-req = 2000 if $max-req <= 0;
my Int $max-rss = (%*ENV<PRECACHE_MAX_RSS_MB> // '500').Int;
my Int $rss-every = (%*ENV<PRECACHE_RSS_EVERY> // '25').Int;

my Lock $spawn-lock .= new;
my Lock $state-lock .= new;

my $shared;          # 长期 worker：%( sock, rd, proc, pid )
my $pending;         # 蓝绿：已就绪待接管的新 worker
my Bool $rotating = False;
my Int $served = 0;
my Int $degraded-count = 0;   # daemon 侧降级/异常请求数（status op 报告用）
my Int $started-at = time;    # uptime 计算

sub spawn-worker(--> Hash) {
    my $proc = Proc::Async.new($raku, $worker-file, $wport.Str, $token);
    try $proc.start;
    loop {
        my $conn = $wserver.accept;
        my $rd = FrameReader.new(sock => $conn);
        my $f = $rd.next-frame;
        if $f.defined && ($f<op> // '') eq 'worker-hello'
           && ($f<token> // '') eq $token {
            return %( sock => $conn, rd => $rd, proc => $proc,
                     pid => ($f<pid> // 0).Int );
        }
        try $conn.close;
    }
}

sub safe-spawn(--> Hash) { $spawn-lock.protect({ spawn-worker() }) }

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
            last if ($f<op> // '') eq 'done';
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
        unless $op eq 'eval' {
            send-done($conn, ($req<id> // 0), 2, "未知 op: $op");
            return;
        }
        my $id = $req<id> // 0;
        my $code = $req<code> // '';
        my $timeout = ($req<timeout_ms> // 30000).Int;
        $timeout = 30000 if $timeout <= 0;
        my $mode = resolve-mode(($req<isolation> // 'auto'), $code);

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

        my $payload = encode-frame(%( op => 'eval', id => $id, code => $code, timeout_ms => $timeout ));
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
    );
    try $conn.write(encode-frame(%info));
    try $conn.close;
}

# --- 主循环 --------------------------------------------------------------------
loop {
    my $conn = $server.accept;
    my $rd = FrameReader.new(sock => $conn);
    my $first = $rd.next-frame;
    unless $first.defined { try $conn.close; next }
    my $op = $first<op> // '';
    if $op eq 'hello' {
        if ($first<token> // '') ne $token { try $conn.close; next }
        serve-client($conn, $rd);
        next;
    }
    if $op eq 'status' {
        handle-status($conn, $rd);
        next;
    }
    # 其它（含旧式 worker-hello）：worker 只走 $wserver，这里一律关
    try $conn.close;
}
