unit module Precache::Shim;

# precache 前置 shim 的实现（设计文档 §6.1）。bin/precache 只有几行：
# 这样 bin 脚本每次编译的成本压到最低，逻辑都在可预编译的模块里（lib/.precomp）。
#
# 请求形态（M1 后扩展）：
#   precache -e '<code>'            eval 请求（worker EVAL 求值）
#   precache <script> [args...]     script 请求（worker 当脚本文件执行，捕获 exit）
# 其余（-I / -M 等编译器开关）仍透明降级。
#
# G5 硬约束：任何失败 → run($*EXECUTABLE, |@args) 原样直跑。

use Precache::Proto;
use Precache::Paths;
use Precache::Metrics;
use JSON::Fast;

sub degrade(@args, Str $reason --> Nil) {
    Precache::Metrics::append(%( op => 'degrade', reason => $reason, degraded => True ));
    my $p = run($*EXECUTABLE, |@args);
    exit $p.exitcode;
}

#| daemon 没起时的自动拉起（PRECACHE_AUTOSTART=1 才开；默认关——
#| 无控制台父进程起 raku.exe 会闪黑窗，弹窗坑未修前不敢默认）。
#| 返回 True = 已发起拉起（调用方 sleep 后重试连接一次）。
sub autostart-daemon(--> Bool:D) {
    return False unless (%*ENV<PRECACHE_AUTOSTART> // '') eq '1';
    my $root = $?FILE.IO.parent.parent.parent;   # lib/Precache → 仓库根
    my $daemon = $root.add('bin').add('precache-daemon.raku');
    return False unless $daemon.e;
    # 脱手启动：Proc::Async 起完不 await（daemon 常驻不退出，await 会挂死）
    my $proc = Proc::Async.new($*EXECUTABLE.Str, $daemon.Str);
    try $proc.start;
    return $proc.started ?? True !! False;
}

sub try-serve(Str:D $op, Str:D $code, @script-args --> Int) {
    my $rt = runtime-file;
    return -1 unless $rt.e;
    my $info = try from-json($rt.slurp);
    return -1 unless $info.defined && $info ~~ Associative
                   && ($info<port> // Nil).defined;
    my $sock = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return -1 unless $sock.defined;
    LEAVE { try $sock.close }
    my $rd = FrameReader.new(sock => $sock);
    $sock.write(encode-frame(%(
        op => 'hello', token => ($info<token> // ''), proto => PROTO-VERSION,
    )));
    my $ack = $rd.next-frame;
    return -1 unless $ack.defined && ($ack<op> // '') eq 'ack';
    my $timeout = (%*ENV<PRECACHE_TIMEOUT_MS> // '30000').Int;
    $timeout = 30000 if $timeout <= 0;
    my %req = %(
        op => $op, id => 1,
        isolation => 'auto', cwd => $*CWD.Str, timeout_ms => $timeout,
    );
    if $op eq 'eval' {
        %req<code> = $code;
    }
    else {   # script
        %req<script> = $code;                       # 绝对路径
        %req<script_args> = [@script-args>>.Str];   # 传给脚本的 argv
    }
    $sock.write(encode-frame(%req));
    my $code-out = -1;
    loop {
        my $f = $rd.next-frame;
        last unless $f.defined;
        my $op-f = $f<op> // '';
        if $op-f eq 'chunk' {
            my $data = $f<data> // '';
            if ($f<stream> // 'out') eq 'err' { $*ERR.print($data) }
            else { $*OUT.print($data) }
            next;
        }
        if $op-f eq 'busy' {
            # daemon 反压拒绝 → 降级直跑（快速失败路径）
            return -1;
        }
        if $op-f eq 'done' {
            my $e = $f<err> // '';
            if $e.chars {
                $*ERR.print($e);
                $*ERR.print("\n") unless $e.ends-with("\n");
            }
            $code-out = ($f<exit_code> // 1).Int;
            last;
        }
    }
    $code-out;
}

#| shim 主入口：返回进程退出码（或内部 degrade 直接 exit）。
our sub shim-main(@args --> Int:D) is export {
    if (%*ENV<PRECACHE_DISABLE> // '') ne '' {
        degrade(@args, 'disabled_by_env');
    }

    # 请求形态判定：
    #   -e '<code>'            → eval
    #   <script> [args...]     → script（必须是存在的 .raku/.rakumod 等文件）
    #   其它（-I / -M / 编译器开关开头）→ unsupported_form 降级
    my Str $req-op;
    my Str $req-code;
    my @script-args;
    if @args.elems >= 2 && @args[0] eq '-e' {
        $req-op = 'eval';
        $req-code = @args[1].Str;
    }
    elsif @args.elems >= 1 && !@args[0].starts-with('-') {
        my $script = @args[0].IO;
        my $abs = $script.e ?? $script.absolute !! "$*CWD/{@args[0]}".IO.absolute;
        if $abs.IO.e && $abs.IO.f && $abs.IO.extension (elem) any(<raku rakumod pm6 p6 pl6 t>) {
            $req-op = 'script';
            $req-code = $abs;
            @script-args = @args.elems > 1 ?? @args[1..*].List !! ();
        }
        else {
            Precache::Metrics::append(%( op => 'degrade', reason => 'unsupported_form',
                               degraded => True ));
            degrade(@args, 'unsupported_form');
        }
    }
    else {
        Precache::Metrics::append(%( op => 'degrade', reason => 'unsupported_form',
                           degraded => True ));
        degrade(@args, 'unsupported_form');
    }

    my $exit-code = -1;
    my $fail-reason = '';
    try {
        $exit-code = try-serve($req-op, $req-code, @script-args);
        CATCH { default { $exit-code = -1; $fail-reason = .message } }
    }
    if $exit-code < 0 {
        # daemon 没起 → 可选自动拉起 + 重试一次；仍失败才降级
        if autostart-daemon() {
            sleep 2;
            try {
                $exit-code = try-serve($req-op, $req-code, @script-args);
                CATCH { default { $exit-code = -1; $fail-reason = .message } }
            }
        }
        if $exit-code < 0 {
            Precache::Metrics::append(%( op => 'degrade',
                               reason => ($fail-reason.chars ?? 'connect_failed' !! 'no_runtime'),
                               degraded => True ));
            degrade(@args, 'connect_failed');
        }
    }
    $*OUT.flush;
    $exit-code;
}
