# =============================================================================
# Precache::Explain —— precomp 失效归因引擎（P2 余项）。
#
# 输入（可组合，至少一个；也可直接 --facts=FILE 跑 fixture）：
#   --module-log=FILE   RAKUDO_MODULE_DEBUG=1 日志（经 Precache::XRay 解析）
#   --startup-json=FILE Prof startup JSON（保留给 hint，不参与归因）
#   --manifest=FILE     RakuPM precomp-manifest.json（比较 platform / provides）
#   --root=DIR          项目根：对比 warm-state 的 changed 列表
#   --facts=FILE        fixture / 显式 facts JSON（含 expected 时一并回报）
#
# 归因结果 schema=precache-explain-1：
#   primary_cause + attributions[]（cause / label / confidence / evidence / suggestion）
#
# 10 类失效场景（固定 cause 码，fixtures 见 t/fixtures/precomp-failures/）：
#   source_hash_changed / dependency_changed / runtime_version_changed /
#   path_repo_mismatch / precomp_format_changed / dependency_missing /
#   dynamic_require / precomp_missing / corrupt_precomp / forced_recompile
#   （另有 unknown 兜底）
# =============================================================================
unit module Precache::Explain;

use JSON::Fast;
use Precache::XRay;
use Precache::Warm;

#| cause 码 → 中文标签 / 建议 / 默认置信度。
our sub cause-info(Str:D $code --> Hash:D) is export {
    my %m = %(
        source_hash_changed => %(
            label      => '源文件内容变更（source hash）',
            suggestion => '预编译产物与源文件内容摘要不匹配：重新预热/重编即可；核对 warm 快照与当前文件 sha1',
        ),
        dependency_changed => %(
            label      => '依赖模块变更',
            suggestion => '被依赖模块的内容/接口变了：按拓扑序先重编依赖，再重编本模块（precache warm 已做优先级排序）',
        ),
        runtime_version_changed => %(
            label      => '运行时版本变更（Rakudo / Moar / backend / arch）',
            suggestion => 'bundle platform 与当前运行时不一致：需用当前 raku/moar 重新生成本地预编译产物（跨版本产物不可复用）',
        ),
        path_repo_mismatch => %(
            label      => '路径 / repo 不匹配',
            suggestion => 'precomp 内嵌绝对路径且与 repo 绑定：在目标路径重新预热，或启用 path_key 一致的快照；不要跨目录搬运',
        ),
        precomp_format_changed => %(
            label      => 'precomp 格式/设置变更',
            suggestion => 'RAKUDO_PRECOMP_* / 编译设置 / 格式版本变化导致旧产物失效：清掉旧 .precomp 并用同一套设置重建',
        ),
        dependency_missing => %(
            label      => '依赖缺失（Could not find）',
            suggestion => '依赖模块未安装或库路径缺失：先安装/补齐依赖（如 raku-pm install），再预热',
        ),
        dynamic_require => %(
            label      => '动态/条件 require（静态不可见）',
            suggestion => '运行时才解析的 require/EVAL 无法静态预热：接受回退（G5 透明降级），或把热路径模块改为静态 use',
        ),
        precomp_missing => %(
            label      => '预编译产物缺失',
            suggestion => '找不到对应 .precomp 文件：执行 precache warm 生成，或确认 provides.precomp 路径与 install_root',
        ),
        corrupt_precomp => %(
            label      => '预编译产物损坏',
            suggestion => '反序列化失败/截断：删除损坏的 .precomp 并重新预热；检查写入是否原子',
        ),
        forced_recompile => %(
            label      => '强制重编（RAKUDO_PRECOMP_FORCE / 手动清理）',
            suggestion => 'RAKUDO_PRECOMP_FORCE=1 或显式清理触发重编：属预期行为；确认 CI/脚本没有误设强制开关',
        ),
        unknown => %(
            label      => '证据不足（未命中已知失效模式）',
            suggestion => '补充 --module-log / --manifest / --facts 证据后重跑 explain；或对比两次 xray 报告（precache-xray diff）',
        ),
    );
    %m{$code} // %m<unknown>;
}

#| 所有已知 cause 码（fixtures 用它做覆盖校验）。
our sub all-causes(--> List:D) is export {
    ('source_hash_changed', 'dependency_changed', 'runtime_version_changed',
     'path_repo_mismatch', 'precomp_format_changed', 'dependency_missing',
     'dynamic_require', 'precomp_missing', 'corrupt_precomp',
     'forced_recompile').List;
}

