unit module Precache::Snapshot;

# precomp 快照（设计文档 §6.5 / §7.5 / §9，M4 版）。
#
# 快照目录：~/.precache/snapshots/<ver>_<digest8>_<path-key>/
#   ├── manifest.json    schema / raku_version / path_key / content_set_digest /
#   │                    created_at / file_count / size_bytes / dirs / source / last_hit_at
#   └── precomp/<rel>    项目里每个 .precomp 目录的完整副本（按相对路径镜像）
#
# 核心纪律：不改失效判定——只做「快照生成 / 铺开（restore）/ GC」。
# 匹配键 = 版本 + 内容集摘要 + 路径键（三者全同才铺开）。
# 路径绑定：precomp 里嵌绝对路径，所以 path_key 含绝对路径哈希（不可跨路径复用）。

use Precache::Paths;
use JSON::Fast;
use nqp;

our constant SNAP-SCHEMA is export = 1;

my sub sha1(Str:D $s --> Str:D) { nqp::sha1($s).lc }

#| 递归列文件（相对路径，排序）；跳过 .git / .precomp / node_modules。
my sub walk-files(IO::Path $dir, Str $rel, @out) {
    my @items = try $dir.dir.List // ();
    for @items -> $p {
        my $name = $p.basename.Str;
        my $r = $rel ?? "$rel/$name" !! $name;
        if $p.d {
            next if $name eq any(<.git .precomp node_modules>);
            walk-files($p, $r, @out);
        }
        else { @out.push($r) }
    }
}

my constant SOURCE-EXT = <.rakumod .raku .pm6 .pl6 .p6 .t .rakutest>;

#| 参与编译的源文件集合（按扩展名 + META6.json）。
my sub source-files(IO::Path $project --> List) {
    my @all;
    walk-files($project, '', @all);
    @all.grep({
        my $n = $_.Str;
        $n eq 'META6.json' || $n.lc.ends-with(any(SOURCE-EXT))
    }).sort.List
}

#| 内容集摘要：对 (相对路径, 文件 sha1) 的排序清单再 sha1。
our sub content-digest(IO::Path $project --> Str:D) is export {
    my $acc = '';
    for source-files($project) -> $rel {
        my $f = $project.add($rel);
        my $txt = try $f.slurp(:enc('utf8')) // '';
        $acc ~= $rel ~ "\0" ~ sha1($txt) ~ "\n";
    }
    sha1($acc);
}

#| 路径键：os + 绝对路径哈希（precomp 内嵌绝对路径 → 不能跨路径复用）。
our sub path-key(IO::Path $project --> Str:D) is export {
    my $os = $*VM.osname.lc;
    $os = 'win' if $os.contains('win');
    $os = 'mac' if $os.contains('darwin') || $os.contains('mac');
    $os ~ '-' ~ sha1($project.absolute.Str).substr(0, 8);
}

our sub raku-version(--> Str:D) is export { $*RAKU.compiler.version.Str }

#| 快照 ID：v<raku版本>_<内容摘要前8>_<路径键>。
our sub snapshot-id(IO::Path $project --> Str:D) is export {
    'v' ~ raku-version() ~ '_' ~ content-digest($project).substr(0, 8)
      ~ '_' ~ path-key($project);
}

#| 项目里所有 .precomp 目录（相对路径 List）。
our sub precomp-dirs(IO::Path $project --> List) is export {
    my @out;
    my sub scan(IO::Path $dir, Str $rel, Int $depth) {
        return if $depth > 4;
        my @items = try $dir.dir.List // ();
        for @items -> $p {
            next unless $p.d;
            my $name = $p.basename.Str;
            my $r = $rel ?? "$rel/$name" !! $name;
            if $name eq '.precomp' { @out.push($r) }
            elsif $name eq any(<.git node_modules>) { next }
            else { scan($p, $r, $depth + 1) }
        }
    }
    scan($project, '', 1);
    @out.sort.List;
}

our sub rm-rf(IO::Path $p --> Nil) is export {
    return unless $p.e;
    if $p.d {
        my @items = try $p.dir.List // ();
        for @items -> $c { rm-rf($c) }
        try $p.rmdir;
    }
    else { try $p.unlink }
}

my sub copy-tree(IO::Path $src, IO::Path $dst) {
    if $src.d {
        $dst.mkdir unless $dst.e;
        my @items = try $src.dir.List // ();
        for @items -> $c { copy-tree($c, $dst.add($c.basename)) }
    }
    else {
        $dst.parent.mkdir unless $dst.parent.e;
        try $src.copy($dst);
    }
}

