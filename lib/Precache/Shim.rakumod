unit module Precache::Shim;

# precache 前置 shim 的实现（设计文档 §6.1）。bin/precache 只有几行：
# 这样 bin 脚本每次编译的成本压到最低，逻辑都在可预编译的模块里（lib/.precomp）。
#
# 请求形态（M1 后扩展）：
#   precache --version             Tier 0 本地短路，读 META6.json 打印版本（不进 daemon）
#   precache status [--json]       查询 daemon status op（daemon 不在也返回结构化 JSON，exit 1）
#   precache -e '<code>'            eval 请求（worker EVAL 求值）
#   precache <script> [args...]     script 请求（worker 当脚本文件执行，捕获 exit）
# 其余（-I / -M 等编译器开关）仍透明降级。
#
# G5 硬约束：任何失败 → run($*EXECUTABLE, |@args) 原样直跑。

use Precache::Proto;
use Precache::Paths;
use Precache::Metrics;
use Precache::Contract;
use JSON::Fast;

#| Precache 版本（单一事实源 META6.json）：开发态从模块位置推仓库根，
#| 安装态没有仓库根时回退 distribution 元数据；都拿不到 = unknown。
sub precache-version(--> Str) {
    for $?FILE.IO.parent.parent.parent.add('META6.json'),
        $?FILE.IO.parent.parent.add('META6.json') -> $p {
        next unless $p.f;
        my $data;
        try { $data = from-json($p.slurp(:enc('utf8'))); CATCH { default { Nil } } };
        return ~$data<version> if $data ~~ Hash && $data<version>.defined;
    }
    my $dist = try {
        $*REPO.resolve(
            CompUnit::DependencySpecification.new(:short-name<Precache>)
        ).distribution;
    };
    my $v := $dist.defined && $dist.meta ~~ Hash ?? $dist.meta<version> !! Nil;
    return ~$v if $v.defined;
    'unknown';
}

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
    # POSIX：daemon 的 stdout/stderr 重定向到 daemon.log（不能让常驻子进程
    # 继承调用方的管道，否则父进程捕获输出时永远等不到 EOF）；stdin 接 /dev/null。
    if !$*DISTRO.is-win {
        try { precache-root.mkdir unless precache-root.e };
        my $log = log-file.absolute.Str;
        my $sh = try {
            run('sh', '-c', 'exec "$0" "$1" >> "$2" 2>&1 < /dev/null &',
                $*EXECUTABLE.Str, $daemon.absolute.Str, $log, :out, :err);
        };
        return ($sh.defined && $sh.exitcode == 0) ?? True !! False;
    }
    # Windows：脱手启动，Proc::Async 起完不 await（daemon 常驻不退出，await 会挂死）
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
    else {                                         # script
        %req<script> = $code;                      # 绝对路径
        %req<script_args> = [@script-args>>.Str];  # 传给脚本的 argv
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

#| 按 RakuPM manifest 启动入口（§4.4）。返回 %(status, exit, reason, code)：
#|   done        = daemon/worker 已执行，exit 即脚本退出码（含非零，不重跑）
#|   fallback    = daemon 校验失败/无法安全执行（尚未运行脚本）→ 调用方直跑一次
#|   unreachable = daemon 不在/连接失败/协议错/busy → 直跑一次
sub run-direct-with-stdin(@direct, Str:D $stdin --> Nil) {
    my @argv = ($*EXECUTABLE.Str, |@direct>>.Str.List);
    my $p = Proc::Async.new(:w, |@argv);
    my @o; my @e;
    $p.stdout.tap(-> $c { @o.push($c) });
    $p.stderr.tap(-> $c { @e.push($c) });
    my $start = $p.start;
    $p.print($stdin);
    $p.close-stdin;
    my $res = try { await $start };
    print @o.join if @o;
    $*ERR.print(@e.join) if @e;
    $*ERR.flush;
    exit (($res.defined && $res ~~ Proc) ?? $res.exitcode !! 1);
}

sub try-serve-manifest(Str:D $manifest, Str:D $script, @script-args, Str:D $cwd, Str :$stdin = '' --> Hash) {
    my $rt = runtime-file;
    return %( status => 'unreachable', reason => 'no_runtime' ) unless $rt.e;
    my $info = try from-json($rt.slurp);
    return %( status => 'unreachable', reason => 'no_runtime' )
        unless $info.defined && $info ~~ Associative && ($info<port> // Nil).defined;
    my $sock = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return %( status => 'unreachable', reason => 'connect_failed' ) unless $sock.defined;
    LEAVE { try $sock.close }
    my $rd = FrameReader.new(sock => $sock);
    $sock.write(encode-frame(%(
        op => 'hello', token => ($info<token> // ''), proto => PROTO-VERSION,
    )));
    my $ack = $rd.next-frame;
    return %( status => 'unreachable', reason => 'protocol_error' )
        unless $ack.defined && ($ack<op> // '') eq 'ack';
    my $timeout = (%*ENV<PRECACHE_TIMEOUT_MS> // '30000').Int;
    $timeout = 30000 if $timeout <= 0;
    $sock.write(encode-frame(%(
        op => 'run-manifest', id => 1,
        manifest => $manifest, script => $script,
        script_args => [@script-args>>.Str], cwd => $cwd, stdin => $stdin,
        isolation => 'auto', timeout_ms => $timeout,
    )));
    loop {
        my $f = $rd.next-frame;
        return %( status => 'unreachable', reason => 'protocol_error' ) unless $f.defined;
        my $op-f = $f<op> // '';
        if $op-f eq 'chunk' {
            my $data = $f<data> // '';
            if ($f<stream> // 'out') eq 'err' { $*ERR.print($data) }
            else { $*OUT.print($data) }
            next;
        }
        if $op-f eq 'busy' {
            return %( status => 'unreachable', reason => 'busy' );
        }
        if $op-f eq 'fallback' {
            return %( status => 'fallback', reason => ($f<reason> // 'daemon_fallback'),
                      code => ($f<code> // '') );
        }
        if $op-f eq 'done' {
            my $e = $f<err> // '';
            if $e.chars {
                $*ERR.print($e);
                $*ERR.print("\n") unless $e.ends-with("\n");
            }
            return %( status => 'done', code => 'ok', reason => '',
                      exit => ($f<exit_code> // 1).Int );
        }
    }
}

#| 通用语义 profile-exec（precache exec）。返回 %(status, exit, reason, code)。
sub try-serve-profile-exec(Str:D $manifest, @argv, Str:D $cwd, Bool :$client-tty = False,
                            Str:D :$direct = '' --> Hash) {
    my $rt = runtime-file;
    return %( status => 'unreachable', reason => 'no_runtime' ) unless $rt.e;
    my $info = try from-json($rt.slurp);
    return %( status => 'unreachable', reason => 'no_runtime' )
        unless $info.defined && $info ~~ Associative && ($info<port> // Nil).defined;
    my $sock = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return %( status => 'unreachable', reason => 'connect_failed' ) unless $sock.defined;
    LEAVE { try $sock.close }
    my $rd = FrameReader.new(sock => $sock);
    $sock.write(encode-frame(%( op => 'hello', token => ($info<token> // ''), proto => PROTO-VERSION )));
    my $ack = $rd.next-frame;
    return %( status => 'unreachable', reason => 'protocol_error' )
        unless $ack.defined && ($ack<op> // '') eq 'ack';
    my $timeout = (%*ENV<PRECACHE_TIMEOUT_MS> // '30000').Int;
    $timeout = 30000 if $timeout <= 0;
    $sock.write(encode-frame(%(
        op => 'profile-exec', id => 1, manifest => $manifest,
        argv => [@argv>>.Str], cwd => $cwd, client_tty => $client-tty,
        direct => $direct, timeout_ms => $timeout,
    )));
    loop {
        my $f = $rd.next-frame;
        return %( status => 'unreachable', reason => 'protocol_error' ) unless $f.defined;
        my $op-f = $f<op> // '';
        if $op-f eq 'chunk' {
            my $data = $f<data> // '';
            if ($f<stream> // 'out') eq 'err' { $*ERR.print($data) }
            else { $*OUT.print($data) }
            next;
        }
        if $op-f eq 'busy' {
            return %( status => 'unreachable', reason => 'busy' );
        }
        if $op-f eq 'fallback' {
            return %( status => 'fallback', code => ($f<code> // 'profile_fallback').Str,
                      reason => ($f<reason> // 'profile_fallback').Str );
        }
        if $op-f eq 'done' {
            my $e = $f<err> // '';
            if $e.chars {
                $*ERR.print($e);
                $*ERR.print("\n") unless $e.ends-with("\n");
            }
            return %( status => 'done', code => 'ok', reason => '',
                      exit => ($f<exit_code> // 1).Int );
        }
    }
}

#| 查询 daemon status op；daemon 不在/协议异常时返回 %(running=>False, reason=>...)。
#| 不发 hello（daemon status op 直接应答 status 帧）；不写 metrics/degrade。
sub fetch-daemon-status(--> Hash) {
    my $rt = runtime-file;
    return %( running => False, reason => 'no_runtime', runtime_present => False )
        unless $rt.e;
    my $info = try from-json($rt.slurp);
    return %( running => False, reason => 'runtime_invalid', runtime_present => True )
        unless $info.defined && $info ~~ Associative && ($info<port> // Nil).defined;
    my $sock = try IO::Socket::INET.new(:host<127.0.0.1>, :port($info<port>.Int));
    return %( running => False, reason => 'connect_failed', runtime_present => True,
              pid => ($info<pid> // Nil), port => ($info<port> // Nil) )
        unless $sock.defined;
    LEAVE { try $sock.close }
    my $rd = FrameReader.new(sock => $sock);
    $sock.write(encode-frame(%( op => 'status', id => 1 )));
    my $f = $rd.next-frame;
    return %( running => False, reason => 'protocol_error', runtime_present => True,
              pid => ($info<pid> // Nil), port => ($info<port> // Nil) )
        unless $f.defined && ($f<op> // '') eq 'status';
    my %st = %$f;
    %st<running> = True;
    %st<runtime_present> = True;
    %st<port> //= $info<port>;
    %st<pid> //= $info<pid>;
    %st;
}

#| precache status [--json]：daemon 运行时返回 status op + 本地 metrics 摘要；
#| daemon 不在返回 running=false + reason（exit 1），不降级直跑、不写 metrics。
sub run-status(@args --> Int:D) {
    my @rest = @args.elems > 1 ?? @args[1 .. *].map(*.Str).List !! ();
    my Bool $as-json = ?@rest.grep(* eq '--json');
    if @rest.grep({ $_ eq '--help' || $_ eq '-h' }) {
        say 'precache status [--json]   查询 daemon 状态（--json schema=precache-status-1）';
        return 0;
    }
    my @bad = @rest.grep({ $_ ne '--json' }).List;
    if @bad.elems {
        if $as-json {
            say to-json(contract-json(%(
                schema => 'precache-status-1', kind => 'error', ok => False,
                error => "未知参数：{@bad[0]}",
            )), :sorted-keys);
        }
        else {
            $*ERR.say("precache status 未知参数：{@bad[0]}");
        }
        return 2;
    }
    my %st = fetch-daemon-status();
    my Bool $running = ?(%st<running> // False);
    my %sum = Precache::Metrics::summarize();
    my %out = %(
        schema          => 'precache-status-1',
        kind            => 'status',
        ok              => $running,
        home            => precache-root.Str,
        running         => $running,
        runtime_present => ?(%st<runtime_present> // False),
        reason          => ($running ?? '' !! (%st<reason> // 'unreachable')),
        metrics         => %(
            count      => (%sum<count> // 0).Int,
            eval_count => (%sum<eval_count> // 0).Int,
            degraded   => (%sum<degraded> // 0).Int,
            avg_ms     => (%sum<avg_ms> // 0),
            p95_ms     => (%sum<p95_ms> // 0),
        ),
    );
    if $running {
        for <pid port proto uptime_s raku_version worker pending served degraded
             metrics_count avg_ms p95_ms preload bundles manifest_workers
             profile_workers warm> -> $k {
            %out{$k} = %st{$k} if (%st{$k}:exists);
        }
    }
    if $as-json {
        say to-json(contract-json(%out), :sorted-keys);
    }
    elsif $running {
        say "precache status: running（pid {%out<pid> // '?'}，uptime {%out<uptime_s> // 0}s）";
        say "  home: {%out<home>}";
        if %out<worker> ~~ Hash {
            say "  worker: pid {%out<worker><pid> // '?'} tier {%out<worker><tier> // '?'}";
        }
        else {
            say '  worker: 尚未创建';
        }
        say "  served {%out<served> // 0} / degraded {%out<degraded> // 0} / pending {%out<pending> ?? 'yes' !! 'no'}"
          ~ " / metrics {%out<metrics_count> // 0}";
        say "  latency: avg {%out<avg_ms> // 0}ms / p95 {%out<p95_ms> // 0}ms";
        my %pre = %(%out<preload> // %());
        say "  preload: count {%pre<count> // 0} source {%pre<source> // 'none'}";
        say "  bundles: " ~ @(%out<bundles> // ()).elems
          ~ " / manifest_workers {%out<manifest_workers> // 0} / profile_workers {%out<profile_workers> // 0}";
        my %warm = %(%out<warm> // %());
        say "  warm: enabled {%warm<enabled> ?? 'yes' !! 'no'} running {%warm<running> ?? 'yes' !! 'no'}";
    }
    else {
        say "precache status: daemon 未运行（{%out<reason>}）";
        say "  home: {%out<home>}";
        say "  metrics: count {%out<metrics><count>} / eval {%out<metrics><eval_count>} / degraded {%out<metrics><degraded>}";
    }
    $running ?? 0 !! 1;
}

#| shim 主入口：返回进程退出码（或内部 degrade 直接 exit）。
sub run-tool-subcommand(Str:D $name, @args --> Int:D) {
    my $root = $?FILE.IO.parent.parent.parent;
    my $script = $root.add('bin').add("precache-$name");
    my $script2 = $root.add('bin').add("precache-$name.raku");
    my $found = ($script.e && $script.f) ?? $script
        !! (($script2.e && $script2.f) ?? $script2 !! Nil);
    my @cmd = $found.defined
        ?? ($*EXECUTABLE.Str, $found.absolute.Str, |@args.map(*.Str))
        !! ("precache-$name", |@args.map(*.Str));
    my $proc = run |@cmd;
    return ($proc.exitcode // 2).Int;
}

our sub shim-main(@args --> Int:D) is export {
    # ---- 工具子命令：bench / explain / doctor 转交独立 CLI（不参与 daemon 协议）----
    if @args.elems >= 1 && @args[0].Str (elem) <bench explain doctor>.List {
        return run-tool-subcommand(@args[0].Str, @args[1 .. *].List);
    }
    # ---- status [--json]：显式状态子命令（不降级直跑；exit 1 = daemon 未运行）----
    if @args.elems >= 1 && @args[0].Str eq 'status' {
        return run-status(@args);
    }
    # ---- exec --manifest <path> [--direct <entry-script>] -- <argv...> ----
    # 通用语义入口：daemon 按 manifest profiles.match.argv 命中选择常驻 profile worker；
    # 未命中/校验失败/worker 失败/adapter fallback → 只直跑原命令一次（G5）。
    if @args.elems >= 3 && @args[0] eq 'exec' && @args[1] eq '--manifest' {
        my $manifest = @args[2].Str;
        my Str $direct-script = '';
        my $sep = -1;
        my $i = 3;
        while $i < @args.elems {
            my $a = @args[$i].Str;
            if $a eq '--' { $sep = $i; last }
            if $a eq '--direct' && $i + 1 < @args.elems { $direct-script = @args[$i + 1].Str; $i += 2; next }
            $i++;
        }
        if $sep < 0 {
            $*ERR.say('precache exec 用法：precache exec --manifest <path> [--direct <entry-script>] -- <argv...>');
            return 2;
        }
        my @argv = $sep + 1 < @args.elems ?? @args[$sep + 1 .. *].map(*.Str).List !! ();
        my Str $direct-abs = '';
        if $direct-script.chars {
            my $dio = $direct-script.IO;
            $direct-abs = ($dio.is-absolute ?? $dio.absolute !! $*CWD.add($direct-script).absolute).Str;
        }
        my sub direct-fallback(Str $reason) {
            Precache::Metrics::append(%( op => 'degrade', reason => $reason, degraded => True ));
            if $direct-script.chars {
                my $p = run($*EXECUTABLE.Str, $direct-script, |@argv);
                exit $p.exitcode;
            }
            if @argv.elems >= 2 && @argv[0] eq '-e' {
                my $p = run($*EXECUTABLE.Str, '-e', @argv[1]);
                exit $p.exitcode;
            }
            $*ERR.say("precache exec: 需要 --direct <entry-script> 才能回退（{$reason}）");
            exit 2;
        }
        if (%*ENV<PRECACHE_DISABLE> // '') ne '' { direct-fallback('disabled_by_env') }
        my $mabs = $manifest.IO.is-absolute ?? $manifest.IO.absolute
                   !! $*CWD.add($manifest).absolute;
        direct-fallback('manifest_missing') unless $mabs.IO.f;
        my $tty = ?(try { $*OUT.t } // False);
        my %res = %( status => 'unreachable', reason => 'connect_failed' );
        try {
            %res = try-serve-profile-exec($mabs, @argv, $*CWD.Str, :client-tty($tty),
                                          :direct($direct-abs));
            CATCH { default { %res = %( status => 'unreachable', reason => 'connect_failed' ) } }
        }
        if %res<status> eq 'unreachable' && autostart-daemon() {
            # 冷启动可能超过 2s（首次编译/机器繁忙）：轮询重试最多 ~8s，仍失败则回退直跑。
            for 1..40 {
                sleep 0.2;
                last unless %res<status> eq 'unreachable';
                try {
                    %res = try-serve-profile-exec($mabs, @argv, $*CWD.Str, :client-tty($tty),
                                                  :direct($direct-abs));
                    CATCH { default { %res = %( status => 'unreachable', reason => 'connect_failed' ) } }
                }
            }
        }
        if %res<status> eq 'done' {
            $*OUT.flush;
            return (%res<exit> // 0).Int;
        }
        direct-fallback((%res<reason> // 'connect_failed').Str);
    }
    # ---- run --manifest <path> -- <entry> [args...]（§4.4）----
    if @args.elems >= 3 && @args[0] eq 'run' && @args[1] eq '--manifest' {
        my $manifest = @args[2].Str;
        my $sep = -1;
        for ^@args.elems -> $i {
            if @args[$i].Str eq '--' && $i >= 2 { $sep = $i; last }
        }
        if $sep < 0 || $sep + 1 >= @args.elems {
            $*ERR.say('precache run 用法：precache run --manifest <path> -- <entry-script> [args...]');
            return 2;
        }
        my $entry = @args[$sep + 1].Str;
        my @eargs = $sep + 2 < @args.elems ?? @args[$sep + 2 .. *].List !! ();
        my @direct = ($entry, |@eargs);
        if (%*ENV<PRECACHE_DISABLE> // '') ne '' {
            degrade(@direct, 'disabled_by_env');
        }
        my $mfile = $manifest.IO;
        my $mabs = $mfile.is-absolute ?? $mfile.absolute !! $*CWD.add($manifest).absolute;
        unless $mabs.IO.f {
            Precache::Metrics::append(%( op => 'degrade', reason => 'manifest_missing', degraded => True ));
            degrade(@direct, 'manifest_missing');
        }
        my $entry-abs = do {
            my $e = $entry.IO;
            $e.is-absolute ?? $e.absolute !! $*CWD.add($entry).absolute;
        };
        # stdin：管道输入由 shim 读入随请求发给 worker；TTY 不预读（留给子进程继承）。
        # 若已预读而最终需要直跑，则用 run-direct-with-stdin 把同一份 stdin 喂给 child。
        my Str $stdin = '';
        my Bool $has-stdin = False;
        try { if !$*IN.t { $stdin = $*IN.slurp; $has-stdin = True } };
        my %res = %( status => 'unreachable', reason => 'connect_failed' );
        try {
            %res = try-serve-manifest($mabs, $entry-abs, @eargs, $*CWD.Str, :$stdin);
            CATCH { default { %res = %( status => 'unreachable', reason => 'connect_failed' ) } }
        }
        if %res<status> eq 'unreachable' && autostart-daemon() {
            for 1..40 {
                sleep 0.2;
                last unless %res<status> eq 'unreachable';
                try {
                    %res = try-serve-manifest($mabs, $entry-abs, @eargs, $*CWD.Str, :$stdin);
                    CATCH { default { %res = %( status => 'unreachable', reason => 'connect_failed' ) } }
                }
            }
        }
        if %res<status> eq 'done' {
            $*OUT.flush;
            return (%res<exit> // 0).Int;
        }
        # fallback / unreachable：脚本尚未被执行 → 直跑一次（G5，不重复副作用）
        my $reason = (%res<reason> // 'connect_failed').Str;
        Precache::Metrics::append(%( op => 'degrade', reason => $reason, degraded => True ));
        if $has-stdin { run-direct-with-stdin(@direct, $stdin) }
        degrade(@direct, $reason);
    }

    # ---- Tier 0：版本本地短路（不进 daemon，也不受 PRECACHE_DISABLE 影响）----
    if @args.elems == 1 && @args[0].Str (elem) any(<--version -V -v version>) {
        $*OUT.say('precache ' ~ precache-version());
        $*OUT.flush;
        return 0;
    }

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
            for 1..40 {
                sleep 0.2;
                last if $exit-code != -1;
                try {
                    $exit-code = try-serve($req-op, $req-code, @script-args);
                    CATCH { default { $exit-code = -1; $fail-reason = .message } }
                }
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
