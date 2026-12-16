unit module Precache::Preload;

# M6：消费 Reku 可达集清单（设计文档 §11 / §7.1 预加载）。
#
# 清单来源优先级：
#   1. 环境变量 PRECACHE_PRELOAD=Mod1,Mod2           → source=env
#   2. 项目根 precache.json 的 "preload": [...]      → source=config
#   3. 项目根 precache.json 的
#        "reach": { "entry": "bin/app.raku", "mode": "eval", "reku": "<reku.raku 路径>" }
#      → 调 `reku reach <entry> [root] --mode=<mode> --json`
#      → confidence == "certain" 才用 reachable_modules 预加载（source=reku-reach）
#      → 否则退化为全量（fallback=True + reason；DESIGN §11.3 口径）
#      （reku 路径：配置 reku > 环境变量 PRECACHE_REKU > PATH 里的 reku）
#   4. 都没有 → modules=()（source=none）
#
# 另返回 include：给 worker 的 -I 目录（配置 "include": [...]，默认 cwd/lib 若存在）。
#
# 返回 Hash：
#   modules  => List of Str   # 要预加载的模块名
#   source   => 'env' | 'config' | 'reku-reach' | 'none'
#   fallback => Bool          # True = 有配置但因置信度/失败退化为全量
#   reason   => Str
#   reach    => Hash | Nil    # 有 Reku 数据时的摘要（entrypoint/mode/reachable/
#                             #   unreachable/confidence/unresolved）
#   include  => List of Str   # -I 目录（已过滤存在性；绝对路径）
#
# 任何失败都不 die：全部走 fallback（G5：预加载是加速手段，不能把启动搞挂）。

use JSON::Fast;
use Precache::Paths;

#| 读项目根 precache.json（无文件 → Nil；坏 JSON → die 带路径）。
my sub load-config(IO::Path:D $cwd --> Hash) {
    my $f = $cwd.add('precache.json');
    return Nil unless $f.f;
    my $cfg = try from-json($f.slurp(:enc('utf8')));
    die "precache.json 解析失败：{$f}\n" unless $cfg.defined && $cfg ~~ Hash;
    $cfg;
}

my sub split-list(Str:D $s --> List) {
    $s.split(',').map(*.trim).grep(*.chars).List;
}

#| include（-I）目录：配置 include 优先，默认 cwd/lib；再追加 env PRECACHE_INCLUDE。
my sub include-dirs(IO::Path:D $cwd, $cfg, %env --> List) {
    my @dirs;
    if $cfg.defined && $cfg<include> ~~ Array {
        @dirs.push: $cwd.add($_.Str).absolute.IO for $cfg<include>.List;
    }
    elsif $cwd.add('lib').d {
        @dirs.push: $cwd.add('lib').absolute.IO;
    }
    my $env-inc = %env<PRECACHE_INCLUDE>;
    if $env-inc.defined && $env-inc.trim.chars {
        for split-list($env-inc) -> $d {
            @dirs.push: $d.IO.absolute.IO if $d.IO.d;
        }
    }
    @dirs.grep(*.d).map(*.absolute.Str).List;
}

#| 子进程捕获（带超时；失败返回 exit=-1，绝不 die）。
my sub run-capture(@argv, Int $timeout-s = 180 --> Hash) {
    my $p = Proc::Async.new(|@argv.map(*.Str).List);
    my @out; my @err;
    $p.stdout.tap(-> $c { @out.push: $c });
    $p.stderr.tap(-> $c { @err.push: $c });
    my $start = try $p.start;
    return %( exit => -1, out => '', err => 'spawn failed' )
        unless $start.defined;
    await Promise.anyof($start, Promise.in($timeout-s));
    if $start.status ~~ Planned {
        try $p.kill;
        return %( exit => -1, out => @out.join, err => "timeout（>{$timeout-s}s）" );
    }
    my $proc = try { await $start };
    %( exit => ($proc.defined ?? $proc.exitcode !! -1),
       out => @out.join, err => @err.join );
}

#| 调 Reku 产出可达集清单并消费。失败/低置信度 → fallback（不 die）。
my sub resolve-reach(IO::Path:D $cwd, %cfg, %env --> Hash) {
    my $spec = %cfg<reach> // %();
    my @inc = include-dirs($cwd, %cfg, %env);
    my sub fallback(Str:D $reason, $reach = Nil) {
        %( modules => (), source => 'reku-reach', fallback => True,
           reason => $reason, reach => $reach, include => @inc );
    }

    my $entry = ($spec<entry> // '').Str;
    unless $entry.chars {
        return fallback('reach 配置缺 entry（precache.json 的 reach.entry）');
    }
    my $mode = ($spec<mode> // 'eval').Str;
    my $reku = ($spec<reku> // %env<PRECACHE_REKU> // 'reku').Str;
    my @argv = $reku.ends-with('.raku')
        ?? ($*EXECUTABLE.Str, $reku, 'reach', $entry, $cwd.absolute.Str,
            '--mode=' ~ $mode, '--json')
        !! ($reku, 'reach', $entry, $cwd.absolute.Str,
            '--mode=' ~ $mode, '--json');
    my $timeout = (%env<PRECACHE_REACH_TIMEOUT_S> // '180').Int;
    $timeout = 180 if $timeout <= 0;

    my %r = run-capture(@argv, $timeout);
    if %r<exit> != 0 {
        my $detail = (%r<err>.lines.first(*.chars) // '').trim;
        return fallback("reku reach 失败（exit {%r<exit>}）{$detail}");
    }
    my $j = try from-json(%r<out>);
    unless $j.defined && $j ~~ Hash && $j<reachable_modules> ~~ Array {
        return fallback('reku reach 输出不是可达集 JSON');
    }

    my $conf = ($j<confidence> // '').Str;
    my $unres = @($j<unresolved> // ()).elems;
    my %reach = %(
        entrypoint  => ($j<entrypoint> // '').Str,
        mode        => ($j<mode> // $mode).Str,
        reachable   => $j<reachable_modules>.elems,
        unreachable => @($j<unreachable_modules> // ()).elems,
        confidence  => $conf,
        unresolved  => $unres,
        digest      => ($j<content_digest> // '').Str,
    );

    # DESIGN §11.3：confidence 不是 certain → 一律按全量处理（退化）。
    unless $conf eq 'certain' {
        return fallback("Reku 数据置信度不足（confidence={$conf}, {$unres} 条动态 require 未解析）→ 已退化为全量", %reach);
    }
    %( modules => $j<reachable_modules>.map(*.Str).List,
       source => 'reku-reach', fallback => False, reason => '',
       reach => %reach, include => @inc );
}

#| 解析预加载清单（纯读：不写盘、不碰 daemon）。
our sub resolve(IO::Path:D $cwd = $*CWD, :%env = %*ENV --> Hash) is export {
    my $cfg = load-config($cwd);
    my @inc = include-dirs($cwd, $cfg, %env);

    my $env-pre = %env<PRECACHE_PRELOAD>;
    if $env-pre.defined && $env-pre.trim.chars {
        return %( modules => split-list($env-pre), source => 'env',
                  fallback => False, reason => '', reach => Nil, include => @inc );
    }
    if $cfg.defined {
        if $cfg<preload> ~~ Array {
            return %( modules => $cfg<preload>.map(*.Str).List, source => 'config',
                      fallback => False, reason => '', reach => Nil, include => @inc );
        }
        if $cfg<reach> ~~ Hash {
            return resolve-reach($cwd, $cfg, %env);
        }
    }
    %( modules => (), source => 'none', fallback => False, reason => '',
       reach => Nil, include => @inc );
}
