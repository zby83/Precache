#!/usr/bin/env raku
# precache-worker —— 真正干活的常驻 Rakudo 进程（设计文档 §6.3）。
#
# 用法（由 daemon 拉起）：precache-worker.raku <daemon端口> <token>
# 连接 daemon → 发 worker-hello → 循环读请求帧 → 求值/执行 → chunk/done 帧回传。
#
# 两种请求：
#   eval    { op: eval, code }                    → EVAL 求值（表达式/片段，捕获输出）
#   script  { op: script, script, script_args }   → 子进程跑 `raku <script> args`
#             （2026-12-16 实测：worker 进程内 EVALFILE/require 跑带 MAIN 的脚本，
#             脚本里的 exit 会直接杀掉 worker 进程本身——不被 CATCH 挡，
#             MAIN 也可能不被触发。子进程 spawn 是唯一与直跑逐字节一致的路径。）
#
# 语义纪律：与直跑 `raku <script> args` 一致（G5/A6）。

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

#| script 请求：spawn 子进程 `raku <script> <args…>`，原样回传 stdout/stderr/exit。
#| stdin 透传不做（worker 协议帧里没有 stdin 流；直跑带 stdin 的用法走降级）。
sub run-script($sock, Int $id, Str:D $path, @args --> Int) {
    my $p = run($*EXECUTABLE, $path, @args>>.Str.List, :out, :err);
    my $o = $p.out.slurp;
    my $e = $p.err.slurp;
    my $code = $p.exitcode;
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'out', data => $o ))) if $o.chars;
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'err', data => $e ))) if $e.chars;
    $sock.write(encode-frame(%( op => 'done', id => $id, exit_code => $code, err => '' )));
    $code;
}

my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($port));
$sock.write(encode-frame(%(
    op => 'worker-hello', token => $token, proto => PROTO-VERSION, pid => $*PID,
)));
my $rd = FrameReader.new(sock => $sock);
my Int $req-id = 0;

loop {
    my $req = $rd.next-frame;
    last unless $req.defined;
    my $op = $req<op> // '';
    if $op eq 'ping' {
        $sock.write(encode-frame(%( op => 'pong', id => ($req<id> // 0) )));
        next;
    }
    if $op eq 'script' {
        $req-id = $req<id> // 0;
        my $path = $req<script> // '';
        my @args = ($req<script_args> // []).List;
        unless $path.chars && $path.IO.e {
            $sock.write(encode-frame(%(
                op => 'done', id => $req-id, exit_code => 2,
                err => "script 不存在: $path",
            )));
            next;
        }
        run-script($sock, $req-id, $path, @args);
        next;
    }
    next unless $op eq 'eval';
    $req-id = $req<id> // 0;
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
    $sock.write(encode-frame(%( op => 'chunk', id => $req-id, stream => 'out', data => $o ))) if $o.chars;
    $sock.write(encode-frame(%( op => 'chunk', id => $req-id, stream => 'err', data => $e ))) if $e.chars;
    $sock.write(encode-frame(%(
        op => 'done', id => $req-id, exit_code => ($ok ?? 0 !! 1), err => ($ok ?? '' !! $emsg),
    )));
}
