# =============================================================================
# Precache::Bench —— 基准 + CI 门禁（P2 余项）。
#
# 固定 workload 采样（裸 raku / precache shim eval / Precache 模块加载 / 可选项目入口），
# 产出 schema=precache-bench-1 报告；--assert 时按两种规则判定门禁：
#   · --max-ms=NAME=MS           绝对上限（中位数）
#   · --max-regression-pct=N     相对基线回退上限（中位数，默认 10%）
# 基线可保存/复用（默认 <PRECACHE_HOME>/bench-baseline.json）。
# 任何 workload 退出非零 → 门禁不通过；不带 --assert 时只做测量（exit 0）。
# =============================================================================
unit module Precache::Bench;

use JSON::Fast;
use Precache::Paths;
use Precache::Redact;

#| 仓库/安装目录里的 bin 脚本路径；找不到时回退命令名（依赖 PATH）。
our sub bin-path(Str:D $name --> Str:D) is export {
    my $root = $?FILE.IO.parent.parent.parent;
    my $p = $root.add('bin').add($name);
    $p.e ?? $p.absolute.Str !! $name;
}

sub script-argv(Str:D $path, *@rest --> List:D) {
    ($*EXECUTABLE.Str, $path, |@rest.map(*.Str)).List;
}

#| 默认 workload 集。--entry=FILE 时追加 project_entry。
our sub bench-workloads(Str:D :$entry = '' --> List:D) is export {
    my Str $raku = $*EXECUTABLE.Str;
    my Str $root = $?FILE.IO.parent.parent.parent.absolute.Str;
    my @w =
        %( name => 'bare_raku', argv => [$raku, '-e', 'say 1+1'] ),
        %( name => 'precache_eval', argv => script-argv(bin-path('precache'), '-e', 'say 1+1') ),
        %( name => 'module_load',
           argv => [$raku, '-I' ~ $root.IO.add('lib').Str, '-e', 'use Precache::XRay; use Precache::Warm; say "ok"'] ),
    ;
    @w.push(%( name => 'project_entry', argv => ($raku, $entry) )) if $entry.chars;
    @w.List;
}

sub median(@xs --> Num:D) {
    my @s = @xs.sort.List;
    return 0e0 unless @s.elems;
    my Int $n = @s.elems;
    $n % 2 ?? @s[$n div 2].Num !! ((@s[$n div 2 - 1] + @s[$n div 2]) / 2).Num;
}

sub p95(@xs --> Num:D) {
    my @s = @xs.sort.List;
    return 0e0 unless @s.elems;
    my Int $idx = ceiling(0.95 * @s.elems) - 1;
    $idx = 0 if $idx < 0;
    $idx = @s.elems - 1 if $idx >= @s.elems;
    @s[$idx].Num;
}

