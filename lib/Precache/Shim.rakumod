unit module Precache::Shim;

# precache 前置 shim 的实现（设计文档 §6.1，M1 版）。bin/precache 只有几行：
# 这样 bin 脚本每次编译的成本压到最低，逻辑都在可预编译的模块里（lib/.precomp）。

use Precache::Proto;
use Precache::Paths;
use Precache::Metrics;
use JSON::Fast;

sub degrade(@args, Str $reason --> Nil) {
    Precache::Metrics::append(%( op => 'degrade', reason => $reason, degraded => True ));
    my $p = run($*EXECUTABLE, |@args);
    exit $p.exitcode;
}

sub try-serve(Str:D $code --> Int) {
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
    $sock.write(encode-frame(%(
        op => 'eval', id => 1, code => $code,
        isolation => 'auto', cwd => $*CWD.Str, timeout_ms => $timeout,
    )));
    my $code-out = -1;
    loop {
        my $f = $rd.next-frame;
        last unless $f.defined;
        my $op = $f<op> // '';
        if $op eq 'chunk' {
            my $data = $f<data> // '';
            if ($f<stream> // 'out') eq 'err' { $*ERR.print($data) }
            else { $*OUT.print($data) }
            next;
        }
        if $op eq 'done' {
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

    # M1：只接 `-e '<code>'` 形态；脚本 / -I / -M 等其它形态透明降级
    if !(@args.elems == 2 && @args[0] eq '-e') {
        Precache::Metrics::append(%( op => 'degrade', reason => 'unsupported_form',
                           degraded => True ));
        degrade(@args, 'unsupported_form');
    }
    my $code = @args[1];

    my $exit-code = -1;
    my $fail-reason = '';
    try {
        $exit-code = try-serve($code);
        CATCH { default { $exit-code = -1; $fail-reason = .message } }
    }
    if $exit-code < 0 {
        Precache::Metrics::append(%( op => 'degrade',
                           reason => ($fail-reason.chars ?? 'connect_failed' !! 'no_runtime'),
                           degraded => True ));
        degrade(@args, 'connect_failed');
    }
    $*OUT.flush;
    $exit-code;
}
