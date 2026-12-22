#!/usr/bin/env raku
# precache-worker —— 真正干活的常驻 Rakudo 进程（设计文档 §6.3）。
#
# 用法（由 daemon 拉起）：precache-worker.raku <daemon端口> <token> [<预加载清单CSV>]
# 连接 daemon → 发 worker-hello → 循环读请求帧 → 求值/执行 → chunk/done 帧回传。
# 预加载（M6，设计 §11）：第三个参数是逗号分隔模块名，worker 起来先 require 一遍
# （daemon 已按 -I 带上项目 lib）；失败不致命，计数随 worker-hello 回传。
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
my $preload-csv = @*ARGS[2] // '';
my @child-inc = @*ARGS[3..*].map(*.Str).grep(*.chars).List;

# M6 预加载：按 daemon 传来的清单 require；失败不致命（G5），随 worker-hello 回传。
my @preloaded;
my @preload-failed;
for $preload-csv.split(',').map(*.trim).grep(*.chars) -> $m {
    my $ok = True;
    {
        require ::($m);
        CATCH { default { $ok = False } }
    }
    $ok ?? @preloaded.push($m) !! @preload-failed.push($m);
}

#| 输出捕获器：替身 $*OUT / $*ERR（say/print/put 都进缓冲）。
class Capture {
    has Str $!text = '';

    method text(--> Str:D) { $!text }
    method print(*@a) { $!text ~= @a.join; True }
    method put(*@a)   { $!text ~= (@a.join(' ') ~ "\n"); True }
    method say(*@a)   { $!text ~= (@a.join(' ') ~ "\n"); True }
    method flush(--> Bool:D) { True }
}

#| script 请求：spawn 子进程 `raku [-I<child-inc>…] <script> <args…>`，原样回传
#| stdout/stderr/exit；cwd / stdin（run-manifest 客户端管道输入）按请求透传。
sub run-script($sock, Int $id, Str:D $path, @args, Str :$cwd = '', Str :$stdin = '' --> Int) {
    my @inc-flags = @child-inc.map({ '-I' ~ $_ }).List;
    my @cmd = ($*EXECUTABLE.Str, |@inc-flags, $path, |@args>>.Str.List);
    my $o = ''; my $e = ''; my $code = 0;
    if $stdin.chars {
        my $old-cwd = $*CWD;
        my Bool $changed = False;
        if $cwd.chars && $cwd.IO.d { try { chdir($cwd); $changed = True } }
        my $p = Proc::Async.new(:w, |@cmd);
        my @ob; my @eb;
        $p.stdout.tap(-> $c { @ob.push($c) });
        $p.stderr.tap(-> $c { @eb.push($c) });
        my $pstart = $p.start;
        $p.print($stdin);
        $p.close-stdin;
        my $res = try { await $pstart };
        $code = ($res.defined && $res ~~ Proc) ?? $res.exitcode !! -1;
        $o = @ob.join; $e = @eb.join;
        try { chdir($old-cwd.Str) } if $changed;
    }
    else {
        my %opts = (:out, :err);
        %opts<cwd> = $cwd if $cwd.chars && $cwd.IO.d;
        my $p = run(|@cmd, |%opts);
        $o = $p.out.slurp;
        $e = $p.err.slurp;
        $code = $p.exitcode;
    }
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'out', data => $o ))) if $o.chars;
    $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'err', data => $e ))) if $e.chars;
    $sock.write(encode-frame(%( op => 'done', id => $id, exit_code => $code, err => '' )));
    $code;
}

my Str $profile-file = (%*ENV<PRECACHE_WORKER_PROFILE_FILE> // '').Str;
my Str $profile-kind = (%*ENV<PRECACHE_WORKER_PROFILE_KIND> // '').Str;

my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($port));
$sock.write(encode-frame(%(
    op => 'worker-hello', token => $token, proto => PROTO-VERSION, pid => $*PID,
    preloaded => @preloaded.List, preload_failed => @preload-failed.List,
    profile => %( enabled => $profile-file.chars > 0, file => $profile-file, kind => $profile-kind ),
)));
my $rd = FrameReader.new(sock => $sock);
my Int $req-id = 0;

loop {
    my $req = $rd.next-frame;
    last unless $req.defined;
    my $op = $req<op> // '';
    if $op eq 'shutdown' {
        # 受控优雅退出（0.23.0）：回 shutdown-ack 后正常结束进程，让 MoarVM --profile 落盘。
        $sock.write(encode-frame(%( op => 'shutdown-ack', id => ($req<id> // 0), pid => $*PID )));
        last;
    }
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
        run-script($sock, $req-id, $path, @args,
                   :cwd(($req<cwd> // '').Str), :stdin(($req<stdin> // '').Str));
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