my sub tree-stats(IO::Path $p, @acc) {   # [files, bytes]
    if $p.d {
        my @items = try $p.dir.List // ();
        for @items -> $c { tree-stats($c, @acc) }
    }
    else {
        @acc[0] += 1;
        @acc[1] += ($p.s // 0);
    }
}

#| 生成快照：把项目里所有 .precomp 目录镜像进 snapshots/<id>/precomp/。
our sub create-snapshot(
    IO::Path $project,
    Str :$source = 'manual',
    --> Hash
) is export {
    my @dirs = precomp-dirs($project);
    die "Precache::Snapshot: 项目下没找到 .precomp 目录（{$project}）" unless @dirs;
    my $id = snapshot-id($project);
    my $dest = snapshots-dir.add($id);
    rm-rf($dest) if $dest.e;
    snapshots-dir.mkdir unless snapshots-dir.e;
    my $tree = $dest.add('precomp');
    for @dirs -> $rel {
        copy-tree($project.add($rel), $tree.add($rel));
    }
    my @st = 0, 0;
    tree-stats($tree, @st);
    my %manifest =
        schema             => SNAP-SCHEMA,
        raku_version       => raku-version(),
        moar_version       => $*VM.version.Str,
        path_key           => path-key($project),
        project            => $project.absolute.Str,
        content_set_digest => content-digest($project),
        created_at         => DateTime.now.Str,
        file_count         => @st[0],
        size_bytes         => @st[1],
        dirs               => @dirs,
        source             => $source,
        validated          => True,
        last_hit_at        => Nil,
    ;
    $dest.add('manifest.json').spurt(to-json(%manifest, :sorted-keys), :enc('utf8'));
    %manifest;
}

#| 铺开快照：当前项目的内容摘要 + 路径键 + 版本 都匹配才恢复；返回是否铺开。
our sub restore-snapshot(IO::Path $project --> Bool) is export {
    my $id = snapshot-id($project);
    my $dest = snapshots-dir.add($id);
    return False unless $dest.d && $dest.add('manifest.json').e;
    my $m = try from-json($dest.add('manifest.json').slurp);
    return False unless $m.defined && $m ~~ Associative;
    return False unless ($m<content_set_digest> // '') eq content-digest($project);
    my @dirs = @($m<dirs> // ());
    return False unless @dirs;
    for @dirs -> $rel {
        my $src = $dest.add('precomp').add($rel);
        next unless $src.d;
        my $target = $project.add($rel);
        rm-rf($target) if $target.e;
        copy-tree($src, $target);
    }
    $m<last_hit_at> = DateTime.now.Str;
    $dest.add('manifest.json').spurt(to-json($m, :sorted-keys), :enc('utf8'));
    True;
}

#| 列出快照（读 manifest；坏 manifest 跳过）。
our sub list-snapshots(--> List) is export {
    my @out;
    return @out.List unless snapshots-dir.d;
    my @items = try snapshots-dir.dir.List // ();
    for @items -> $d {
        next unless $d.d;
        my $mf = $d.add('manifest.json');
        next unless $mf.e;
        my $m = try from-json($mf.slurp);
        next unless $m.defined && $m ~~ Associative;
        $m<id> = $d.basename.Str;
        @out.push($m);
    }
    @out.sort({ ($^a<created_at> // '') cmp ($^b<created_at> // '') }).List;
}

#| GC：留最近 $keep 个 + 每 raku 版本至少 1 个；总量超 $max-mb 再按旧删。
#| 返回被删的快照 id 列表。
our sub gc-snapshots(
    Int:D :$keep = 3,
    Int:D :$max-mb = 100,
    --> List
) is export {
    my @all = list-snapshots().reverse.List;   # 新 → 旧
    my @removed;
    my %kept-ver;
    my $total = 0;
    my $i = 0;
    for @all -> $s {
        $i++;
        my $ver = ($s<raku_version> // '?').Str;
        my $size = ($s<size_bytes> // 0).Int;
        my Bool $drop = $i > $keep;
        $drop = False unless %kept-ver{$ver};      # 每版本至少留 1 个
        $drop = True if $i > $keep && $max-mb > 0
                     && ($total + $size) > $max-mb * 1024 * 1024;
        if $drop {
            @removed.push($s<id>);
            rm-rf(snapshots-dir.add($s<id>));
        }
        else {
            %kept-ver{$ver} = True;
            $total += $size;
        }
    }
    @removed.List;
}
