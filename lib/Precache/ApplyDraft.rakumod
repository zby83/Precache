unit module Precache::ApplyDraft;

# P4 余项（0.23.0）：把 precache-suggest 的 profiles_draft / meta6_draft 显式落盘。
# 安全纪律：
#   · 默认 write=False —— 只做规划（dry-run），不碰磁盘；
#   · write=True 仍受 write_ready（confidence=certain）/安全路径/已有文件保护约束，
#     除非显式 force；
#   · META6 合并只补缺失项，已有作者字段优先（force 才覆盖）；provides 冲突默认拒绝；
#   · 写 META6 / 覆盖 adapter 前先备份到 <file>.precache.bak（backup=False 可关）；
#   · 采用临时文件 + rename，避免半写坏文件。

use JSON::Fast;

#| 归一化相对路径（去掉 ./、统一 /、去掉尾部 /）。
our sub apply-norm-rel(Str:D $s --> Str:D) is export {
    my $r = $s.trim.subst('\\', '/', :g);
    $r = $r.subst(/^ './' /, '');
    $r = $r.subst(/ '/'+ $ /, '');
    $r;
}

#| 安全相对路径校验：非空、非绝对、无 ..、无空段、不是 META6.json。
our sub safe-rel-path(Str:D $p --> Bool:D) is export {
    my $r = apply-norm-rel($p);
    return False unless $r.chars;
    return False if $r.starts-with('/') || $r ~~ /^ <[A..Z a..z]> ':' /;
    my @segs = $r.split('/');
    return False if @segs.grep({ $_ eq '..' || $_ eq '' }).elems;
    return False if $r eq 'META6.json';
    True;
}

sub clone-hash(Hash:D $h --> Hash:D) { from-json(to-json($h)) }

sub json-eq(Mu $a, Mu $b --> Bool:D) {
    to-json($a, :sorted-keys) eq to-json($b, :sorted-keys);
}

#| 递归列出两个 JSON 值之间的点分差异路径（新增/变化的叶子 + 被删 key）。
sub diff-paths(Mu $a, Mu $b, Str $prefix = '' --> List:D) {
    if $a ~~ Hash && $b ~~ Hash {
        my @out;
        my %keys;
        %keys{$_} = True for $a.keys;
        %keys{$_} = True for $b.keys;
        for %keys.keys.sort -> $k {
            my Str $p = $prefix.chars ?? "$prefix.$k" !! $k.Str;
            if !($a{$k}:exists) || !($b{$k}:exists) {
                @out.push($p);
            }
            else {
                @out.append(diff-paths($a{$k}, $b{$k}, $p));
            }
        }
        return @out.List;
    }
    if ($a ~~ List || $a ~~ Array) && ($b ~~ List || $b ~~ Array) {
        return json-eq($a, $b) ?? ().List !! ($prefix,).List;
    }
    return json-eq($a, $b) ?? ().List !! ($prefix,).List;
}

