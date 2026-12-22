unit module Precache::DiffBench;

# P4 余项（0.23.0）：自动差分基准 / 耗时对比。
#   · 同时跑 baseline 与 candidate 两份命令（先 warmup，再交错采样）；
#   · 逐字节比较 stdout / stderr / exit_code / 是否超时；
#   · 统计耗时（median/p95/min/mean）+ 相对差；
#   · 用 RAKUDO_MODULE_DEBUG=1 额外采一次「模块加载数」对比（不参与输出比较）；
#   · verdict: mismatch / failed / regressed / improved / unchanged；
#   · 可 --assert：要求输出等价且不回归（exit 1 否则）；--redact 脱敏。

use JSON::Fast;
use Precache::Redact;

#| 把命令行字符串拆成 argv（支持单/双引号，不展开变量；Windows 反斜杠原样保留）。
our sub split-argv(Str:D $cmd --> List:D) is export {
    my @out;
    my Str $cur = '';
    my Bool $in-single = False;
    my Bool $in-double = False;
    my Bool $has = False;
    for $cmd.comb -> $ch {
        if $in-single {
            if $ch eq "'" { $in-single = False } else { $cur ~= $ch }
        }
        elsif $in-double {
            if $ch eq '"' { $in-double = False } else { $cur ~= $ch }
        }
        elsif $ch eq "'" { $in-single = True; $has = True }
        elsif $ch eq '"' { $in-double = True; $has = True }
        elsif $ch ~~ /\s/ {
            if $cur.chars || $has { @out.push($cur); $cur = ''; $has = False }
        }
        else { $cur ~= $ch; $has = True }
    }
    @out.push($cur) if $cur.chars || $has;
    @out.List;
}

#| 跑一次命令并捕获 stdout/stderr/exit/耗时（带超时，超时 kill 且 timed_out=True）。
our sub run-capture(@argv, Str:D :$cwd = '', Num:D :$timeout = 60e0, Bool:D :$module-debug = False --> Hash:D) is export {
    my @args = @argv>>.Str.List;
    my $t0n = now;
    my Str $out = '';
    my Str $err = '';
    my Int $code = -1;
    my Bool $timed-out = False;
    my Bool $spawned = False;
    my Str $spawn-err = '';

    my $old-cwd = $*CWD;
    my Bool $changed = False;
    if $cwd.chars && $cwd.IO.d {
        try { chdir($cwd); $changed = True; CATCH { default { } } }
    }
    my $old-debug = %*ENV<RAKUDO_MODULE_DEBUG>;
    if $module-debug { %*ENV<RAKUDO_MODULE_DEBUG> = '1' }

    {
        my $p;
        try {
            $p = Proc::Async.new(|@args);
            my $out-done = Promise.new;
            my $err-done = Promise.new;
            my $ob = ''; my $eb = '';
            $p.stdout.tap(-> $c { $ob ~= $c }, :done({ $out-done.keep(True) }), :quit({ $out-done.keep(False) }));
            $p.stderr.tap(-> $c { $eb ~= $c }, :done({ $err-done.keep(True) }), :quit({ $err-done.keep(False) }));
            my $start = $p.start;
            $spawned = True;
            await Promise.anyof($start, Promise.in($timeout));
            if $start.status ~~ Planned {
                $timed-out = True;
                try { $p.kill('KILL'); CATCH { default { } } }
                await Promise.anyof($start, Promise.in(2));
            }
            await Promise.anyof($out-done, $err-done, Promise.in(2));
            sleep 0.02;
            $out = $ob; $err = $eb;
            if $start.status ~~ Kept {
                my $res = $start.result;
                $code = ($res ~~ Proc) ?? $res.exitcode.Int !! -1;
            }
            CATCH { default { $spawn-err = .message.Str } }
        }
    }

    if $module-debug {
        if $old-debug.defined { %*ENV<RAKUDO_MODULE_DEBUG> = $old-debug } else { %*ENV<RAKUDO_MODULE_DEBUG>:delete }
    }
    try { chdir($old-cwd.Str) } if $changed;

    my Num $elapsed-ms = (now - $t0n) * 1000;
    %(
        argv       => @args.List,
        spawned    => $spawned,
        spawn_err  => $spawn-err,
        exit_code  => $code,
        timed_out  => $timed-out,
        elapsed_ms => $elapsed-ms.round(0.001),
        stdout     => $out,
        stderr     => $err,
        stdout_bytes => $out.encode('utf8').elems,
        stderr_bytes => $err.encode('utf8').elems,
    );
}

