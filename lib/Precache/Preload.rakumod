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
use Precache::Manifest;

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

#| 解析 reku 命令：.raku → 当前解释器；裸命令在 PATH 上按平台后缀查找；
#| raku-pm 的 .bat/.ps1 启动器尽量解析出它包装的 .raku 源脚本直接跑
#| （Windows 下 Proc::Async 不能直接 spawn 无扩展名/仅 .ps1 的命令）。
my sub reku-command(Str $raw --> List) {
    my Str $name = $raw.trim;
    my Str $found = '';
    if $name.ends-with('.raku') {
        return ($*EXECUTABLE.Str, $name).List;
    }
    my Bool $has-dir = $name.contains('/') || $name.contains('\\');
    if !$has-dir {
        my @exts = $*DISTRO.is-win
            ?? < .exe .bat .cmd .ps1 '' >
            !! < '' >;
        my Str $sep = $*DISTRO.is-win ?? ';' !! ':';
        my Str $path = (%*ENV<PATH> // %*ENV<Path> // %*ENV<path> // '').Str;
        my @dirs = $path.split($sep).grep(*.chars);
        my Bool $hit = False;
        for @dirs -> $d {
            last if $hit;
            for @exts -> $ext {
                my $p = $d.IO.add($name ~ $ext);
                if $p.f { $found = $p.absolute.Str; $hit = True; last }
            }
        }
        $found = $name unless $found.chars;
    }
    else {
        $found = $name;
    }
    my $ext = ($found.IO.extension // '').lc;
    if $ext eq 'bat' || $ext eq 'cmd' || $ext eq 'ps1' {
        my $txt = '';
        try { $txt = $found.IO.slurp(:enc('utf8')) } if $found.IO.f;
        if $txt.chars {
            for $txt.lines -> $line {
                next unless $line.contains('raku ') || $line.contains('& raku');
                if $line ~~ /(<-[ " ' \t ]>+) '.raku'/ {
                    my $cand = ~$0;
                    $cand ~= '.raku' unless $cand.ends-with('.raku');
                    return ($*EXECUTABLE.Str, $cand).List if $cand.IO.f;
                }
            }
        }
        return $ext eq 'ps1'
            ?? ('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $found).List
            !! ('cmd.exe', '/d', '/c', $found).List;
    }
    if $ext eq 'exe' {
        return ($found,).List;
    }
    # 无扩展名：shebang 指向 raku 时用当前解释器
    my $first = '';
    try {
        my $fh = $found.IO.open(:bin);
        my $head = $fh.read(128);
        $fh.close;
        my $t = try { $head.decode('utf-8') } // '';
        $first = $t.lines[0] // '';
    }
    if $first.starts-with('#!') && ($first.contains('raku') || $first.contains('perl6')) {
        return ($*EXECUTABLE.Str, $found).List;
    }
    ($found,).List;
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
    my @reku-cmd = reku-command($reku);
    my @argv = (|@reku-cmd, 'reach', $entry, $cwd.absolute.Str,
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

    # 4) RakuPM 预编译包 manifest 来源（fallback/补充；环境或 precache.json 未显式给清单时）
    my $mraw = '';
    if %env<PRECACHE_MANIFEST>.defined && %env<PRECACHE_MANIFEST>.trim.chars {
        $mraw = %env<PRECACHE_MANIFEST>.trim;
    }
    elsif $cfg.defined {
        for ($cfg<manifest>, ($cfg<precache> ~~ Hash ?? $cfg<precache><manifest> !! Nil),
             ($cfg<raku-pm> ~~ Hash ?? $cfg<raku-pm><manifest> !! Nil)) -> $cand {
            if $cand.defined && $cand.Str.trim.chars {
                $mraw = $cand.Str.trim;
                last;
            }
        }
    }
    if $mraw.chars {
        my IO::Path $mp = $mraw.IO;
        $mp = $cwd.add($mraw).absolute.IO unless $mp.is-absolute;
        my %v = validate-manifest-file($mp);
        if %v<ok> {
            my @mods = @(%v<preload> // ()).List;
            if !@mods.elems {
                @mods = %(%v<provides> // %()).keys.sort.List;
            }
            my @minc = @(%v<include> // ()).map(*.Str).List;
            my @all-inc = (|@minc, |@inc).unique.List;
            return %( modules => @mods.List, source => 'raku-pm-manifest',
                      fallback => False, reason => '', reach => Nil, include => @all-inc,
                      manifest => %v<summary>, manifest-code => 'ok',
                      bundle_id => %v<bundle_id> );
        }
        return %( modules => (), source => 'raku-pm-manifest',
                  fallback => True,
                  reason => "RakuPM manifest 无效（{%v<code>}：{%v<reason>}）→ 退化为全量直跑",
                  reach => Nil, include => @inc,
                  manifest => Nil, manifest-code => (%v<code> // 'invalid'),
                  bundle_id => (%v<bundle_id> // '') );
    }

    %( modules => (), source => 'none', fallback => False, reason => '',
       reach => Nil, include => @inc );
}