my sub non-empty($v --> Bool:D) {
    return False unless $v.defined;
    if $v ~~ Positional { return $v.elems > 0 }
    if $v ~~ Associative { return $v.elems > 0 }
    if $v ~~ Str { return $v.chars > 0 }
    if $v ~~ Bool { return $v }
    return ?$v;
}

my sub fact-list(%facts, Str:D $key --> List:D) {
    my $v = %facts{$key};
    return ().List unless $v.defined;
    return $v.List if $v ~~ Positional;
    return ($v.Str,).List if $v ~~ Str | Numeric | Bool;
    ().List;
}

#| 把原始 facts 归一成「触发了哪些 cause」的归因列表（优先级从高到低）。
#| 可被 fixture 直接驱动（无需文件系统/运行时）。
our sub classify(%facts --> List:D) is export {
    my Str $module = (%facts<module> // %facts<bundle> // '').Str;
    my @log-ev = (%facts<log_evidence> // ()).map(*.Str).grep(*.chars).List;
    my @attrs;

    my sub emit(Str:D $cause, Str:D $confidence, @evidence, Str $suggestion = '') {
        my %info = cause-info($cause);
        my @ev;
        for @evidence -> $e {
            if $e ~~ Positional {
                for @$e -> $x { @ev.push: $x.Str }
            }
            else { @ev.push: $e.Str }
        }
        @attrs.push: %(
            cause      => $cause,
            label      => %info<label>,
            confidence => $confidence,
            module     => $module,
            evidence   => @ev.List,
            suggestion => $suggestion.chars ?? $suggestion !! %info<suggestion>,
        );
    }

    # 1. 运行时版本（platform: raku/moar/backend/os/arch）
    my @rt-ev;
    if non-empty(%facts<runtime_changed>) {
        @rt-ev.push: 'runtime_changed=' ~ %facts<runtime_changed>.Str;
    }
    if (%facts<platform_changed> // Nil).defined && non-empty(%facts<platform_changed>) {
        @rt-ev.push: 'platform 差异：' ~ (%facts<platform_changed> ~~ Positional
            ?? %facts<platform_changed>.join(', ') !! %facts<platform_changed>.Str);
    }
    for <raku_version moar_version backend os arch> -> $k {
        my Str $art = "artifact_{$k}";
        if (%facts{$k} // Nil).defined && (%facts{$art} // Nil).defined
           && %facts{$k}.Str ne %facts{$art}.Str {
            @rt-ev.push: "{$k}: {%facts{$art}} -> {%facts{$k}}";
        }
    }
    if (%facts<artifact_platform> // Nil) ~~ Associative && (%facts<platform> // Nil) ~~ Associative {
        for %facts<platform>.keys.sort -> $k {
            next unless %facts<artifact_platform>{$k}:exists;
            if %facts<platform>{$k}.Str ne %facts<artifact_platform>{$k}.Str {
                @rt-ev.push: "platform.{$k}: {%facts<artifact_platform>{$k}} -> {%facts<platform>{$k}}";
            }
        }
    }
    if @rt-ev.elems {
        emit('runtime_version_changed', 'high', [@rt-ev, @log-ev].flat);
        return @attrs.List;
    }

    # 2. 路径 / repo 不匹配
    my @path-ev;
    if non-empty(%facts<path_changed>) {
        @path-ev.push: 'path_changed=' ~ %facts<path_changed>.Str;
    }
    if (%facts<path> // Nil).defined && (%facts<artifact_path> // Nil).defined
       && %facts<path>.Str ne %facts<artifact_path>.Str {
        @path-ev.push: "path: {%facts<artifact_path>} -> {%facts<path>}";
    }
    if (%facts<repo_id> // Nil).defined && (%facts<artifact_repo_id> // Nil).defined
       && %facts<repo_id>.Str ne %facts<artifact_repo_id>.Str {
        @path-ev.push: "repo_id: {%facts<artifact_repo_id>} -> {%facts<repo_id>}";
    }
    if @path-ev.elems {
        emit('path_repo_mismatch', 'high', [@path-ev, @log-ev].flat);
        return @attrs.List;
    }

    # 3. precomp 格式 / 设置
    my @fmt-ev;
    if non-empty(%facts<precomp_format_changed>) {
        @fmt-ev.push: 'precomp_format_changed=' ~ %facts<precomp_format_changed>.Str;
    }
    if (%facts<precomp_format> // Nil).defined && (%facts<artifact_precomp_format> // Nil).defined
       && %facts<precomp_format>.Str ne %facts<artifact_precomp_format>.Str {
        @fmt-ev.push: "precomp_format: {%facts<artifact_precomp_format>} -> {%facts<precomp_format>}";
    }
    if (%facts<settings_changed> // Nil).defined && non-empty(%facts<settings_changed>) {
        @fmt-ev.push: 'settings 变化：' ~ (%facts<settings_changed> ~~ Positional
            ?? %facts<settings_changed>.join(', ') !! %facts<settings_changed>.Str);
    }
    if @fmt-ev.elems {
        emit('precomp_format_changed', 'high', [@fmt-ev, @log-ev].flat);
        return @attrs.List;
    }

    # 4. 产物损坏
    if non-empty(%facts<corrupt_precomp>) || non-empty(%facts<corrupt>) {
        my @ev = (@log-ev, 'precomp 反序列化/加载失败（corrupt）').flat.List;
        emit('corrupt_precomp', 'high', @ev);
        return @attrs.List;
    }

    # 5. 产物缺失
    my @miss-ev;
    if (%facts<precomp_exists> // Nil).defined && !non-empty(%facts<precomp_exists>) {
        @miss-ev.push: 'precomp_exists=false';
    }
    if non-empty(%facts<precomp_missing>) {
        @miss-ev.push: 'precomp_missing=' ~ %facts<precomp_missing>.Str;
    }
    if @miss-ev.elems {
        emit('precomp_missing', 'high', [@miss-ev, @log-ev].flat);
        return @attrs.List;
    }

    # 6. 依赖缺失
    my @deps = fact-list(%facts, 'missing_deps');
    if @deps.elems || non-empty(%facts<missing_dependency>) {
        my @ev = @deps.elems
            ?? @deps.map(-> $d { "找不到依赖：$d" }).List
            !! ('missing_dependency=' ~ %facts<missing_dependency>.Str,);
        @ev.push: @log-ev.List if @log-ev.elems;
        emit('dependency_missing', 'high', @ev);
        return @attrs.List;
    }

    # 7. 源文件内容变更
    my @src = fact-list(%facts, 'source_changed');
    if @src.elems || (
        (%facts<source_hash> // Nil).defined && (%facts<recorded_source_hash> // Nil).defined
        && %facts<source_hash>.Str ne %facts<recorded_source_hash>.Str
    ) {
        my @ev;
        @ev.push: @src.map(-> $s { "源文件变更：$s" }).List if @src.elems;
        if (%facts<source_hash> // Nil).defined && (%facts<recorded_source_hash> // Nil).defined {
            @ev.push: "source_hash: {%facts<recorded_source_hash>} -> {%facts<source_hash>}";
        }
        @ev.push: @log-ev.List if @log-ev.elems;
        emit('source_hash_changed', 'high', @ev);
        return @attrs.List;
    }

    # 8. 依赖变更
    my @depchg = fact-list(%facts, 'dep_changed');
    if @depchg.elems || non-empty(%facts<dependency_changed>) {
        my @ev = @depchg.map(-> $d { "依赖变更：$d" }).List;
        @ev.push: 'dependency_changed=' ~ %facts<dependency_changed>.Str if non-empty(%facts<dependency_changed>);
        @ev.push: @log-ev.List if @log-ev.elems;
        emit('dependency_changed', 'medium', @ev);
        return @attrs.List;
    }

    # 9. 动态 / 条件 require
    if non-empty(%facts<dynamic_require>) {
        my @ev = (@log-ev, '动态 require / 条件加载（静态不可见）').flat.List;
        emit('dynamic_require', 'medium', @ev);
        return @attrs.List;
    }

    # 10. 强制重编
    if non-empty(%facts<forced>) || non-empty(%facts<forced_recompile>)
       || (%facts<env> // '').Str.contains('RAKUDO_PRECOMP_FORCE') {
        my @ev = (@log-ev, 'RAKUDO_PRECOMP_FORCE / 显式清理触发重编').flat.List;
        emit('forced_recompile', 'high', @ev);
        return @attrs.List;
    }

    # 11. 低置信推断：日志里只有 try-load 没有命中 → 产物缺失
    my %lc = %(%facts<log_counts> // %());
    if %lc.elems {
        my Int $tl = (%lc<try-load> // 0).Int;
        my Int $lp = (%lc<load-precompiled> // 0).Int;
        if $tl > 0 && $lp == 0 {
            emit('precomp_missing', 'low',
                ['module log 只有 try-load、没有 Loading precompiled（命中率 0）', @log-ev].flat.List);
            return @attrs.List;
        }
    }

    emit('unknown', 'low', @log-ev.elems ?? @log-ev !! ['无匹配的失效事实']);
    @attrs.List;
}

our sub current-platform(--> Hash:D) is export {
    my Str $raku = $*RAKU.compiler.version.Str;
    my Str $moar = $*VM.version.Str;
    my Str $backend = $*VM.name.Str;
    my Str $os = $*VM.osname.lc;
    $os = 'win' if $os.contains('win');
    $os = 'mac' if $os.contains('darwin') || $os.contains('mac');
    my $raw-arch = $*VM.config<arch>;
    my Str $arch = ($raw-arch.defined && $raw-arch.Str.chars) ?? $raw-arch.Str !! 'unknown';
    %(
        raku => $raku, moar => $moar, backend => $backend, os => $os, arch => $arch,
        tag  => "raku-{$raku}_moar-{$moar}_{$backend}_{$os}-{$arch}",
    );
}

my sub manifest-facts(Str:D $path, @notes --> Hash:D) {
    my %facts;
    die "manifest 不存在：$path" unless $path.IO.e && $path.IO.f;
    my $j = try { from-json($path.IO.slurp(:enc<utf8>)) };
    die "manifest 解析失败：$path" unless $j.defined && $j ~~ Hash;
    my %m = %$j;
    my %cur = current-platform();
    if (%m<platform> // Nil) ~~ Hash {
        my %plat = %(%m<platform>);
        my @changed;
        for <raku moar backend os arch tag> -> $k {
            next unless %plat{$k}:exists;
            if %plat{$k}.Str ne %cur{$k}.Str {
                @changed.push: "$k: {%plat{$k}} != {%cur{$k}}";
            }
        }
        if @changed.elems {
            %facts<platform_changed> = @changed.List;
            %facts<platform> = %cur;
            %facts<artifact_platform> = %plat;
            @notes.push: "manifest platform 与当前运行时不一致：{@changed.join('; ')}";
        }
    }
    if (%m<install_root> // '').Str.chars && !(%m<install_root>).Str.IO.e {
        @notes.push: "manifest install_root 不存在：{%m<install_root>}";
    }
    if (%m<provides> // Nil) ~~ Hash {
        my Str $base = (%m<install_root> // '').Str;
        $base = $path.IO.parent.Str unless $base.chars && $base.IO.e;
        my @missing;
        for %m<provides>.keys.sort -> $mod {
            my $p = %m<provides>{$mod};
            next unless $p ~~ Hash;
            my Str $rel = ($p<precomp> // '').Str;
            if $rel.chars && !$base.IO.add($rel).e {
                @missing.push: "{$mod}: {$rel}";
            }
        }
        if @missing.elems {
            %facts<precomp_missing> = @missing.List;
            @notes.push: "manifest provides.precomp 缺失：{@missing.join(', ')}";
        }
    }
    %facts;
}

my sub warm-facts(Str:D $root, @notes --> Hash:D) {
    my %facts;
    return %facts unless $root.chars;
    my %warm = try { Precache::Warm::warm-status() } // %();
    return %facts unless (%warm<exists> // False);
    my Str $wroot = (%warm<root> // '').Str;
    my Str $rabs = try { $root.IO.absolute.Str } // $root;
    my Str $wabs = try { $wroot.IO.absolute.Str } // $wroot;
    return %facts unless $wabs eq $rabs;
    my %lp = %(%warm<last_plan> // %());
    my @changed = @(%lp<changed> // ()).map(*.Str).grep(*.chars).List;
    if @changed.elems {
        %facts<source_changed> = @changed.List;
        @notes.push: "warm-state 记录了未处理/最近 changed：{@changed.join(', ')}";
    }
    %facts;
}

#| 归因主入口。
our sub explain(
    Str:D :$module-log = '',
    Str:D :$startup-json = '',
    Str:D :$root = '',
    Str:D :$manifest = '',
    Str:D :$facts-file = '',
    --> Hash:D
) is export {
    my @notes;
    my %facts;
    my %fixture;

    if $facts-file.chars {
        die "facts 文件不存在：$facts-file" unless $facts-file.IO.e && $facts-file.IO.f;
        my $j = try { from-json($facts-file.IO.slurp(:enc<utf8>)) };
        die "facts 解析失败：$facts-file" unless $j.defined && $j ~~ Hash;
        my %j = %$j;
        if %j<facts> ~~ Hash {
            %facts = %(%j<facts>);
            %fixture = %(
                scenario    => (%j<scenario> // %j<id> // '').Str,
                title       => (%j<title> // %j<description> // '').Str,
                expected    => (%j<expected> // %()).Hash,
                raw         => %j,
            );
        }
        else {
            %facts = %j;
        }
    }

    if $manifest.chars {
        my %mf = manifest-facts($manifest, @notes);
        for %mf.keys { %facts{$_} = %mf{$_} unless %facts{$_}:exists }
    }
    if $root.chars {
        my %wf = warm-facts($root, @notes);
        for %wf.keys { %facts{$_} = %wf{$_} unless %facts{$_}:exists }
    }
    if $module-log.chars {
        die "module log 不存在：$module-log" unless $module-log.IO.e && $module-log.IO.f;
        my %log = Precache::XRay::parse-module-log($module-log);
        my %counts = %(%log<counts>);
        %facts<log_counts> = %counts;
        my @pre = @(%log<events>).grep({ ($_<type> // '') eq 'precompile' })
            .map(-> $e { 'precompile: ' ~ ($e<path> // '') }).List;
        my @tl = @(%log<events>).grep({ ($_<type> // '') eq 'try-load' })
            .map(-> $e { 'try-load: ' ~ ($e<path> // '') }).List;
        %facts<log_evidence> //= ();
        my @ev = @(%facts<log_evidence> // ()).map(*.Str).List;
        @ev.push($_, :front) for @pre;
        @ev.push($_) for @tl[0 ..^ min(@tl.elems, 10)];
        %facts<log_evidence> = @ev.List;
        @notes.push: "module log: load-precompiled={(%counts<load-precompiled> // 0)} "
            ~ "precompile={(%counts<precompile> // 0)} try-load={(%counts<try-load> // 0)}";
    }
    if $startup-json.chars {
        die "startup JSON 不存在：$startup-json" unless $startup-json.IO.e && $startup-json.IO.f;
        my $j = try { from-json($startup-json.IO.slurp(:enc<utf8>)) };
        die "startup JSON 解析失败：$startup-json" unless $j.defined && $j ~~ Hash;
        @notes.push: '已读取 startup JSON（编译耗时只作背景，不改变失效归因）';
    }

    my @attrs = classify(%facts);
    my %primary = %(@attrs[0] // %( cause => 'unknown' ));
    %(
        schema        => 'precache-explain-1',
        kind          => 'precomp-explain',
        ok            => True,
        inputs        => %(
            module_log   => $module-log,
            startup_json => $startup-json,
            manifest     => $manifest,
            root         => $root,
            facts_file   => $facts-file,
        ),
        fixture       => %fixture,
        facts         => %facts,
        attributions  => @attrs.List,
        primary_cause => %primary<cause>,
        summary       => %(
            cause      => %primary<cause>,
            label      => %primary<label>,
            confidence => %primary<confidence>,
            module     => %primary<module>,
            evidence   => %primary<evidence>,
            suggestion => %primary<suggestion>,
        ),
        notes         => @notes.List,
    );
}

#| explain 文本视图。
our sub format-explain(%r --> List:D) is export {
    my @lines;
    my %s = %(%r<summary> // %());
    @lines.push: 'Precache Explain (precomp)';
    @lines.push: "primary: {%s<cause> // 'unknown'} — {%s<label> // ''}（confidence={%s<confidence> // '?'}）";
    @lines.push: "  module: {%s<module>}" if (%s<module> // '').Str.chars;
    my @ev = @(%s<evidence> // ());
    if @ev.elems {
        @lines.push: '  evidence:';
        @lines.push: "    - $_" for @ev;
    }
    @lines.push: "  suggestion: {%s<suggestion>}" if (%s<suggestion> // '').Str.chars;
    my @all = @(%r<attributions> // ());
    if @all.elems > 1 {
        @lines.push: 'all attributions:';
        for @all -> %a {
            @lines.push: "  · {%a<cause>} ({%a<confidence>})";
        }
    }
    my %fx = %(%r<fixture> // %());
    if %fx.elems {
        my %exp = %(%fx<expected> // %());
        @lines.push: 'fixture: ' ~ (%fx<scenario> // '?')
            ~ ((%exp<cause> // '').chars ?? " expected={%exp<cause>}" !! '');
    }
    my @notes = @(%r<notes> // ());
    if @notes.elems {
        @lines.push: 'notes:';
        @lines.push: "  - $_" for @notes;
    }
    @lines.List;
}