sub run-timed(@argv, Num $timeout-s --> Hash:D) {
    my $t0 = now;
    my Str $out = '';
    my Str $err = '';
    my Bool $timed-out = False;
    my Int $exit = -1;
    my Str $spawn-err = '';
    my $proc;
    try {
        $proc = Proc::Async.new(|@argv);
        $proc.stdout.tap(-> $b { $out ~= ($b ~~ Blob ?? $b.decode('utf8') !! $b.Str) });
        $proc.stderr.tap(-> $b { $err ~= ($b ~~ Blob ?? $b.decode('utf8') !! $b.Str) });
        my $started = $proc.start;
        await Promise.anyof($started, Promise.in($timeout-s));
        if $started.status ~~ Planned {
            $timed-out = True;
            try $proc.kill;
            try { await $started };
            $exit = 124;
        }
        else {
            my $res = try { await $started };
            CATCH { default { $spawn-err = .message.Str } }
            if $res ~~ Proc {
                $exit = ($res.exitcode // -1).Int;
            }
            elsif $res ~~ Int {
                $exit = $res.Int;
            }
            else {
                $exit = -1;
            }
        }
        CATCH { default { $spawn-err = .message.Str } }
    }
    my Num $elapsed = ((now - $t0) * 1000e0).Num;
    %(
        exitcode   => $exit.Int,
        timed_out  => $timed-out,
        elapsed_ms => $elapsed.round(0.01),
        stdout     => $out,
        stderr     => $err,
        error      => $spawn-err,
    );
}

sub load-baseline(Str:D $path --> Hash) {
    return %() unless $path.chars && $path.IO.e && $path.IO.f;
    my $j = try { from-json($path.IO.slurp(:enc<utf8>)) };
    return %() unless $j.defined && $j ~~ Hash;
    $j.Hash;
}

#| 跑一轮基准并给出报告（不直接退出进程）。
our sub bench(
    Str:D :$entry = '',
    Str:D :$only = '',
    Int:D :$samples = 3,
    Int:D :$warmup = 1,
    Num:D :$timeout = 60e0,
    Str:D :$baseline = '',
    Str:D :$save-baseline = '',
    Num:D :$max-regression-pct = 10e0,
    :%max-ms = %(),
    Bool:D :$assert = False,
    Bool:D :$redact = False,
    --> Hash:D
) is export {
    my %mm = %max-ms;
    $samples = 1 if $samples < 1;
    $warmup = 0 if $warmup < 0;
    $timeout = 1 if $timeout < 1;

    my Str $route-bin = bin-path('precache');
    die "找不到 precache 脚本：$route-bin" unless $route-bin.IO.e;

    my @defs = bench-workloads(:$entry);
    if $only.chars {
        my %keep = $only.split(',').map(*.trim).grep(*.chars).map({ $_ => True }).Hash;
        @defs = @defs.grep({ %keep{$_<name>}:exists }).List;
        die "--only 没有匹配到任何 workload：$only" unless @defs.elems;
    }

    my @results;
    my Bool $all-ok = True;
    for @defs -> %w {
        my Str $name = %w<name>;
        my @argv = @(%w<argv>).map(*.Str).List;
        my @ms;
        my Int $exit = 0;
        my Str $err-text = '';
        my Bool $timed-out = False;
        my Bool $run-ok-warm = True;
        for 1 .. $warmup -> $i {
            my %r = run-timed(@argv, $timeout);
            $run-ok-warm = False if %r<exitcode> != 0;
        }
        for 1 .. $samples -> $i {
            my %r = run-timed(@argv, $timeout);
            @ms.push(%r<elapsed_ms>.Num);
            if %r<exitcode> != 0 {
                $exit = %r<exitcode>.Int;
                $timed-out = True if %r<timed_out>;
                my Str $et = (%r<stderr> // '').trim;
                $et = (%r<error> // '').trim unless $et.chars;
                $err-text = $et.subst(/\s+/, ' ', :g).substr(0, 200);
            }
        }
        my Bool $ok = $exit == 0;
        $all-ok = False unless $ok;
        @results.push: %(
            name       => $name,
            ok         => $ok,
            exitcode   => $exit,
            timed_out  => $timed-out,
            samples_ms => @ms.List,
            median_ms  => median(@ms),
            min_ms     => @ms.elems ?? @ms.min !! 0e0,
            p95_ms     => p95(@ms),
            error      => $err-text,
        );
    }

    my Str $base-path = $baseline.chars ?? $baseline !! precache-root.add('bench-baseline.json').Str;
    my %base = load-baseline($base-path);
    my %base-w = %(%base<workloads> // %());
    my Bool $base-used = %base-w.elems > 0;

    my @violations;
    for @results -> %r {
        my Str $name = %r<name>;
        my Num $med = %r<median_ms>.Num;
        if !%r<ok> {
            @violations.push("{$name}: 运行失败（exit {%r<exitcode>}" ~ (%r<timed_out> ?? ', timeout' !! '') ~ '）');
            next;
        }
        if %mm{$name}:exists && %mm{$name}.defined {
            my Num $limit = %mm{$name}.Num;
            @violations.push("{$name}: 中位数 {$med}ms > 绝对上限 {$limit}ms") if $med > $limit;
        }
        if $base-used {
            my $b = %base-w{$name};
            if $b ~~ Hash && ($b<median_ms> // Nil).defined {
                my Num $bmed = $b<median_ms>.Num;
                my Num $limit = $bmed * (1 + $max-regression-pct / 100);
                @violations.push("{$name}: 中位数 {$med}ms > 基线 {$bmed}ms 回退上限 {$limit.round(0.01)}ms（+{$max-regression-pct}%）")
                    if $bmed > 0 && $med > $limit;
            }
        }
    }

    my Bool $gate-ok = !@violations.elems;
    my %report = %(
        schema       => 'precache-bench-1',
        kind         => 'run',
        ok           => $all-ok,
        generated_at => DateTime.now.Str,
        home         => precache-root.Str,
        config       => %(
            samples            => $samples,
            warmup             => $warmup,
            timeout_s          => $timeout,
            max_regression_pct => $max-regression-pct,
            max_ms             => %mm,
            baseline_path      => $base-path,
            baseline_used      => $base-used,
            entry              => $entry,
        ),
        workloads    => @results.List,
        gate         => %(
            enabled    => $assert,
            passed     => $gate-ok,
            violations => @violations.List,
        ),
    );

    if $save-baseline.chars {
        my %wl;
        for @results -> %r {
            %wl{%r<name>} = %( median_ms => %r<median_ms>, p95_ms => %r<p95_ms>, ok => %r<ok> );
        }
        my %b = %(
            schema       => 'precache-bench-1',
            kind         => 'baseline',
            generated_at => DateTime.now.Str,
            workloads    => %wl,
        );
        my $io = $save-baseline.IO;
        $io.parent.mkdir unless $io.parent.e;
        $io.spurt(to-json(%b, :sorted-keys), :enc('utf8'));
    }

    $redact ?? redact-json(%report) !! %report;
}

#| 文本报告行。
our sub format-bench(%report --> List:D) is export {
    my @lines;
    @lines.push: 'Precache Bench';
    for @(%report<workloads> // ()) -> %r {
        @lines.push: sprintf('  %-14s %s  median %8.2fms  p95 %8.2fms  min %8.2fms  samples=[%s]',
            %r<name>, (%r<ok> ?? 'ok' !! 'FAIL').Str,
            %r<median_ms>.Num, %r<p95_ms>.Num, %r<min_ms>.Num,
            @(%r<samples_ms>).map({ $_.Num.fmt('%.1f') }).join(', '));
    }
    my %g = %(%report<gate> // %());
    my @v = @(%g<violations> // ());
    if %g<enabled> {
        @lines.push: "gate: " ~ (%g<passed> ?? 'PASS' !! 'FAIL');
    }
    else {
        @lines.push: 'gate: 未启用（--assert 才作为 CI 门禁）';
    }
    @lines.push: "  - $_" for @v;
    my %c = %(%report<config> // %());
    @lines.push: "baseline: " ~ (%c<baseline_used> ?? "已对比 {%c<baseline_path>}" !! "未使用（{%c<baseline_path>} 无基线）");
    @lines.List;
}
