# =============================================================================
# Precache::Events —— 更多预热事件源（P3 余项）
#
# 覆盖：
#   git：.git/HEAD（含内容/符号引用）、.git/index 指纹、loose refs、packed-refs
#   锁文件/清单：raku-pm.lock、META6.lock、precomp-manifest.json、precache.json
#   RakuPM：~/.raku-pm 下 ledger/state/index 等状态文件（install/upgrade 会改写）
#   Rakudo/Moar 版本：runtime 版本串变化
#
# 所有读取都是只读、缺失即空，不抛错（失败透明降级）。
# =============================================================================

unit module Precache::Events;

my sub file-stamp(IO::Path $p --> Str:D) {
    return '' unless $p.e && $p.f;
    try { $p.modified.Str ~ ':' ~ $p.s } // '';
}

my sub read-head(IO::Path $git --> Str:D) {
    my IO::Path $head = $git.add('HEAD');
    return '' unless $head.e && $head.f;
    my Str $raw = (try { $head.slurp(:enc<utf8>).trim } // '');
    return $raw unless $raw.starts-with('ref:');
    my Str $ref = $raw.subst(/^ 'ref:' \s* /, '').trim;
    return $raw unless $ref.chars;
    my IO::Path $loose = $git.add($ref);
    if $loose.e && $loose.f {
        my Str $sha = (try { $loose.slurp(:enc<utf8>).trim } // '');
        return "ref:$ref@$sha";
    }
    my IO::Path $packed = $git.add('packed-refs');
    if $packed.e && $packed.f {
        for $packed.lines -> $line {
            next if $line.starts-with('#') || $line.starts-with('^');
            my @p = $line.trim.split(/\s+/);
            return "ref:$ref@" ~ @p[0] if @p.elems >= 2 && @p[1] eq $ref;
        }
    }
    "ref:$ref";
}

my sub git-stamps(Str:D $root --> Hash:D) {
    my IO::Path $git = $root.IO.add('.git');
    return %( present => False, head => '', index => '', refs => '', packed => '' ) unless $git.d;
    my Str $refs = '';
    my IO::Path $refs-dir = $git.add('refs');
    if $refs-dir.d {
        my @parts;
        my sub walk(IO::Path $d) {
            for $d.dir.sort -> $e {
                if $e.d { walk($e) }
                else {
                    my Str $rel = $e.relative($git).Str.subst('\\', '/', :g);
                    @parts.push($rel ~ '=' ~ (try { $e.slurp(:enc<utf8>).trim } // ''));
                }
            }
        }
        try walk($refs-dir);
        $refs = @parts.join(';');
    }
    %(
        present => True,
        head    => read-head($git),
        index   => file-stamp($git.add('index')),
        refs    => $refs,
        packed  => file-stamp($git.add('packed-refs')),
    );
}

my constant LOCK-NAMES = <raku-pm.lock META6.lock precomp-manifest.json precache.json raku-pm-manifest.json>;

my sub lockfile-stamps(Str:D $root --> Hash:D) {
    my Str $root-n = $root.IO.absolute.Str;
    my %m;
    for LOCK-NAMES -> $name {
        my IO::Path $p = $root-n.IO.add($name);
        %m{$name} = file-stamp($p) if $p.e;
    }
    %m;
}

my sub rakupm-stamps(Str:D :$home = '' --> Hash:D) {
    my Str $root = $home.chars ?? $home !! $*HOME.add('.raku-pm').Str;
    my Str $env = %*ENV<PRECACHE_RAKUPM_STATE> // '';
    $root = $env if $env.chars;
    my IO::Path $dir = $root.IO;
    return %( present => False, home => $root, files => %() ) unless $dir.d;
    my %files;
    my sub walk(IO::Path $d, Int $depth) {
        return if $depth > 2;
        for $d.dir.sort -> $e {
            if $e.d { walk($e, $depth + 1) }
            else {
                my Str $rel = $e.relative($dir).Str.subst('\\', '/', :g);
                %files{$rel} = file-stamp($e);
            }
        }
    }
    try walk($dir, 0);
    %( present => True, home => $root, files => %files );
}

our sub runtime-version(--> Str:D) is export {
    my Str $raku = try { $*RAKU.compiler.version.Str } // 'unknown';
    my Str $moar = try { $*VM.version.Str } // 'unknown';
    my Str $vm = try { $*VM.name.Str } // 'unknown';
    "raku=$raku;moar=$moar;vm=$vm";
}

#| 采集全部事件源指纹（只读；失败透明降级为空值）。
our sub event-stamps(
    Str:D :$root = '.',
    Str:D :$runtime-version = '',
    Str:D :$rakupm-home = '',
    --> Hash:D
) is export {
    my Str $root-abs = $root.IO.absolute.Str;
    my Str $rt = $runtime-version.chars ?? $runtime-version !! runtime-version();
    my %git = git-stamps($root-abs);
    my %locks = lockfile-stamps($root-abs);
    my %rpm = rakupm-stamps(:home($rakupm-home));
    my %sources;
    %sources<git.present> = %git<present> ?? '1' !! '0';
    %sources<git.head> = %git<head>;
    %sources<git.index> = %git<index>;
    %sources<git.refs> = %git<refs>;
    %sources<git.packed> = %git<packed>;
    for %locks.keys.sort -> $k {
        %sources{"lock.{$k}"} = %locks{$k};
    }
    %sources<rakupm.present> = %rpm<present> ?? '1' !! '0';
    for %rpm<files>.keys.sort -> $k {
        %sources{"rakupm.{$k}"} = %rpm<files>{$k};
    }
    %sources<runtime.version> = $rt;
    %(
        schema  => 'precache-events-1',
        kind    => 'event-stamps',
        root    => $root-abs,
        sources => %sources,
    );
}

my sub source-reason(Str:D $key --> Str:D) {
    given $key {
        when 'git.head' { 'git_head_changed' }
        when 'git.index' { 'git_index_changed' }
        when 'git.refs' { 'git_loose_ref_changed' }
        when 'git.packed' { 'git_packed_refs_changed' }
        when 'git.present' { 'git_repo_changed' }
        when 'rakupm.present' { 'rakupm_state_changed' }
        when .starts-with('rakupm.') { 'rakupm_install_or_upgrade' }
        when .starts-with('lock.') { 'lockfile_changed' }
        when 'runtime.version' { 'runtime_version_changed' }
        default { 'event_source_changed' }
    }
}

#| 比较两次 event-stamps：返回变化的事件源（source/reason/before/after）。
our sub event-diff(%a, %b --> Hash:D) is export {
    my %sa = %(%a<sources> // %());
    my %sb = %(%b<sources> // %());
    my %keys;
    %keys{$_} = True for %sa.keys;
    %keys{$_} = True for %sb.keys;
    my @changed;
    for %keys.keys.sort -> $k {
        my Str $x = (%sa{$k} // '').Str;
        my Str $y = (%sb{$k} // '').Str;
        next if $x eq $y;
        @changed.push: %( source => $k, reason => source-reason($k), before => $x, after => $y );
    }
    my @reasons = @changed.map(*.<reason>).unique.sort.List;
    %(
        schema  => 'precache-events-1',
        kind    => 'event-diff',
        changed => @changed.List,
        count   => @changed.elems,
        reasons => @reasons,
    );
}