sub median(@xs --> Num:D) {
    return 0e0 unless @xs.elems;
    my @s = @xs.sort.List;
    my $n = @s.elems;
    return $n % 2 ?? @s[$n div 2] !! (@s[$n div 2 - 1] + @s[$n div 2]) / 2;
}

sub percentile(@xs, $p --> Num:D) {
    return 0e0 unless @xs.elems;
    my @s = @xs.sort.List;
    my $idx = (($p / 100) * (@s.elems - 1)).ceiling.Int;
    $idx = @s.elems - 1 if $idx >= @s.elems;
    @s[$idx];
}

sub stats(@xs --> Hash:D) {
    return %( samples => 0, median_ms => 0e0, p95_ms => 0e0, min_ms => 0e0, mean_ms => 0e0 )
      unless @xs.elems;
    my @vals = @xs>>.Num.List;
    %(
        samples   => @vals.elems,
        median_ms => median(@vals).round(0.001),
        p95_ms    => percentile(@vals, 95).round(0.001),
        min_ms    => @vals.min.round(0.001),
        mean_ms   => (@vals.sum / @vals.elems).round(0.001),
    );
}

#| 从 RAKUDO_MODULE_DEBUG=1 的 stderr 里提取模块加载指标。
#| module_files：用户模块文件（try-load source at / Precompiling … .rakumod|.pm6）去重数；
#| load_events：所有 Loading/try-load/Precompiling/going to load 事件数。
our sub module-metrics(Str:D $stderr --> Hash:D) is export {
    my %files;
    my Int $events = 0;
    for $stderr.lines -> $line {
        next unless $line.contains('RMD:');
        $events++ if $line ~~ / 'RMD:' .*? ['Loading' | 'try-load' | 'Precompiling' | 'going to load'] /;
        if $line ~~ / 'try-load source at' \s+ (.+?) \s* $ / {
            %files{norm-path(~$0)} = True;
        }
        elsif $line ~~ / 'Precompiling' \s+ (.+?) \s+ 'into' / {
            %files{norm-path(~$0)} = True;
        }
    }
    %(
        module_files => %files.elems,
        load_events  => $events,
        files        => %files.keys.sort.List,
    );
}

sub norm-path(Str:D $s --> Str:D) {
    my $p = $s.trim;
    $p = $p.subst(/^ '"' /, '').subst(/ '"' $/, '');
    $p;
}

sub preview(Str:D $s, Int:D $max = 240 --> Str:D) {
    my $flat = $s.subst(/\r\n/, "\n", :g);
    return $flat if $flat.chars <= $max;
    $flat.substr(0, $max) ~ '…';
}

