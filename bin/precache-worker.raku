#!/usr/bin/env raku
# precache-worker —— 真正干活的常驻 Rakudo 进程（设计文档 §6.3，M1 版）。
#
# 用法（由 daemon 拉起）：precache-worker.raku <daemon端口> <token>
# 连接 daemon → 发 worker-hello → 循环读 eval 帧 → 求值 → chunk/done 帧回传。
#
# M1 语义：通用 `raku -e '<code>'` 等价（走 EVAL；捕获 $*OUT/$*ERR）。
# 未做（M2+）：隔离分级调度（本版一律 shared）、超时强杀、Cell 层、Rakuish 用例。

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Proto;
use JSON::Fast;

my $port  = @*ARGS[0].Int;
my $token = @*ARGS[1] // '';

#| 输出捕获器：替身 $*OUT / $*ERR（say/print/put 都进缓冲）。
class Capture {
    has Str $!text = '';

    method text(--> Str:D) { $!text }
    method print(*@a) { $!text ~= @a.join; True }
    method put(*@a)   { $!text ~= (@a.join(' ') ~ "\n"); True }
    method say(*@a)   { $!text ~= (@a.join(' ') ~ "\n"); True }
    method flush(--> Bool:D) { True }
}

my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($port));
$sock.write(encode-frame(%(
    op => 'worker-hello', token => $token, proto => PROTO-VERSION, pid => $*PID,
)));
my $rd = FrameReader.new(sock => $sock);

loop {
    my $req = $rd.next-frame;
    last unless $req.defined;
    my $op = $req<op> // '';
    if $op eq 'ping' {
        $sock.write(encode-frame(%( op => 'pong', id => ($req<id> // 0) )));
        next;
    }
    next unless $op eq 'eval';
    my $id   = $req<id> // 0;
    my $code = $req<code> // '';
    my $out = Capture.new;
    my $err = Capture.new;
    my $ok = True;
    my $emsg = '';
    {
        my $*OUT = $out;
        my $*ERR = $err;
        try {
            EVAL $code;
            CATCH { default { $ok = False; $emsg = .message } }
        }
    }
    my $o = $out.text;
    my $e = $err.text;
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'out', data => $o ))) if $o.chars;
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'err', data => $e ))) if $e.chars;
    $sock.write(encode-frame(%(
        op => 'done', id => $id, exit_code => ($ok ?? 0 !! 1), err => ($ok ?? '' !! $emsg),
    )));
}
