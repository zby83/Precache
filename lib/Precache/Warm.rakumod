# =============================================================================
# Precache::Warm —— P3 事件驱动预编译调度（MVP：项目扫描 → 依赖反向闭包 → 计划/执行预热）。
#
# 说明：
#   - MVP 内部做轻量 `use/require` 依赖扫描（后续可切到 Reku 依赖图/反向边）；
#   - 文件变化以内容 hash 判断；首次运行视为全部模块变更；
#   - 受影响闭包 = 变更模块 + 其反向依赖（传递）；按拓扑（依赖先）顺序预热；
#   - 任务状态写入 ~/.precache/warm-state.json（PRECACHE_HOME 可覆盖），供 status/doctor 查看；
#   - 串行执行（--max-jobs 预留），单个模块失败不阻断其他模块，失败模块不推进 hash 以便下次重试。
# =============================================================================
unit module Precache::Warm;

use JSON::Fast;
use nqp;
use Precache::Paths;
use Precache::Events;
use Precache::Watch;

my @PRAGMAS = <
    v6 v6.c v6.d v6.e lib experimental nqp strict warnings fatal variables
    newline trace worries soft MONKEY MONKEY-SEE-NO-EVAL MONKEY-TYPING
    Test NativeCall CORE
>;

sub is-pragma(Str:D $name --> Bool:D) {
    $name eq any(@PRAGMAS) || $name.starts-with('v6.');
}

#| 默认 warm 状态文件：<PRECACHE_HOME>/warm-state.json
our sub default-state-file(--> IO::Path:D) is export {
    precache-root.add('warm-state.json');
}

