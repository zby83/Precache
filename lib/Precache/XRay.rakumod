# =============================================================================
# Precache::XRay —— 预编译 X-Ray（P2）：解释启动/预编译发生了什么。
#
# 输入（至少一个，可组合）：
#   --module-log=FILE      RAKUDO_MODULE_DEBUG=1 的日志（内部解析 precomp 事件）
#   --startup-json=FILE    预先产出的 Prof startup JSON（schema prof-json-1）
#   --compile-profile=FILE 编译 profile（.sql/.db），通过外部 prof CLI 转 JSON
#
# 输出 schema：precache-xray-1（仅依赖 JSON::Fast，不硬依赖 Prof / DB::SQLite）。
# =============================================================================
unit module Precache::XRay;

use JSON::Fast;

#| 解析 RAKUDO_MODULE_DEBUG=1 日志中的 precomp 事件（与 Prof::Startup 同口径）。
our sub parse-module-log(Str:D $path --> Hash:D) is export {
    my @lines = $path.IO.lines.List;
    my @events;
    my Int $i = 0;
    while $i < @lines.elems {
        my Str $l = @lines[$i];
        if $l.contains('Loading precompiled') {
            my Str $next = ($i + 1 < @lines.elems) ?? @lines[$i + 1].trim !! '';
            if $next.chars && !$next.contains('RMD:') {
                @events.push: %( type => 'load-precompiled', path => $next );
                $i += 2;
                next;
            }
            @events.push: %( type => 'load-precompiled', path => '' );
            $i++;
            next;
        }
        if $l ~~ /'Precompiling' \s+ (\S+)/ {
            @events.push: %( type => 'precompile', path => ~$0 );
        }
        elsif $l ~~ /'try-load source at' \s+ (\S+)/ {
            @events.push: %( type => 'try-load', path => ~$0 );
        }
        $i++;
    }
    my %counts;
    for @events -> $ev {
        my Str $t = $ev<type>;
        %counts{$t} = (%counts{$t} // 0) + 1;
    }
    %( events => @events.List, counts => %counts );
}

sub top-paths(@events, Str:D $type, Int:D $limit = 10 --> List:D) {
    my %c;
    for @events -> $e {
        next unless ($e<type> // '') eq $type;
        my Str $p = ($e<path> // '').Str;
        %c{$p} = (%c{$p} // 0) + 1 if $p.chars;
    }
    my @items = %c.map(-> $p { %( path => $p.key, count => $p.value ) });
    @items = @items.sort({ $^b<count> <=> $^a<count> }).List;
    @items.elems > $limit ?? @items[0 ..^ $limit].List !! @items.List;
}

sub find-prof-argv(--> List:D) {
    my Str $env = (%*ENV<PRECACHE_PROF> // '').Str;
    if $env.chars {
        return $env.ends-with('.raku') ?? ($*EXECUTABLE.Str, $env) !! ($env,);
    }
    # 同机兄弟项目：<parent-of-Precache>/Prof/bin/prof
    my $sibling = $?FILE.IO.parent.parent.parent.parent.add('Prof').add('bin').add('prof');
    if $sibling.e && $sibling.f {
        return ($*EXECUTABLE.Str, $sibling.Str);
    }
    # PATH 上的 prof（若可执行）
    my $p = try { run 'prof', '--version', :out, :err };
    if $p.defined && $p.exitcode == 0 {
        try $p.out.slurp(:close); try $p.err.slurp(:close);
        return ('prof',);
    }
    return ().List;
}

#| 生成 X-Ray 报告 Hash。
our sub xray-report(
    Str:D :$module-log = '',
    Str:D :$compile-profile = '',
    Str:D :$startup-json = '',
    Str:D :$prof = '',
    --> Hash:D
) is export {
    die 'xray 至少需要一个输入：--module-log / --startup-json / --compile-profile'
      unless $module-log.chars || $compile-profile.chars || $startup-json.chars;

    my %report = %(
        schema   => 'precache-xray-1',
        kind     => 'precomp-xray',
        inputs   => %(
            module_log      => $module-log,
            compile_profile => $compile-profile,
            startup_json    => $startup-json,
        ),
        module_log => %(),
        compile    => %(),
        hints      => [],
    );
    my @hints;

    if $module-log.chars {
        die "module log 不存在：$module-log" unless $module-log.IO.e && $module-log.IO.f;
        my %log = parse-module-log($module-log);
        my @events = @(%log<events>);
        my %counts = %(%log<counts>);
        %report<module_log> = %(
            path           => $module-log,
            counts         => %counts,
            events         => @events.List,
            top_try_load   => top-paths(@events, 'try-load'),
            top_precompile => top-paths(@events, 'precompile'),
        );
        if (%counts<precompile> // 0) > 0 {
            @hints.push: "模块日志显示现场 precompile {(%counts<precompile>)} 次：可考虑 install 期预热（warmup）或预编译快照";
        }
        if (%counts<load-precompiled> // 0) == 0 && (%counts<try-load> // 0) > 0 {
            @hints.push: '有 try-load 但无 Loading precompiled：命中率偏低，检查 .precomp 路径/版本/内容摘要';
        }
        elsif (%counts<load-precompiled> // 0) > 0 && (%counts<precompile> // 0) > 0 {
            @hints.push: '同时存在命中与重编：多为部分模块内容/路径变更，可对比两次 module log 定位源文件';
        }
        elsif (%counts<load-precompiled> // 0) > 0 {
            @hints.push: '模块加载全部走 Loading precompiled：precomp 缓存健康';
        }
    }

    my $startup;
    if $startup-json.chars {
        die "startup JSON 不存在：$startup-json" unless $startup-json.IO.e && $startup-json.IO.f;
        my $j = try { from-json($startup-json.IO.slurp(:enc<utf8>)) };
        die "startup JSON 解析失败：$startup-json" unless $j.defined && $j ~~ Hash;
        $startup = $j;
        %report<startup_json> = %(
            path   => $startup-json,
            schema => ($j<schema> // ''),
            kind   => ($j<kind> // ''),
        );
    }
    elsif $compile-profile.chars {
        die "compile profile 不存在：$compile-profile" unless $compile-profile.IO.e && $compile-profile.IO.f;
        my @prof-argv = $prof.chars
            ?? ($prof.ends-with('.raku') ?? ($*EXECUTABLE.Str, $prof) !! ($prof,))
            !! find-prof-argv().List;
        die '找不到 prof CLI：用 --prof=... 指定或先安装 Prof（也可用 --startup-json 传入预生成 JSON）'
          unless @prof-argv.elems;
        my @run-cmd = (@prof-argv, 'startup', $compile-profile, '--json').flat.List;
        my $p = run |@run-cmd, :out, :err;
        my Str $out = $p.out.slurp(:close);
        my Str $err = $p.err.slurp(:close);
        die "prof startup 失败（exit {$p.exitcode}）：{$err.trim}" unless $p.exitcode == 0;
        my $j = try { from-json($out) };
        die 'prof startup 输出不是 JSON' unless $j.defined && $j ~~ Hash;
        $startup = $j;
    }

    if $startup.defined {
        my $c = $startup<compile> // %();
        my @top = @($startup<compile><top> // ());
        my @top-lite = @top.map(-> $r {
            %(
                name         => ($r<name> // '').Str,
                file         => ($r<file> // '').Str,
                line         => ($r<line> // 0).Int,
                exclusive-us => ($r<exclusive-us> // 0).Int,
                inclusive-us => ($r<inclusive-us> // 0).Int,
            );
        });
        %report<compile> = %(
            total-time-us => ($c<total-time-us> // 0).Int,
            spesh-time-us => ($c<spesh-time-us> // 0).Int,
            routines      => ($c<routines> // 0).Int,
            top           => @top-lite.List,
        );
        if ($c<total-time-us> // 0).Int > 0 {
            @hints.push: '编译 profile 已分解阶段耗时；Top 列表中 <dependencies+deserialize> / CORE.setting 占比高说明启动主要花在反序列化（Precache 常驻摊销的主目标）';
        }
    }

    %report<hints> = @hints.List;
    %report;
}

#| 文本报告行。
our sub format-report(%report --> List:D) is export {
    my @lines;
    @lines.push: 'Precache X-Ray (precomp)';
    my %ml = %(%report<module_log> // %());
    if %ml.elems {
        my %c = %(%ml<counts> // %());
        @lines.push: "module log: {%ml<path>}";
        @lines.push: "  load-precompiled=" ~ (%c<load-precompiled> // 0)
            ~ " precompile=" ~ (%c<precompile> // 0)
            ~ " try-load=" ~ (%c<try-load> // 0);
        my @tt = @(%ml<top_try_load> // ());
        @lines.push: '  top try-load: ' ~ @tt.map(-> $e { $e<path> ~ ' x' ~ $e<count> }).join(', ') if @tt.elems;
        my @tp = @(%ml<top_precompile> // ());
        @lines.push: '  top precompile: ' ~ @tp.map(-> $e { $e<path> ~ ' x' ~ $e<count> }).join(', ') if @tp.elems;
    }
    my %cp = %(%report<compile> // %());
    if %cp.elems {
        @lines.push: 'compile profile: total=' ~ sprintf('%.2f', (%cp<total-time-us> // 0) / 1000)
            ~ "ms spesh=" ~ sprintf('%.2f', (%cp<spesh-time-us> // 0) / 1000)
            ~ "ms routines={%cp<routines>}";
        for @(%cp<top> // ()) -> $r {
            @lines.push: sprintf('  %8.2fms  %-28s %s', ($r<exclusive-us> // 0) / 1000,
                $r<name>, $r<file> ~ ':' ~ $r<line>);
        }
    }
    my @hints = @(%report<hints> // ());
    if @hints.elems {
        @lines.push: 'hints:';
        @lines.push: "  - $_" for @hints;
    }
    @lines.List;
}

#| 两次 X-Ray 报告的差分（P2 余项：diff 视图）。
#| 只比较计数/路径集合/提示/编译耗时，不改变输入报告。
our sub diff-reports(%a, %b --> Hash:D) is export {
    die 'diff: 左侧不是 precache-xray-1 报告' unless (%a<schema> // '') eq 'precache-xray-1';
    die 'diff: 右侧不是 precache-xray-1 报告' unless (%b<schema> // '') eq 'precache-xray-1';

    my %mla = %(%a<module_log> // %());
    my %mlb = %(%b<module_log> // %());
    my %ca = %(%mla<counts> // %());
    my %cb = %(%mlb<counts> // %());
    my %count-key-set;
    %count-key-set{$_} = True for %ca.keys;
    %count-key-set{$_} = True for %cb.keys;
    my @count-keys = %count-key-set.keys.List.sort;
    my %counts;
    for @count-keys -> $k {
        my Int $x = (%ca{$k} // 0).Int;
        my Int $y = (%cb{$k} // 0).Int;
        %counts{$k} = %( before => $x, after => $y, delta => $y - $x );
    }

    my sub path-map(@events, Str:D $type) {
        my %m;
        for @events -> $e {
            next unless ($e<type> // '') eq $type;
            my Str $p = ($e<path> // '').Str;
            %m{$p} = (%m{$p} // 0) + 1 if $p.chars;
        }
        %m;
    }
    my %pa-try = path-map(@(%mla<events> // ()), 'try-load');
    my %pb-try = path-map(@(%mlb<events> // ()), 'try-load');
    my %pa-pre = path-map(@(%mla<events> // ()), 'precompile');
    my %pb-pre = path-map(@(%mlb<events> // ()), 'precompile');

    my sub maps-diff(%x, %y) {
        my @added = %y.keys.grep({ %x{$_}:!exists }).sort.map(-> $p { %( path => $p, count => %y{$p} ) });
        my @removed = %x.keys.grep({ %y{$_}:!exists }).sort.map(-> $p { %( path => $p, count => %x{$p} ) });
        my @changed;
        for %y.keys.sort -> $p {
            next unless %x{$p}:exists;
            my Int $before = %x{$p}.Int;
            my Int $after = %y{$p}.Int;
            @changed.push: %( path => $p, before => $before, after => $after, delta => $after - $before ) if $before != $after;
        }
        %( added => @added.List, removed => @removed.List, changed => @changed.List );
    }

    my @ha = @(%a<hints> // ()).map(*.Str);
    my @hb = @(%b<hints> // ()).map(*.Str);
    my @hints-added = @hb.grep({ $_ ∉ @ha }).List;
    my @hints-removed = @ha.grep({ $_ ∉ @hb }).List;

    my %cmpa = %(%a<compile> // %());
    my %cmpb = %(%b<compile> // %());
    my Int $cta = (%cmpa<total-time-us> // 0).Int;
    my Int $ctb = (%cmpb<total-time-us> // 0).Int;
    my Int $cra = (%cmpa<routines> // 0).Int;
    my Int $crb = (%cmpb<routines> // 0).Int;
    my Bool $has-compile = %cmpa.elems > 0 || %cmpb.elems > 0;

    my Int $try-delta = (%counts<try-load><delta> // 0).Int;
    my Int $pre-delta = (%counts<precompile><delta> // 0).Int;
    my Int $load-delta = (%counts<load-precompiled><delta> // 0).Int;
    my Str $verdict =
        ($pre-delta > 0 || $try-delta > 0) ?? 'regressed'
        !! ($pre-delta < 0 || $load-delta > 0) ?? 'improved'
        !! 'unchanged';

    my %diff = %(
        schema       => 'precache-xray-diff-1',
        kind         => 'xray-diff',
        ok           => True,
        inputs       => %(
            before => %( module_log => (%mla<path> // ''), hints => @ha.elems ),
            after  => %( module_log => (%mlb<path> // ''), hints => @hb.elems ),
        ),
        counts       => %counts,
        top_try_load => maps-diff(%pa-try, %pb-try),
        top_precompile => maps-diff(%pa-pre, %pb-pre),
        hints        => %( added => @hints-added, removed => @hints-removed ),
        compile      => %(
            present      => $has-compile,
            total_before_us => $cta,
            total_after_us  => $ctb,
            total_delta_us  => $ctb - $cta,
            routines_before => $cra,
            routines_after  => $crb,
            routines_delta  => $crb - $cra,
        ),
        summary      => %(
            verdict    => $verdict,
            precompile_delta => $pre-delta,
            try_load_delta   => $try-delta,
            load_precompiled_delta => $load-delta,
            hints_added   => @hints-added.elems,
            hints_removed => @hints-removed.elems,
        ),
    );
    %diff;
}

#| diff 文本视图。
our sub format-diff(%d --> List:D) is export {
    my @lines;
    @lines.push: 'Precache X-Ray diff';
    my %c = %(%d<counts> // %());
    for ('load-precompiled', 'precompile', 'try-load') -> $k {
        next unless %c{$k}:exists;
        my %x = %c{$k};
        my Int $delta = %x<delta>.Int;
        my Str $sign = $delta > 0 ?? "+{$delta}" !! $delta.Str;
        @lines.push: sprintf('  %-16s %d -> %d  (%s)%s', $k, %x<before>, %x<after>, $sign,
            ($k eq 'precompile' && $delta > 0) ?? '  <-- 重编增加' !! '');
    }
    my %s = %(%d<summary> // %());
    @lines.push: 'verdict: ' ~ (%s<verdict> // 'unchanged');
    my %pt = %(%d<top_try_load> // %());
    for @(%pt<added> // ()) -> %e { @lines.push: '  try-load added:   ' ~ %e<path> ~ ' x' ~ %e<count> }
    for @(%pt<removed> // ()) -> %e { @lines.push: '  try-load removed: ' ~ %e<path> ~ ' x' ~ %e<count> }
    for @(%pt<changed> // ()) -> %e { @lines.push: '  try-load changed: ' ~ %e<path> ~ ' ' ~ %e<before> ~ ' -> ' ~ %e<after> }
    my %pp = %(%d<top_precompile> // %());
    for @(%pp<added> // ()) -> %e { @lines.push: '  precompile added: ' ~ %e<path> ~ ' x' ~ %e<count> }
    for @(%pp<removed> // ()) -> %e { @lines.push: '  precompile removed: ' ~ %e<path> ~ ' x' ~ %e<count> }
    for @(%pp<changed> // ()) -> %e { @lines.push: '  precompile changed: ' ~ %e<path> ~ ' ' ~ %e<before> ~ ' -> ' ~ %e<after> }
    my %h = %(%d<hints> // %());
    for @(%h<added> // ()) { @lines.push: "  hint +: $_" }
    for @(%h<removed> // ()) { @lines.push: "  hint -: $_" }
    my %cp = %(%d<compile> // %());
    if %cp<present> {
        @lines.push: sprintf('compile: total %.2fms -> %.2fms (%+.2fms), routines %d -> %d',
            %cp<total_before_us>.Int / 1000, %cp<total_after_us>.Int / 1000,
            %cp<total_delta_us>.Int / 1000, %cp<routines_before>.Int, %cp<routines_after>.Int);
    }
    @lines.List;
}
