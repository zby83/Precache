#!/usr/bin/env raku
# precache-daemon —— 调度与生命周期（设计文档 §6.2，M1 版）。
#
# 职责：单实例 / 绑 127.0.0.1:0 写 runtime.json / 接受连接 / 起一个 worker
# 子进程（worker 回连 daemon）/ 串行转发 eval 请求。
# 约束：daemon 不加载用户模块、不执行用户代码。
# 未做（M2+）：超时强杀、空闲自杀、请求队列反压、蓝绿轮换、健康心跳。

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Proto;
use Precache::Paths;
use JSON::Fast;

my $worker-file = $?FILE.IO.parent.add('precache-worker.raku').absolute;
my $raku = $*EXECUTABLE.Str;

# --- 单实例：runtime.json 的端口连得上 = 已有 daemon 在跑（§6.2 双重校验的简化版）--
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
    pid         => $*PID,
    port        => $port,
    token       => $token,
    proto       => PROTO-VERSION,
    started_at  => DateTime.now.Str,
    raku_version => $*RAKU.compiler.version.Str,
)), :enc('utf8'));

END {
    try { runtime-file.unlink if runtime-file.e && runtime-file.slurp.contains($*PID.Str) }
}

say "precache-daemon listening 127.0.0.1:$port pid=$*PID";

# --- worker 管理 ---------------------------------------------------------------
my $worker;          # %( sock, rd ) 就绪的 worker 连接；Nil = 没有

sub spawn-worker(--> Nil) {
    my $proc = Proc::Async.new($raku, $worker-file, $port.Str, $token);
    try $proc.start;
    loop {
        my $conn = $server.accept;
        my $rd = FrameReader.new(sock => $conn);
        my $f = $rd.next-frame;
        if $f.defined && ($f<op> // '') eq 'worker-hello'
           && ($f<token> // '') eq $token {
            $worker = %( sock => $conn, rd => $rd, proc => $proc );
            last;
        }
        try $conn.close;
    }
}

sub send-done($conn, Int $id, Int $code, Str $err --> Nil) {
    try $conn.write(encode-frame(%( op => 'done', id => $id, exit_code => $code, err => $err )));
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
        my $payload = encode-frame(%(
            op => 'eval', id => $id, code => ($req<code> // ''),
            timeout_ms => ($req<timeout_ms> // 30000),
        ));
        my Bool $sent = False;
        for 1..2 -> $attempt {
            spawn-worker() unless $worker.defined;
            my $okw = try { $worker<sock>.write($payload); True } // False;
            if $okw { $sent = True; last }
            $worker = Nil;       # 写失败 = worker 死了，重拉一个再试
        }
        unless $sent {
            send-done($conn, $id, 70, 'worker 无法启动');
            return;
        }
        loop {
            my $f = $worker<rd>.next-frame;
            unless $f.defined {
                $worker = Nil;
                send-done($conn, $id, 70, 'worker 意外退出');
                return;
            }
            $conn.write(encode-frame($f));
            last if ($f<op> // '') eq 'done';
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
        if ($first<token> // '') eq $token {
            $worker = %( sock => $conn, rd => $rd );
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