our sub find-reku-argv(--> List:D) is export {
    my Str $env = (%*ENV<PRECACHE_REKU> // '').Str;
    if $env.chars {
        return ($env.ends-with('.raku') ?? ($*EXECUTABLE.Str, $env) !! ($env,)).List;
    }
    my $sibling = $?FILE.IO.parent.parent.parent.parent.add('Reku').add('bin').add('reku.raku');
    if $sibling.e && $sibling.f {
        return ($*EXECUTABLE.Str, $sibling.Str);
    }
    return ().List;
}

#| 扫描项目 lib 下模块及依赖（优先 Reku deps 依赖图；不可用则回退内部 use/require 提取）。
our sub scan-project(Str:D $root, Bool :$use-reku = True --> Hash:D) is export {
    my IO::Path $root-io = $root.IO.absolute.IO;
    die "项目目录不存在：$root" unless $root-io.d;
    my IO::Path $lib = $root-io.add('lib');
    my IO::Path $scan-root = $lib.d ?? $lib !! $root-io;

    my @files;
    for $scan-root.dir(:test(/ '.' (rakumod|pm6) $/)) -> $e {
        next unless $e.f;
        @files.push($e);
    }
    # 递归（跳过 .precomp/.git）
    my sub walk(IO::Path $d) {
        for $d.dir -> $e {
            if $e.d {
                next if $e.basename eq any(<.precomp .git .hg .svn>);
                walk($e);
            }
            elsif $e.f && $e.extension.lc eq any(<rakumod pm6>) {
                @files.push($e);
            }
        }
    }
    walk($scan-root);

    # 去重（顶层 dir(:test) 与 walk 可能重叠）
    my %seen-path;
    my %modules;
    for @files -> $f {
        my Str $abs = $f.absolute.Str;
        next if %seen-path{$abs}++;
        my Str $rel = $f.relative($scan-root).Str.subst('\\', '/', :g);
        my Str $mod = $rel.subst(/\.(rakumod|pm6)$/, '').subst('/', '::', :g);
        my Str $text = try { $f.slurp(:enc<utf8>) } // '';
        my @deps;
        my %dep-seen;
        for $text.lines -> $line {
            my Str $l = $line.trim;
            next if $l.starts-with('#');
            if $l ~~ /^ ['use' | 'require'] \s+ (<[\w:]>+) / {
                my Str $dep = ~$0;
                next if is-pragma($dep);
                next if %dep-seen{$dep}++;
                @deps.push($dep);
            }
        }
        %modules{$mod} = %(
            module => $mod,
            file   => $abs,
            rel    => $rel,
            hash   => nqp::sha1($text).lc,
            deps   => @deps.List,
        );
    }

    # 依赖图增强：优先调 `reku deps <root> --json`（含 require ::("...") 等更完整提取）
    my Str $deps-source = 'internal';
    if $use-reku {
        my @reku = find-reku-argv().List;
        if @reku.elems {
            my @run-cmd = (@reku, 'deps', $root-io.Str, '--json').flat.List;
            my $proc = try { run |@run-cmd, :out, :err };
            if $proc.defined && $proc.exitcode == 0 {
                my Str $out = $proc.out.slurp(:close);
                try $proc.err.slurp(:close);
                my $j = try { from-json($out) };
                if $j.defined && $j ~~ Hash
                   && ($j<schema> // '') eq 'reku-deps-1'
                   && ($j<modules> // Empty) ~~ Hash {
                    my %rmods = %($j<modules>);
                    for %modules.keys -> $m {
                        my $rm = %rmods{$m};
                        if $rm ~~ Hash && ($rm<deps> // Empty) ~~ Positional {
                            %modules{$m}<deps> = @($rm<deps>).List;
                        }
                    }
                    $deps-source = 'reku';
                }
            }
        }
    }

    # 反向依赖（只保留项目内模块）
    my %rev;
    for %modules.kv -> $mod, $info {
        %rev{$mod} //= [];
        for @($info<deps>) -> $d {
            %rev{$d}.push($mod) if %modules{$d}:exists;
        }
    }
    for %rev.keys -> $k { %rev{$k} = %rev{$k}.unique.sort.List }

    %(
        root        => $root-io.Str,
        lib         => $scan-root.Str,
        modules     => %modules,
        reverse     => %rev,
        deps_source => $deps-source,
    );
}

#| 反向依赖闭包：changed 模块 + 所有（传递）依赖它们的模块。
our sub affected-closure(%graph, @changed --> List:D) is export {
    my %modules = %(%graph<modules>);
    my %rev = %(%graph<reverse> // %());
    my %affected;
    my @queue;
    for @changed -> $m {
        next unless $m.chars;
        if %modules{$m}:exists && !(%affected{$m}:exists) {
            %affected{$m} = True;
            @queue.push($m);
        }
    }
    while @queue.elems {
        my $cur = @queue.shift;
        for @(%rev{$cur} // ()) -> $dep {
            next if %affected{$dep}:exists;
            %affected{$dep} = True;
            @queue.push($dep);
        }
    }

    # 拓扑排序：被依赖者先（只对受影响子集内）
    my @order;
    my %vis;
    my sub visit(Str:D $m) {
        return if %vis{$m}:exists;
        %vis{$m} = True;
        for @(%modules{$m}<deps> // ()) -> $d {
            visit($d) if %affected{$d}:exists;
        }
        @order.push($m);
    }
    for %affected.keys.sort -> $m { visit($m) }
    @order.List;
}

sub load-state(Str:D $path --> Hash) {
    return %() unless $path.IO.e && $path.IO.f;
    my $j = try { from-json($path.IO.slurp(:enc<utf8>)) };
    $j.defined && $j ~~ Hash ?? $j.Hash !! %();
}

sub save-state(Str:D $path, Hash:D $state --> Nil) {
    my IO::Path $io = $path.IO;
    my $dir = $io.parent;
    $dir.mkdir unless $dir.e;
    $io.spurt(to-json($state, :sorted-keys), :enc('utf8'));
}

#| 计算变更模块（首次/root 变化/force-all → 全部模块）。
sub changed-modules(%graph, %prev, Bool :$force-all = False --> List:D) {
    my %modules = %(%graph<modules>);
    return %modules.keys.sort.List
      if $force-all
      || (%prev<root> // '') ne (%graph<root> // '')
      || !(%prev<files>:exists)
      || !(%prev<files> ~~ Hash)
      || !(%prev<files>).elems;
    my %old = %(%prev<files>);
    my @changed;
    for %modules.keys.sort -> $m {
        my $old-h = %old{$m}<hash> // '';
        @changed.push($m) unless $old-h eq %modules{$m}<hash>;
    }
    @changed.List;
}

#| 只生成计划（不执行、不改状态文件）。
our sub plan-warm(Str:D $root, Str:D :$state-file = '' --> Hash:D) is export {
    my Str $sf = $state-file.chars ?? $state-file !! default-state-file.Str;
    my %prev = load-state($sf);
    my %graph = scan-project($root);
    my @changed = changed-modules(%graph, %prev);
    my @affected = affected-closure(%graph, @changed);
    my %modules = %(%graph<modules>);
    %(
        schema     => 'precache-warm-1',
        kind       => 'plan',
        root       => %graph<root>,
        lib        => %graph<lib>,
        state_file => $sf,
        module_count => %modules.elems,
        changed    => @changed.List,
        affected   => @affected.List,
        modules    => %modules.map(-> $p {
            %( module => $p.key, file => $p.value<rel>, deps => $p.value<deps> )
        }).List,
    );
}

#| 执行一次预热（--dry-run 只计划不执行；失败模块不推进 hash）。
our sub run-warm(
    Str:D :$root = '.',
    Str:D :$state-file = '',
    Bool :$dry-run = False,
    Int :$timeout = 120,
    Bool :$force-all = False,
    --> Hash:D
) is export {
    my Str $sf = $state-file.chars ?? $state-file !! default-state-file.Str;
    my %prev = load-state($sf);
    my %graph = scan-project($root);
    my %modules = %(%graph<modules>);
    my @changed = changed-modules(%graph, %prev, :$force-all);
    my @affected = affected-closure(%graph, @changed);

    my @results;
    my Bool $all-ok = True;
    my Int $done = 0;
    my Int $failed = 0;
    my %new-files = %(%prev<files> // %()).Hash;   # 保留旧记录，稍后更新

    for @affected -> $mod {
        my %info = %modules{$mod};
        my Str $lib = %graph<lib>;
        if $dry-run {
            @results.push: %( module => $mod, status => 'planned', file => %info<rel> );
            next;
        }
        my $t0 = now;
        my $p = try { run $*EXECUTABLE.Str, "-I$lib", '-e', "use $mod;", :out, :err };
        my $run-err = $!;
        my Str $out-str = '';
        my Str $err-str = '';
        my Int $exit = -1;
        if $p.defined {
            $out-str = $p.out.slurp(:close);
            $err-str = $p.err.slurp(:close);
            $exit = $p.exitcode;
        }
        else {
            $err-str = $run-err.defined ?? $run-err.message.Str !! 'spawn failed';
        }
        my Bool $ok = $exit == 0;
        my $elapsed = ((now - $t0) * 1000).round(0.1);
        if $ok {
            $done++;
            %new-files{$mod} = %( file => %info<rel>, hash => %info<hash> );
        }
        else {
            $failed++;
            $all-ok = False;
        }
        @results.push: %(
            module   => $mod,
            status   => $ok ?? 'done' !! 'failed',
            file     => %info<rel>,
            exitcode => $exit,
            elapsed_ms => $elapsed,
            error    => $ok ?? '' !! $err-str.subst(/\s+/, ' ', :g).substr(0, 200),
        );
    }

    # 未受影响模块的 hash 同步到当前（含新发现但不在 affected 的情况）
    for %modules.kv -> $mod, $info {
        next if $dry-run;
        if !@affected.first({ $_ eq $mod }).defined {
            %new-files{$mod} = %( file => $info<rel>, hash => $info<hash> );
        }
    }
    for %new-files.keys -> $m {
        %new-files{$m}:delete unless %modules{$m}:exists;
    }

    my %state = %(
        schema      => 'precache-warm-1',
        root        => %graph<root>,
        lib         => %graph<lib>,
        updated_at  => DateTime.now.Str,
        generation  => ((%prev<generation> // 0).Int + 1),
        files       => ($dry-run ?? (%prev<files> // %()) !! %new-files),
        last_plan   => %(
            changed   => @changed.List,
            affected  => @affected.List,
            done      => $done,
            failed    => $failed,
            dry_run   => $dry-run,
        ),
        last_results => @results.List,
    );
    save-state($sf, %state) unless $dry-run;

    %(
        schema     => 'precache-warm-1',
        ok         => $all-ok,
        kind       => 'run',
        root       => %graph<root>,
        lib        => %graph<lib>,
        state_file => $sf,
        dry_run    => $dry-run,
        changed    => @changed.List,
        affected   => @affected.List,
        done       => $done,
        failed     => $failed,
        results    => @results.List,
        generation => %state<generation>,
    );
}

#| 轻量文件轮询指纹（mtime+size；不读文件内容，用于 daemon/watch 决定是否需要跑 hash 计划）。
our sub file-stamp(Str:D $root --> Hash:D) is export {
    my IO::Path $root-io = $root.IO.absolute.IO;
    die "项目目录不存在：$root" unless $root-io.d;
    my IO::Path $lib = $root-io.add('lib');
    my IO::Path $scan-root = $lib.d ?? $lib !! $root-io;
    my %files;
    my sub walk(IO::Path $d) {
        for $d.dir -> $e {
            if $e.d {
                next if $e.basename eq any(<.precomp .git .hg .svn>);
                walk($e);
            }
            elsif $e.f && $e.extension.lc eq any(<rakumod pm6>) {
                my Str $rel = $e.relative($scan-root).Str.subst('\\', '/', :g);
                my Str $mod = $rel.subst(/\.(rakumod|pm6)$/, '').subst('/', '::', :g);
                %files{$mod} = %(
                    file  => $rel,
                    mtime => $e.modified.Str,
                    size  => $e.s,
                );
            }
        }
    }
    walk($scan-root);
    %( root => $root-io.Str, lib => $scan-root.Str, files => %files );
}

#| 比较两个 file-stamp：返回新增/修改/删除的模块名列表。
our sub stamp-diff(%a, %b --> List:D) is export {
    my %fa = %(%a<files> // %());
    my %fb = %(%b<files> // %());
    my @changed;
    for %fb.keys.sort -> $m {
        my $an = %fa{$m};
        my $bn = %fb{$m};
        if !$an.defined || ($an<mtime> // '') ne ($bn<mtime> // '') || ($an<size> // -1) != ($bn<size> // -2) {
            @changed.push($m);
        }
    }
    for %fa.keys.sort -> $m {
        @changed.push($m) unless (%fb{$m}:exists);
    }
    @changed.unique.sort.List;
}

#| 合并指纹：模块文件（mtime+size）+ 外部事件源（git/lockfile/RakuPM/runtime）。
our sub source-stamp(
    Str:D :$root = '.',
    Str:D :$runtime-version = '',
    Str:D :$rakupm-home = '',
    Bool :$events = True,
    --> Hash:D
) is export {
    my %stamp = file-stamp($root);
    my %ev = $events
        ?? event-stamps(:$root, :$runtime-version, :$rakupm-home)
        !! %( schema => 'precache-events-1', sources => %() );
    %stamp<events> = %ev<sources> // %();
    %stamp<events_schema> = %ev<schema> // 'precache-events-1';
    %stamp;
}

#| 比较两个 source-stamp：模块变化 + 外部事件源变化（reason/source/before/after）。
our sub source-diff(%a, %b --> Hash:D) is export {
    my @modules = stamp-diff(%a, %b);
    my %ev-a = %( schema => 'precache-events-1', sources => %(%a<events> // %()) );
    my %ev-b = %( schema => 'precache-events-1', sources => %(%b<events> // %()) );
    my %ed = event-diff(%ev-a, %ev-b);
    my @event-changes = @(%ed<changed> // ());
    my @event-reasons = @(%ed<reasons> // ());
    %(
        modules       => @modules.List,
        event_changes => @event-changes.List,
        event_reasons => @event-reasons.List,
        event_count   => %ed<count>.Int,
        changed       => (@modules.elems > 0 || %ed<count>.Int > 0),
    );
}

#| 文件轮询循环（去抖 + 变化才触发 run-warm；max-ticks>0 用于测试/有限轮询）。
#| events=True 时同时消费 Precache::Events 的外部事件源（git/lockfile/RakuPM/runtime）；
#| runtime 版本变化会 force-all 重热全部模块。
our sub watch-warm(
    Str:D :$root = '.',
    Str:D :$state-file = '',
    Int :$interval = 2,
    Int :$debounce = 1,
    Int :$max-ticks = 0,
    Bool :$dry-run = False,
    Int :$timeout = 120,
    Bool :$events = True,
    Str:D :$runtime-version = '',
    Str:D :$rakupm-home = '',
    Callable :$on-event,
    --> Hash:D
) is export {
    my %prev-stamp;
    my Int $ticks = 0;
    my Int $runs = 0;
    my @events;
    loop {
        $ticks++;
        my %stamp = source-stamp(:$root, :$runtime-version, :$rakupm-home, :$events);
        my @diff;
        my @event-changes;
        my @event-reasons;
        if %prev-stamp.elems {
            my %sd = source-diff(%prev-stamp, %stamp);
            @diff = @(%sd<modules>);
            @event-changes = @(%sd<event_changes>);
            @event-reasons = @(%sd<event_reasons>);
        }
        else {
            @diff = %stamp<files>.keys.sort.List;
        }
        if @diff.elems || @event-changes.elems {
            sleep $debounce if $debounce > 0;   # 合并短时间内的连续编辑
            my %stamp2 = source-stamp(:$root, :$runtime-version, :$rakupm-home, :$events);
            %prev-stamp = %stamp2;
            my @changed = @diff;
            my Bool $force-all = @event-reasons.grep({ $_ eq 'runtime_version_changed' }).elems > 0;
            my $res = run-warm(:$root, :$state-file, :$dry-run, :$timeout, :$force-all);
            $runs++;
            my Str $trigger = (@changed.elems && @event-changes.elems)
                ?? 'both' !! (@event-changes.elems ?? 'events' !! 'files');
            my %ev = %(
                tick => $ticks, stamp_changed => @changed.List,
                event_changes => @event-changes.List,
                event_reasons => @event-reasons.List,
                trigger => $trigger,
                ok => $res<ok>, done => $res<done>, failed => $res<failed>,
                changed => $res<changed>, affected => $res<affected>,
                generation => $res<generation>,
            );
            @events.push(%ev);
            $on-event.(%ev) if $on-event.defined;
        }
        else {
            %prev-stamp = %stamp;
        }
        last if $max-ticks > 0 && $ticks >= $max-ticks;
        sleep $interval if $interval > 0;
    }
    %(
        schema => 'precache-warm-1',
        kind   => 'watch',
        root   => $root,
        ticks  => $ticks,
        runs   => $runs,
        events_enabled => $events,
        events => @events.List,
    );
}

#| 读取 warm 状态摘要。
our sub warm-status(Str:D :$state-file = '' --> Hash:D) is export {
    my Str $sf = $state-file.chars ?? $state-file !! default-state-file.Str;
    my %st = load-state($sf);
    return %( schema => 'precache-warm-1', kind => 'status', exists => False, state_file => $sf )
      unless %st.elems;
    %(
        schema     => 'precache-warm-1',
        kind       => 'status',
        exists     => True,
        state_file => $sf,
        root       => %st<root>,
        lib        => %st<lib>,
        updated_at => %st<updated_at>,
        generation => (%st<generation> // 0).Int,
        file_count => (%st<files> // %()).elems,
        last_plan  => %st<last_plan>,
        last_results => %st<last_results> // [],
    );
}