#| 差分基准主入口。
#| 返回 schema=precache-diffbench-1 的结果哈希。
our sub diff-bench(
    Str:D :$base!,
    Str:D :$new!,
    Str:D :$cwd = '',
    Int:D :$samples = 3,
    Int:D :$warmup = 1,
    Num:D :$timeout = 60e0,
    Num:D :$max-regression-pct = 10e0,
    Num:D :$improvement-pct = 5e0,
    Str:D :$base-label = 'base',
    Str:D :$new-label = 'new',
    Bool:D :$redact = False,
    --> Hash:D
) is export {
    my @base-argv = split-argv($base);
    my @new-argv = split-argv($new);
    my Int $n-samples = $samples < 1 ?? 1 !! $samples;
    my Int $n-warmup = $warmup < 0 ?? 0 !! $warmup;

    my %res = %(
        schema => 'precache-diffbench-1',
        ok => False,
        kind => 'diff-bench',
        base_label => $base-label,
        new_label => $new-label,
        base_cmd => $base,
        new_cmd => $new,
        cwd => $cwd,
        samples => $n-samples,
        warmup => $n-warmup,
        timeout_s => $timeout,
        max_regression_pct => $max-regression-pct,
        improvement_pct => $improvement-pct,
        equivalence => %(
            identical => False, stdout => False, stderr => False,
            exit => False, timed_out => False, mismatches => (),
            base_exit => -1, new_exit => -1,
            stdout_bytes => 0, stderr_bytes => 0,
            base_stdout_bytes => 0, new_stdout_bytes => 0,
            base_stderr_bytes => 0, new_stderr_bytes => 0,
            stdout_digest => '', stderr_digest => '',
            preview => %( base_stdout => '', new_stdout => '', base_stderr => '', new_stderr => '' ),
        ),
        base => %( stats => %(), samples => () ),
        new  => %( stats => %(), samples => () ),
        delta_ms => 0e0,
        delta_pct => 0e0,
        speedup => 1e0,
        modules => %( base => %(), new => %(), delta_files => 0, delta_events => 0 ),
        verdict => 'failed',
        passed => False,
        reason => '',
        warnings => (),
    );

    if !@base-argv.elems || !@new-argv.elems {
        %res<reason> = 'empty_command';
        %res<verdict> = 'failed';
        return %res;
    }

    # warmup（失败/超时也继续，下面计入采样；超时不影响结构）
    my @base-warm; my @new-warm;
    for ^$n-warmup {
        @base-warm.push: run-capture(@base-argv, :$cwd, :$timeout);
        @new-warm.push:  run-capture(@new-argv,  :$cwd, :$timeout);
    }

    my @base-runs; my @new-runs;
    for ^$n-samples -> $i {
        # 交错顺序减少环境漂移偏差
        if $i % 2 == 0 {
            @base-runs.push: run-capture(@base-argv, :$cwd, :$timeout);
            @new-runs.push:  run-capture(@new-argv,  :$cwd, :$timeout);
        }
        else {
            @new-runs.push:  run-capture(@new-argv,  :$cwd, :$timeout);
            @base-runs.push: run-capture(@base-argv, :$cwd, :$timeout);
        }
    }

    my $b0 = @base-runs[0];
    my $n0 = @new-runs[0];

    my @mismatches;
    my Bool $spawn-ok = @base-runs.elems && @new-runs.elems
        && @base-runs.grep({ $_.<spawned> }).elems == @base-runs.elems
        && @new-runs.grep({ $_.<spawned> }).elems == @new-runs.elems;
    my Bool $timed-out = ?((@base-runs.grep({ $_.<timed_out> }).elems) || (@new-runs.grep({ $_.<timed_out> }).elems));
    my Bool $stdout-eq = $b0.defined && $n0.defined && $b0<stdout> eq $n0<stdout>;
    my Bool $stderr-eq = $b0.defined && $n0.defined && $b0<stderr> eq $n0<stderr>;
    my Bool $exit-eq = $b0.defined && $n0.defined && $b0<exit_code> == $n0<exit_code>;
    # 每次采样内部自洽：同一命令的各次输出应一致
    my Bool $base-stable = @base-runs.grep({ $_.<stdout> ne $b0<stdout> || $_.<stderr> ne $b0<stderr> || $_.<exit_code> != $b0<exit_code> }).elems == 0;
    my Bool $new-stable  = @new-runs.grep({ $_.<stdout> ne $n0<stdout> || $_.<stderr> ne $n0<stderr> || $_.<exit_code> != $n0<exit_code> }).elems == 0;
    @mismatches.push('spawn') unless $spawn-ok;
    @mismatches.push('timeout') if $timed-out;
    @mismatches.push('stdout') unless $stdout-eq;
    @mismatches.push('stderr') unless $stderr-eq;
    @mismatches.push('exit') unless $exit-eq;
    @mismatches.push('base_unstable') unless $base-stable;
    @mismatches.push('new_unstable') unless $new-stable;

    my Bool $identical = $spawn-ok && !$timed-out && $stdout-eq && $stderr-eq && $exit-eq;

    my %equiv = (
        identical => $identical,
        stdout => $stdout-eq,
        stderr => $stderr-eq,
        exit => $exit-eq,
        timed_out => $timed-out,
        mismatches => @mismatches.List,
        base_exit => $b0.defined ?? $b0<exit_code> !! -1,
        new_exit => $n0.defined ?? $n0<exit_code> !! -1,
        base_stdout_bytes => $b0.defined ?? $b0<stdout_bytes> !! 0,
        new_stdout_bytes => $n0.defined ?? $n0<stdout_bytes> !! 0,
        base_stderr_bytes => $b0.defined ?? $b0<stderr_bytes> !! 0,
        new_stderr_bytes => $n0.defined ?? $n0<stderr_bytes> !! 0,
        stdout_bytes => $b0.defined ?? $b0<stdout_bytes> !! 0,
        stderr_bytes => $b0.defined ?? $b0<stderr_bytes> !! 0,
        stdout_digest => ($b0.defined ?? sha256-hex($b0<stdout>) !! ''),
        stderr_digest => ($b0.defined ?? sha256-hex($b0<stderr>) !! ''),
        preview => %(
            base_stdout => $b0.defined ?? preview($b0<stdout>) !! '',
            new_stdout => $n0.defined ?? preview($n0<stdout>) !! '',
            base_stderr => $b0.defined ?? preview($b0<stderr>) !! '',
            new_stderr => $n0.defined ?? preview($n0<stderr>) !! '',
        ),
    );
    %res<equivalence> = %equiv;

    my @base-ms = @base-runs.map(*<elapsed_ms>).List;
    my @new-ms = @new-runs.map(*<elapsed_ms>).List;
    my %b-stats = stats(@base-ms);
    my %n-stats = stats(@new-ms);
    %res<base><stats> = %b-stats;
    %res<base><samples> = @base-ms.List;
    %res<new><stats> = %n-stats;
    %res<new><samples> = @new-ms.List;

    my Num $b-med = %b-stats<median_ms>.Num;
    my Num $n-med = %n-stats<median_ms>.Num;
    my $delta = ($n-med - $b-med).round(0.001).Num;
    my $pct = $b-med > 0 ?? (($n-med - $b-med) / $b-med * 100).round(0.01).Num !! 0e0;
    my $speedup = $n-med > 0 ?? ($b-med / $n-med).round(0.001).Num !! 0e0;
    %res<delta_ms> = $delta;
    %res<delta_pct> = $pct;
    %res<speedup> = $speedup;

    # 模块加载对比（独立一次，带 RAKUDO_MODULE_DEBUG）
    my $mb = run-capture(@base-argv, :$cwd, :$timeout, :module-debug);
    my $mn = run-capture(@new-argv,  :$cwd, :$timeout, :module-debug);
    my %mm-b = module-metrics(($mb<spawned> ?? $mb<stderr> !! ''));
    my %mm-n = module-metrics(($mn<spawned> ?? $mn<stderr> !! ''));
    %res<modules> = %(
        base => %mm-b,
        new  => %mm-n,
        delta_files  => %mm-n<module_files> - %mm-b<module_files>,
        delta_events => %mm-n<load_events> - %mm-b<load_events>,
    );

    my Str $verdict = 'failed';
    if $identical {
        if $base eq $new {
            $verdict = 'unchanged';
        }
        elsif $n-med > $b-med * (1 + $max-regression-pct / 100) {
            $verdict = 'regressed';
        }
        elsif $n-med < $b-med * (1 - $improvement-pct / 100) {
            $verdict = 'improved';
        }
        else {
            $verdict = 'unchanged';
        }
    }
    %res<verdict> = $verdict;
    %res<ok> = $identical;
    %res<passed> = $identical && $verdict ne 'regressed';
    %res<reason> = !$spawn-ok ?? 'spawn_failed' !! ($timed-out ?? 'timeout' !! (!$identical ?? 'output_mismatch' !! ''));

    if $redact {
        %res = redact-json(%res);
    }
    %res;
}

#| 输出摘要（FNV-1a 32bit hex，仅用于指纹，无外部依赖）。
sub sha256-hex(Str:D $s --> Str:D) {
    my uint32 $h = 2166136261;
    for $s.encode('utf8').list -> $b {
        $h +^= $b.uint32;
        $h *= 16777619;
    }
    sprintf('%08x', $h);
}
