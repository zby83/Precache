#!/usr/bin/env raku
# precache-daemon —— 调度与生命周期（设计文档 §6.2；v0.3.0 / M2 版）。
#
# M2 相对 M1 的变化：
#   · 隔离分级接入：resolve-mode(auto→classify) → shared / recycled / isolated。
#     - shared   ：长期 worker 复用
#     - recycled ：长期 worker 处理完强制轮换（杀 worker，下次请求重拉）
#     - isolated ：一次性 worker，用完即弃
#   · 超时强杀：每个请求按 timeout_ms 计时；超时 → 杀 worker → 客户端收 exit 124。
#   · worker 死了（died）→ exit 70；写失败自动重拉一次。
# 约束：daemon 不加载用户模块、不执行用户代码。
# 未做（M3+）：空闲自杀、队列反压、蓝绿双 worker、请求 timing 字段、status/recycle op。

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Proto;
use Precache::Paths;
use Precache::Isolation;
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

# --- worker 管理 ---------------------------------------------------------------
my $shared;   # 长期 worker（shared / recycled 用）：%( sock, rd, proc )；Nil = 没有

sub spawn-worker(--> Hash) {
    my $proc = Proc::Async.new($raku, $worker-file, $port.Str, $token);
    try $proc.start;
    loop {
        my $conn = $server.accept;
        my $rd = FrameReader.new(sock => $conn);
        my $f = $rd.next-frame;
        if $f.defined && ($f<op> // '') eq 'worker-hello'
           && ($f<token> // '') eq $token {
            return %( sock => $conn, rd => $rd, proc => $proc );
        }
        try $conn.close;
    }
}

sub kill-worker(%w --> Nil) {
    try { %w<proc>.kill if (%w<proc> // Nil).defined }
    try { %w<sock>.close if (%w<sock> // Nil).defined }
}

sub send-done($conn, Int $id, Int $code, Str $err --> Nil) {
    try $conn.write(encode-frame(%( op => 'done', id => $id, exit_code => $code, err => $err )));
}

#| 把 worker 的帧转给客户端，直到 done 或超时/死亡。
#| 返回 'done' | 'timeout' | 'died'。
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
        # 超时：标记弃用，杀 worker（关 socket 让读线程解阻塞）
        $abandoned = True;
        kill-worker(%w);
        sleep 0.05;
        return 'timeout';
    }
    $result.result;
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

        my %w;
        if $mode eq 'isolated' {
            %w = spawn-worker();                 # 一次性 worker
        }
        else {
            $shared = spawn-worker() unless $shared.defined;
            %w = $shared;
        }

        my $payload = encode-frame(%( op => 'eval', id => $id, code => $code, timeout_ms => $timeout ));
        my Bool $sent = False;
        for 1..2 -> $attempt {
            my $okw = try { %w<sock>.write($payload); True } // False;
            if $okw { $sent = True; last }
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
            if $mode eq 'isolated' { %w = spawn-worker() }
            else { $shared = spawn-worker(); %w = $shared }
        }
        unless $sent {
            send-done($conn, $id, 70, 'worker 无法启动');
            return;
        }

        my $res = relay-to-client($conn, %w, $timeout);

        if $res eq 'timeout' {
            send-done($conn, $id, 124, "超时（>{$timeout} ms），已杀 worker");
            $shared = Nil unless $mode eq 'isolated';
        }
        elsif $res eq 'died' {
            send-done($conn, $id, 70, 'worker 意外退出');
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
        }

        # isolated 用完即弃；recycled 处理完强制轮换（下次请求重拉）
        if $mode eq 'isolated' || $mode eq 'recycled' {
            kill-worker(%w);
            $shared = Nil unless $mode eq 'isolated';
        }
    }
}

# --- 主循环 --------------------------------------------------------------------
loop {
    my $conn = $server.accept;
    my $rd = FrameReader.new(sock => $conn);
    my $first = $rd.next-frame;
    unless $first.defined { try $conn.close; next }
    my $op = $first<op> // '';
    if $op eq 'worker-hello' {
        # 非请求式的 worker 连接（重连/遗留）：没有就留着当共享 worker
        if ($first<token> // '') eq $token && !$shared.defined {
            $shared = %( sock => $conn, rd => $rd );
        }
        else { try $conn.close }
        next;
    }
    if $op eq 'hello' {
        if ($first<token> // '') ne $token { try $conn.close; next }
        serve-client($conn, $rd);
        next;
    }
    try $conn.close;
}