#| 把 meta6_draft 合并进 META6 哈希（纯函数，不写盘）。
#| 返回值：%( meta6 => 合并后哈希, changed => [...], preserved => [...], conflicts => [...] )
our sub merge-meta6(Hash:D $orig, Hash:D $draft, Bool:D :$force = False --> Hash:D) is export {
    my %meta = clone-hash($orig);
    my @preserved;
    my @conflicts;

    # provides：逐项合并；同名不同路径视为冲突（force 才覆盖）
    my %dprovides = %($draft<provides> // %());
    if %dprovides.elems {
        my %cur-provides = %(%meta<provides> // %());
        for %dprovides.keys.sort -> $mod {
            my Str $file = apply-norm-rel(%dprovides{$mod}.Str);
            if %cur-provides{$mod}:exists {
                if apply-norm-rel(%cur-provides{$mod}.Str) eq $file {
                    next;
                }
                if $force {
                    %cur-provides{$mod} = $file;
                }
                else {
                    @conflicts.push("provides.$mod");
                }
            }
            else {
                %cur-provides{$mod} = $file;
            }
        }
        %meta<provides> = %cur-provides;
    }

    # raku-pm.precache：标量只补缺失（force 才覆盖）；preload 求并集；profiles 只补缺失名
    my %d-rp = %($draft<raku-pm> // %());
    my %d-pc = %(%d-rp<precache> // %());
    if %d-pc.elems {
        my %rp = %(%meta<raku-pm> // %());
        my %pc = %(%rp<precache> // %());
        for <mode isolation warm entry> -> $k {
            next unless %d-pc{$k}:exists;
            if !(%pc{$k}:exists) {
                %pc{$k} = %d-pc{$k};
            }
            elsif !json-eq(%pc{$k}, %d-pc{$k}) {
                if $force {
                    %pc{$k} = %d-pc{$k};
                }
                else {
                    @preserved.push("raku-pm.precache.$k");
                }
            }
        }
        if %d-pc<preload>:exists {
            my @d-pre = @(%d-pc<preload> // ()).map(*.Str).List;
            if !(%pc<preload>:exists) || !(%pc<preload> ~~ List | Array) || @(%pc<preload>).elems == 0 {
                %pc<preload> = @d-pre;
            }
            else {
                my @cur = @(%pc<preload>).map(*.Str).List;
                my @merged = @cur.List;
                for @d-pre -> $m {
                    @merged.push($m) unless @merged.grep({ $_ eq $m }).elems;
                }
                %pc<preload> = @merged.List unless json-eq(@cur.List, @merged.List);
            }
        }
        if %d-pc<profiles>:exists && %(%d-pc<profiles>).elems {
            my %d-prof = %(%d-pc<profiles> // %());
            my %cur-prof = %(%pc<profiles> // %());
            for %d-prof.keys.sort -> $pn {
                if !(%cur-prof{$pn}:exists) {
                    %cur-prof{$pn} = clone-hash(%(%d-prof{$pn}));
                }
                elsif json-eq(%cur-prof{$pn}, %d-prof{$pn}) {
                    next;
                }
                elsif $force {
                    %cur-prof{$pn} = clone-hash(%(%d-prof{$pn}));
                }
                else {
                    @preserved.push("raku-pm.precache.profiles.$pn");
                }
            }
            %pc<profiles> = %cur-prof;
        }
        %rp<precache> = %pc;
        %meta<raku-pm> = %rp;
    }

    my @changed = diff-paths($orig, %meta);
    %(
        meta6     => %meta,
        changed   => @changed.List,
        preserved => @preserved.List,
        conflicts => @conflicts.List,
    );
}

sub atomic-write(IO::Path:D $target, Str:D $content --> Nil) {
    $target.parent.mkdir;
    my $tmp = $target.parent.add($target.basename ~ '.precache-tmp-' ~ $*PID ~ '-' ~ (now * 1000).floor);
    $tmp.spurt($content, :enc('utf8'));
    my Bool $moved = False;
    if $target.e {
        try { $target.unlink; CATCH { default { } } }
    }
    try {
        $tmp.rename($target);
        $moved = $target.e;
        CATCH { default { } }
    }
    unless $moved {
        try {
            $target.spurt($content, :enc('utf8'));
            $tmp.unlink if $tmp.e;
            CATCH { default { } }
        }
    }
}

sub backup-file(IO::Path:D $target --> Str:D) {
    return '' unless $target.f;
    my $bak = $target.parent.add($target.basename ~ '.precache.bak');
    try { $target.copy($bak); CATCH { default { return '' } } }
    $bak.Str;
}

#| 一键应用建议：规划/写入 adapter 源码文件并合并 META6.json。
#|   :$write  —— 显式 opt-in；默认 False 只做 dry-run（绝不碰磁盘）；
#|   :$force  —— 突破 write_ready / adapter 已存在 / provides 冲突保护；
#|   :$backup —— 写前备份（默认 True）。
our sub apply-suggestion(
    Str:D :$root = '.',
    Hash:D :$suggest!,
    Bool:D :$write = False,
    Bool:D :$force = False,
    Bool:D :$backup = True,
    --> Hash:D
) is export {
    my %out = %(
        schema           => 'precache-suggest-apply-1',
        write_requested  => $write,
        write_ready      => False,
        applied          => False,
        dry_run          => ($write ?? False !! True),
        status           => 'refused',
        reason           => '',
        changed_fields   => (),
        preserved_fields => (),
        conflicts        => (),
        adapter          => %( module => '', file => '', status => 'refused', bytes => 0, backup => '' ),
        meta6            => %( file => 'META6.json', status => 'refused', changed_fields => (), bytes => 0, backup => '' ),
        written_files    => (),
        backups          => (),
        warnings         => (),
    );

    my $root-io = $root.IO.absolute.IO;
    unless $root-io.d {
        %out<reason> = 'root_not_found';
        %out<warnings> = ("项目目录不存在：$root",);
        return %out;
    }

    my %draft = %($suggest<meta6_draft> // %());
    my %pd = %($suggest<profiles_draft> // %());
    my %adapter = %(%pd<adapter> // %());
    my Bool $write-ready = (%draft<write_ready> // False) ?? True !! False;
    %out<write_ready> = $write-ready;

    my Str $adapter-module = (%adapter<module> // '').Str;
    my Str $adapter-file = apply-norm-rel((%adapter<file> // '').Str);
    my Str $adapter-src = (%adapter<source> // '').Str;
    my $adapter-safe = safe-rel-path($adapter-file) && $adapter-src.chars;
    my $adapter-path = $adapter-safe ?? $root-io.add($adapter-file) !! Nil;

    %out<adapter> = %(
        module => $adapter-module,
        file   => $adapter-file,
        status => 'refused',
        bytes  => $adapter-src.encode('utf8').elems,
        backup => '',
    );

    my $meta-path = $root-io.add('META6.json');
    my Bool $meta-exists = (try { $meta-path.f ?? True !! False } // False);
    my Bool $meta-valid = True;
    my %orig-meta;
    if $meta-exists {
        my $parsed;
        try { $parsed = from-json($meta-path.slurp(:enc('utf8'))); CATCH { default { $meta-valid = False } } }
        if $parsed ~~ Hash { %orig-meta = $parsed.Hash }
        else { $meta-valid = False }
    }

    my Str $reason = '';
    if !%draft.elems { $reason = 'draft_missing' }
    elsif !$write-ready && !$force { $reason = 'not_write_ready' }
    elsif !$adapter-safe { $reason = 'adapter_draft_missing_or_unsafe' }
    elsif !$meta-valid { $reason = 'meta6_invalid' }
    elsif !$meta-exists { $reason = 'meta6_missing' }

    # 规划 adapter 状态
    my Str $adapter-plan = 'would_write';
    my Bool $adapter-exists-diff = False;
    if $adapter-safe {
        if $adapter-path.e {
            my Str $cur = '';
            try { $cur = $adapter-path.slurp(:enc('utf8')); CATCH { default { } } }
            if $cur eq $adapter-src { $adapter-plan = 'unchanged' }
            else { $adapter-plan = 'would_overwrite'; $adapter-exists-diff = True }
        }
    }
    if $adapter-exists-diff && !$force && !$reason.chars {
        $reason = 'adapter_exists';
    }

    # 规划 META6 合并
    my %merged = %();
    my @changed;
    my @preserved;
    my @conflicts;
    if $meta-valid && %draft.elems {
        my %m = merge-meta6(%orig-meta, %draft, :$force);
        %merged = %m<meta6>;
        @changed = @(%m<changed> // ());
        @preserved = @(%m<preserved> // ());
        @conflicts = @(%m<conflicts> // ());
    }
    if @conflicts.elems && !$reason.chars {
        $reason = 'meta6_conflicts';
    }
    my Str $meta-plan = @changed.elems ?? 'would_write' !! 'unchanged';

    %out<reason> = $reason;
    %out<changed_fields> = @changed.List;
    %out<preserved_fields> = @preserved.List;
    %out<conflicts> = @conflicts.List;
    %out<adapter><status> = $reason.chars ?? 'refused' !! $adapter-plan;
    %out<meta6><status> = $reason.chars ?? 'refused' !! $meta-plan;
    %out<meta6><changed_fields> = @changed.List;

    if $reason.chars {
        %out<status> = 'refused';
        %out<applied> = False;
        return %out;
    }

    unless $write {
        %out<status> = ($adapter-plan ne 'unchanged' || $meta-plan ne 'unchanged') ?? 'would_write' !! 'unchanged';
        %out<applied> = False;
        return %out;
    }

    my @written;
    my @backups;
    my @warnings;

    # 写 adapter（先 backup 再原子写）
    if $adapter-plan ne 'unchanged' {
        if $adapter-path.e && $backup {
            my $bak = backup-file($adapter-path);
            @backups.push($bak) if $bak.chars;
        }
        atomic-write($adapter-path, $adapter-src);
        @written.push($adapter-file);
        %out<adapter><status> = 'written';
        %out<adapter><bytes> = $adapter-src.encode('utf8').elems;
        %out<adapter><backup> = @backups.elems ?? @backups[*-1] !! '';
    }
    else {
        %out<adapter><status> = 'unchanged';
    }

    # 写 META6（备份 + 原子写）
    if $meta-plan ne 'unchanged' {
        if $backup {
            my $bak = backup-file($meta-path);
            if $bak.chars {
                @backups.push($bak);
                %out<meta6><backup> = $bak;
            }
        }
        my Str $json = to-json(%merged, :sorted-keys) ~ "\n";
        atomic-write($meta-path, $json);
        @written.push('META6.json');
        %out<meta6><status> = 'written';
        %out<meta6><bytes> = $json.encode('utf8').elems;
    }
    else {
        %out<meta6><status> = 'unchanged';
    }

    %out<written_files> = @written.List;
    %out<backups> = @backups.List;
    %out<warnings> = @warnings.List;
    %out<status> = @written.elems ?? 'written' !! 'unchanged';
    %out<applied> = @written.elems > 0;
    %out;
}
