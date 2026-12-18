# =============================================================================
# Precache::Suggest —— P4：消费 Reku `reach --profile-suggest` 生成
# Precache profile/preload 建议、重模块诊断与 META6 草稿。
#
# 约束：
#   - 不硬依赖 Reku：找不到/执行失败/输出不合法时返回 ok=False + 清楚原因；
#   - 静态分析只作建议，不自动改 META6；confidence != certain 时仅草稿；
#   - 输出 schema=precache-suggest-1，JSON 契约稳定、按 key 排序输出由 CLI 负责。
# =============================================================================
unit module Precache::Suggest;

use JSON::Fast;
use Precache::Warm;

sub norm-rel(Str:D $s --> Str:D) {
    $s.subst('\\', '/', :g).subst(/^ '.' \//, '');
}

sub entry-rel(IO::Path:D $root, Str:D $entry --> Str:D) {
    my $io = $entry.IO.is-absolute ?? $entry.IO.absolute.IO !! $root.add($entry).absolute.IO;
    my $rel = try { $io.relative($root.absolute.IO) };
    return norm-rel($rel.Str) if $rel.defined && !$rel.Str.starts-with('..');
    norm-rel($entry);
}

#| 读取 META6.json 的 bin 源路径（相对根）；缺失/损坏返回空列表。
our sub meta6-bin-entries(Str:D :$root = '.' --> List:D) is export {
    my IO::Path $root-io = $root.IO.absolute.IO;
    my $mf = $root-io.add('META6.json');
    return ().List unless $mf.e && $mf.f;
    my $m = try { from-json($mf.slurp(:enc<utf8>)) };
    return ().List unless $m.defined && $m ~~ Hash;
    my $bin = $m<bin>;
    my @raw = $bin ~~ Positional ?? @($bin).List
        !! ($bin ~~ Str && $bin.chars) ?? ($bin,).List
        !! ().List;
    @raw.map({ norm-rel($_.Str) }).grep(*.chars).unique.List;
}

#| META6.json provides 的文件路径（values）与 bin 源路径合集，用于判断 entry 合法性。
sub meta6-entries(IO::Path:D $root --> Hash:D) {
    my %provides;
    my $mf = $root.add('META6.json');
    if $mf.e && $mf.f {
        my $m = try { from-json($mf.slurp(:enc<utf8>)) };
        if $m.defined && $m ~~ Hash && ($m<provides> // Nil) ~~ Hash {
            for %($m<provides>).values -> $v {
                %provides{norm-rel($v.Str)} = True if ($v // '') ~~ Str;
            }
        }
    }
    my @bins = meta6-bin-entries(:root($root.Str));
    %( provides => %provides, bins => @bins.List );
}

sub resolve-reku(Str:D $explicit --> List:D) {
    if $explicit.chars {
        my Str $e = $explicit;
        return $e.ends-with('.raku') ?? ($*EXECUTABLE.Str, $e).List !! ($e,).List;
    }
    Precache::Warm::find-reku-argv().List;
}

sub first-line(Str:D $s --> Str:D) {
    my $l = $s.lines.first(*.trim.chars);
    $l.defined ?? $l.trim !! '';
}

my sub fail-result(Str:D $msg, :@entries = (), :@warnings = () --> Hash) {
    %(
        schema   => 'precache-suggest-1',
        ok       => False,
        kind     => 'profile-suggest',
        error    => $msg,
        entries  => @entries.List,
        warnings => @warnings.List,
    );
}

#| 核心入口：对多个入口（argv 形态）调用 Reku profile-suggest 并合并建议。
our sub suggest-profile(
    Str:D :$root = '.',
    :@entries,
    Str:D :$mode = 'eval',
    Str:D :$reku = '',
    Int:D :$limit = 10,
    --> Hash:D
) is export {
    my IO::Path $root-io = $root.IO.absolute.IO;
    return fail-result("项目目录不存在：$root") unless $root-io.d;

    my @wanted = @entries.map(*.Str).grep(*.chars).List;
    @wanted = meta6-bin-entries(:root($root-io.Str)).List unless @wanted.elems;
    @wanted = @wanted.unique.List;
    return fail-result('没有入口：请用 --entry=FILE 指定，或在 META6.json 的 bin 中声明入口')
      unless @wanted.elems;

    my @reku = resolve-reku($reku);
    unless @reku.elems {
        return fail-result('未找到 Reku（可设置 PRECACHE_REKU 或把 Reku 放在兄弟目录；Precache 不硬依赖 Reku）');
    }

    my @entry-results;
    my @warnings;
    for @wanted -> Str $raw-entry {
        my Str $rel = entry-rel($root-io, $raw-entry);
        my IO::Path $entry-io = $root-io.add($rel);
        unless $entry-io.e && $entry-io.f {
            @entry-results.push: %( entry => $rel, ok => False, error => "入口文件不存在：{$rel}" );
            next;
        }
        my @run-cmd = (@reku, 'reach', $rel, $root-io.Str, '--profile-suggest',
                       '--limit=1000', '--mode=' ~ $mode, '--json').flat.List;
        my $proc = try { run |@run-cmd, :out, :err };
        if !$proc.defined {
            @entry-results.push: %( entry => $rel, ok => False, error => '无法启动 Reku 子进程' );
            next;
        }
        my Str $out = try { $proc.out.slurp(:close) } // '';
        my Str $err = try { $proc.err.slurp(:close) } // '';
        if $proc.exitcode != 0 {
            my Str $detail = first-line($err) || first-line($out) || "exitcode {$proc.exitcode}";
            @entry-results.push: %( entry => $rel, ok => False, error => "Reku 失败：{$detail}" );
            next;
        }
        my $j = try { from-json($out) };
        unless $j.defined && $j ~~ Hash && ($j<schema> // '') eq 'reku-profile-suggest-1' && ($j<ok> // False) {
            my Str $detail = first-line($err) || '输出不是合法的 reku-profile-suggest-1 JSON';
            @entry-results.push: %( entry => $rel, ok => False, error => $detail );
            next;
        }
        @entry-results.push: %(
            entry                => $rel,
            ok                   => True,
            confidence           => ($j<confidence> // '').Str,
            preload              => @($j<preload> // ()).map(*.Str).List,
            eager_reachable_modules => @($j<eager_reachable_modules> // @($j<preload> // ())).map(*.Str).List,
            lazy_reachable_modules  => @($j<lazy_reachable_modules> // ()).map(*.Str).List,
            lazy_requires        => @($j<lazy_requires> // ()).map({ %($_).Hash }).List,
            reachable_modules    => @($j<reachable_modules> // ()).map(*.Str).List,
            unreachable_modules  => @($j<unreachable_modules> // ()).map(*.Str).List,
            compile_time_effects => @($j<compile_time_effects> // ()).map({ %($_).Hash }).List,
            unresolved           => @($j<unresolved> // ()).map({ %($_).Hash }).List,
            heavy_modules        => @($j<heavy_modules> // ()).map({ %($_).Hash }).List,
            module_summary       => %($j<module_summary> // %()).Hash,
            warnings             => @($j<warnings> // ()).map(*.Str).List,
        );
    }

    my @ok-entries = @entry-results.grep({ ($_<ok> // False) }).List;
    unless @ok-entries.elems {
        my $bad = @entry-results.first({ ($_<error> // '').chars });
        my Str $first-err = ($bad.defined ?? ($bad<error> // '全部入口失败').Str !! '全部入口失败');
        return fail-result("所有入口分析失败：{$first-err}", :entries(@entry-results));
    }

    # ---- 合并闭包：shared（交集）用于默认 preload；union 保留全部可达 ----
    my %occurs;
    for @ok-entries -> %e {
        my %in-this;
        for @(%e<preload> // ()) -> $m {
            my Str $s = $m.Str;
            next if %in-this{$s}++;
            %occurs{$s} = (%occurs{$s} // 0) + 1;
        }
    }
    my @union = %occurs.keys.sort.List;
    my Int $ok-count = @ok-entries.elems;
    my @shared = %occurs.keys.grep({ (%occurs{$_} // 0) == $ok-count }).sort.List;

    # ---- 合并 compile_time_effects / unresolved（去重） ----
    my %eff-seen;
    my @effects;
    for @ok-entries -> %e {
        for @(%e<compile_time_effects> // ()) -> %eff {
            my Str $k = (%eff<module> // '').Str ~ '|' ~ (%eff<kind> // '').Str
                ~ '|' ~ (%eff<line> // 0).Int;
            next if %eff-seen{$k}++;
            @effects.push(%eff);
        }
    }
    my %unres-seen;
    my @unresolved;
    for @ok-entries -> %e {
        for @(%e<unresolved> // ()) -> %u {
            my Str $k = (%u<file> // '').Str ~ '|' ~ (%u<line> // 0).Int
                ~ '|' ~ (%u<form> // '').Str;
            next if %unres-seen{$k}++;
            @unresolved.push(%u);
        }
    }

    # ---- lazy require / eager 闭包合并（argv/子命令分支边界） ----
    my %lazy-seen;
    my @lazy-requires;
    my %lazy-union;
    for @ok-entries -> %e {
        my Str $en = %e<entry>;
        for @(%e<lazy_reachable_modules> // ()) -> $m { %lazy-union{$m.Str} = True }
        for @(%e<lazy_requires> // ()) -> %lr {
            my Str $k = $en ~ '|' ~ (%lr<file> // '').Str ~ '|' ~ (%lr<module> // '').Str
                ~ '|' ~ (%lr<line> // 0).Int ~ '|' ~ (%lr<routine> // '').Str;
            next if %lazy-seen{$k}++;
            my %x = %lr.Hash;
            %x<entry> = $en;
            @lazy-requires.push(%x);
        }
    }
    my @lazy-modules = %lazy-union.keys.sort.List;

    # ---- 重模块聚合：按模块累加 bytes/lines，记录各入口可达性 ----
    my %heavy;
    for @ok-entries -> %e {
        my Str $en = %e<entry>;
        for @(%e<heavy_modules> // ()) -> %h {
            my Str $mod = (%h<module> // '').Str;
            next unless $mod.chars;
            unless %heavy{$mod}:exists {
                %heavy{$mod} = %(
                    module => $mod, file => (%h<file> // '').Str,
                    bytes => 0, lines => 0,
                    reachable_in => [], unreachable_in => [], eager_in => [],
                );
            }
            my %hm := %heavy{$mod};
            %hm<bytes> = max(%hm<bytes>.Int, (%h<bytes> // 0).Int);
            %hm<lines> = max(%hm<lines>.Int, (%h<lines> // 0).Int);
            %hm<file> = (%h<file> // '').Str if !%hm<file>.chars && (%h<file> // '').chars;
            if (%h<reachable> // False) {
                %hm<reachable_in>.push: $en;
            }
            else {
                %hm<unreachable_in>.push: $en;
            }
            %hm<eager_in>.push: $en if (%h<eager> // False);
        }
    }
    my @all-heavy = %heavy.values.map(-> $h {
        my %hh = %$h;
        %(
            module            => %hh<module>,
            file              => %hh<file>,
            bytes             => %hh<bytes>.Int,
            lines             => %hh<lines>.Int,
            reachable         => @(%hh<reachable_in>).elems > 0,
            eager             => @(%hh<eager_in>).elems > 0,
            reachable_in      => @(%hh<reachable_in>).unique.sort.List,
            unreachable_in    => @(%hh<unreachable_in>).unique.sort.List,
            eager_in          => @(%hh<eager_in>).unique.sort.List,
        );
    }).sort({ $^b<bytes> <=> $^a<bytes> || $^a<module> cmp $^b<module> }).List;
    my @top-heavy = ($limit > 0 && @all-heavy.elems > $limit)
        ?? @all-heavy[0 ..^ $limit].List !! @all-heavy.List;

    # ---- confidence：仅所有入口 ok 且 certain 才为 certain ----
    my Bool $all-certain = @ok-entries.elems == @entry-results.elems
        && !@ok-entries.grep({ ($_<confidence> // '') ne 'certain' }).elems;
    my Str $confidence = $all-certain ?? 'certain' !! 'static-incomplete';

    # ---- META6 草稿：entry 仅取 provides/bin 范围内的第一个可用入口 ----
    my %meta-entries = meta6-entries($root-io);
    my %in-scope = %(%meta-entries<provides> // %());
    for @(%meta-entries<bins> // ()) -> $b { %in-scope{$b.Str} = True }
    my $chosen-entry = @ok-entries.map(*<entry>).first({ %in-scope{$_}:exists });
    my %meta6-pc = (
        mode      => $mode,
        preload   => @shared.List,
        isolation => 'auto',
        warm      => True,
    );
    %meta6-pc<entry> = $chosen-entry.Str if $chosen-entry.defined;
    my %meta6-draft = %(
        draft       => True,
        write_ready => ($confidence eq 'certain'),
        'raku-pm'   => %( precache => %meta6-pc ),
    );

    @warnings.push: 'confidence != certain：仅生成建议草稿，不自动写入 META6'
      if $confidence ne 'certain';
    if @entry-results.grep({ !($_<ok> // False) }).elems {
        @warnings.push: '存在分析失败的入口：详见 entries[].error，草稿仅覆盖成功入口';
    }
    if @shared.elems < @union.elems {
        @warnings.push: '多入口闭包不完全一致：meta6 草稿的 preload 使用公共交集，各入口差异见 entries[].preload';
    }
    if $chosen-entry.defined {
        @warnings.push: 'meta6_draft 仅为 raku-pm.precache 基础草稿（无 profiles）；adapter/handler/match.argv 需作者补齐后写入 META6';
    }
    else {
        @warnings.push: '没有入口位于 META6 provides/bin 范围：meta6_draft 未写 entry，请作者确认 entry 字段';
    }
    @warnings.push: 'compile_time_effects 非空：延迟加载/预加载顺序需人工确认编译期副作用'
      if @effects.elems;
    @warnings.push: '存在运行期 lazy require（可按 argv/子命令分支延迟加载）：preload 仅覆盖 eager 闭包；lazy 边界见 lazy_requires/lazy_reachable_modules'
      if @lazy-requires.elems || @lazy-modules.elems;
    @warnings = @warnings.unique.List;

    my %summary = %(
        entries            => @entry-results.elems,
        ok_entries         => @ok-entries.elems,
        failed_entries     => @entry-results.elems - @ok-entries.elems,
        preload_shared     => @shared.elems,
        preload_union      => @union.elems,
        compile_time_effects => @effects.elems,
        unresolved         => @unresolved.elems,
        lazy_requires      => @lazy-requires.elems,
        lazy_modules       => @lazy-modules.elems,
        total_modules      => @ok-entries.map({ (($_<module_summary><total> // 0)).Int }).max,
        shared_bytes       => @all-heavy.grep({ $_.<module> (elem) @shared }).map(*<bytes>).sum,
    );

    %(
        schema           => 'precache-suggest-1',
        ok               => True,
        kind             => 'profile-suggest',
        root             => $root-io.Str,
        mode             => $mode,
        confidence       => $confidence,
        entries          => @entry-results.List,
        preload_shared   => @shared.List,
        preload_union    => @union.List,
        compile_time_effects => @effects.List,
        unresolved       => @unresolved.List,
        lazy_reachable_modules => @lazy-modules.List,
        lazy_requires    => @lazy-requires.List,
        heavy_modules    => @top-heavy.List,
        heavy_module_count => @all-heavy.elems,
        module_summary   => %summary,
        profiles_draft   => %(
            draft     => True,
            protocol  => 1,
            isolation => 'auto',
            warm      => True,
            preload   => @shared.List,
            requires  => ('adapter.module', 'adapter.handler', 'match.argv'),
            templates => [
                %( name => 'eval', match => %( argv => ['-e', %( bind => 'code' )], exact => True ),
                   note => '-e <code> 形态模板（需实现 adapter handler）' ),
                %( name => 'version', match => %( argv => ['--version'], exact => True ),
                   note => '--version 短路径模板（可选）' ),
                %( name => 'script-run', match => %( argv => [%( bind => 'script' )], exact => False ),
                   note => '脚本入口形态模板（exact=false，首个参数为 script path）' ),
                %( name => 'subcommand', match => %( argv => [%( bind => 'subcommand' )], exact => False ),
                   note => '子命令/argv 分支模板（exact=false；可配合 lazy require 按分支加载）' ),
            ],
            note      => 'profiles_draft 仅为草稿；adapter.module 必须在 provides 中，且需作者实现 handler 后写入 META6；lazy require 可按 argv/子命令拆分 profile',
        ),
        meta6_draft      => %meta6-draft,
        warnings         => @warnings,
    );
}
