unit module Precache::Manifest;

# RakuPM 预编译包 manifest 的消费侧校验器（工具链整合 T3.1 / §4.2）。
#
# 与 RakuPM::PrecompManifest 共享 JSON 契约（schema=1），但 Precache 独立实现：
#   - 不依赖 RakuPM 模块/CLI（只读 manifest.json + bundle 文件）；
#   - 平台五键（raku/moar/backend/os/arch）与 tag 必须匹配当前运行时；
#   - bundle_id 可复算（防篡改/旧缓存误用）；
#   - provides.*.precomp 文件必须存在；
#   - precomp_ok=false（编译失败/未预编译）一律拒绝 → 调用方回退直跑。
#
# 任何失败都不 die：返回 %(ok, reason, code, manifest, bundle-dir, include, preload, ...)。

use JSON::Fast;
use nqp;

my sub sha1(Str:D $s --> Str:D) { nqp::sha1($s).lc }

my sub strip-v(Str $s --> Str:D) { $s.trim.subst(/^ 'v'/, '') }

sub normalize-arch(Str $raw --> Str:D) {
    given $raw.trim.lc {
        when 'x86_64' | 'x64' | 'amd64' | 'x86-64' { 'x64' }
        when 'aarch64' | 'arm64' | 'arm64e'          { 'arm64' }
        when 'i386' | 'i686' | 'x86' | 'ia32'        { 'x86' }
        default { $raw.trim.lc.subst(/<-[\w]>/, '', :g) || 'unknown' }
    }
}

sub platform-os(--> Str:D) {
    my $n = $*VM.osname.lc;
    return 'win'   if $n.contains('win') || $n.contains('mswin');
    return 'mac'   if $n.contains('darwin') || $n.contains('mac');
    return 'linux' if $n.contains('linux');
    return 'win'   if $*DISTRO.?is-win;
    my $dn = ($*DISTRO.name // '').lc;
    return 'win' if $dn.contains('win');
    return 'mac' if $dn.contains('darwin') || $dn.contains('macos');
    'linux';
}

#| 当前运行时平台 Hash（与 RakuPM precomp-platform 同口径）。
our sub current-platform(--> Hash) is export {
    my Str $raku = strip-v($*RAKU.compiler.version.Str);
    my Str $moar = strip-v($*VM.version.Str);
    my Str $be   = $*VM.name.Str.lc;
    my Str $os   = platform-os();
    my Str $arch = normalize-arch($*KERNEL.hardware.Str);
    my Str $tag  = "raku-{$raku}_moar-{$moar}_{$be}_{$os}-{$arch}";
    %( raku => $raku, moar => $moar, backend => $be, os => $os, arch => $arch, tag => $tag );
}

sub platform-tag(%p --> Str:D) {
    my $t = (%p<tag> // '').Str;
    return $t if $t.chars;
    "raku-{%p<raku> // ''}_moar-{%p<moar> // ''}_{%p<backend> // 'moar'}_{%p<os> // 'linux'}-{%p<arch> // 'x64'}";
}

#| bundle_id 复算（与 RakuPM::PrecompManifest::bundle-id 字段与序列化完全一致）。
our sub bundle-id(%m --> Str:D) is export {
    my %plat = %m<platform> // %();
    my %facts = %(
        schema         => (%m<schema> // 0).Int,
        package        => (%m<package> // '').Str,
        version        => (%m<version> // '').Str,
        auth           => (%m<auth> // '').Str,
        platform       => %( raku => (%plat<raku> // '').Str, moar => (%plat<moar> // '').Str,
                             backend => (%plat<backend> // '').Str, os => (%plat<os> // '').Str,
                             arch => (%plat<arch> // '').Str, tag => (%plat<tag> // '').Str ),
        source_digest  => (%m<source_digest> // '').Str,
        deps_digest    => (%m<deps_digest> // '').Str,
        entry          => (%m<entry> // '').Str,
        mode           => (%m<mode> // 'eval').Str,
        preload        => @(%m<preload> // ()).map(*.Str).List,
        isolation      => (%m<isolation> // 'auto').Str,
        provides       => (%m<provides> // %()).Hash,
        bins           => @(%m<bins> // ()).List,
    );
    my $prof = %m<profiles>;
    %facts<profiles> = $prof.Hash if $prof ~~ Hash && $prof.elems;
    'sha1:' ~ sha1(to-json(%facts, :sorted-keys));
}

sub fail(Str $code, Str $reason, $m = Nil --> Hash) {
    %( ok => False, code => $code, reason => $reason, manifest => $m,
       bundle-dir => '', include => (), preload => (), provides => %(), bundle_id => '',
       package => '', version => '', platform => '', platform-map => %() );
}

#| 校验 manifest 文件（:platform 可注入，供测试跨平台）。返回校验结果 Hash。
our sub validate-manifest-file(IO::Path $path, Hash :$platform --> Hash) is export {
    return fail('manifest_missing', "manifest 不存在：{$path}") unless $path.defined && $path.f;
    my $raw = try $path.slurp(:enc('utf8'));
    return fail('manifest_corrupt', 'manifest 不可读') unless $raw.defined;
    my $m = try from-json($raw);
    return fail('manifest_corrupt', 'manifest 不是合法 JSON 对象')
        unless $m.defined && $m ~~ Hash && $m.elems;
    validate-manifest-hash($m, :$path, :$platform);
}

#| 校验内存中的 manifest Hash（:path 提供时校验同目录 bundle 文件）。
our sub validate-manifest-hash(%m, IO::Path :$path, Hash :$platform --> Hash) is export {
    my %cur = $platform.defined ?? $platform !! current-platform();

    my $schema = %m<schema>;
    return fail('manifest_schema', 'manifest schema 不是 1', %m)
        unless $schema.defined && ($schema ~~ Int || $schema.Str ~~ /^ \d+ $/) && $schema.Int == 1;
    for <package version bundle_id source_digest deps_digest> -> $k {
        return fail('manifest_fields', "manifest 缺少字段 {$k}", %m)
            unless (%m{$k} // '') ~~ Str && (%m{$k} // '').chars;
    }
    my $pl = %m<platform>;
    return fail('manifest_fields', 'manifest 缺少 platform 对象', %m)
        unless $pl ~~ Hash && $pl.elems;
    my %p = $pl;
    for <raku moar backend os arch tag> -> $k {
        return fail('manifest_fields', "manifest platform.{$k} 缺失", %m)
            unless (%p{$k} // '').Str.chars;
    }

    # bundle_id 可复算（防篡改）
    my $calc = bundle-id(%m);
    return fail('manifest_bundle_id', "bundle_id 不匹配（manifest={%m<bundle_id>}，复算={$calc}）", %m)
        unless $calc eq %m<bundle_id>.Str;

    # 平台五键 + tag
    for <raku moar backend os arch> -> $k {
        my $mv = (%p{$k} // '').Str;
        my $cv = (%cur{$k} // '').Str;
        return fail('manifest_platform', "平台 {$k} 不匹配（manifest={$mv}，当前={$cv}）", %m)
            unless $mv eq $cv;
    }
    my $ctag = platform-tag(%cur);
    return fail('manifest_platform', "平台 tag 不匹配（manifest={%p<tag>}，当前={$ctag}）", %m)
        unless (%p<tag> // '').Str eq $ctag;

    # bundle 目录：manifest 同目录；文件名/路径 tag 也应一致（三层布局）
    my IO::Path $bdir = $path.defined ?? $path.parent !! IO::Path;
    if (%m<precomp_ok> // True) == False {
        my $e = (%m<precomp_error> // '编译失败').Str;
        return fail('manifest_no_precomp', "bundle 无预编译产物（precomp_ok=false）：{$e}", %m);
    }
    return fail('manifest_invalid', 'manifest 路径未知，无法校验 bundle 文件', %m)
        unless $path.defined;
    my $tag-dir = $bdir.parent.basename.Str;
    return fail('manifest_platform', "bundle 所在平台目录（{$tag-dir}）与 manifest tag（{%p<tag>}）不一致", %m)
        unless $tag-dir eq (%p<tag> // '').Str;

    my %prov = (%m<provides> // %());
    return fail('manifest_fields', 'manifest provides 为空或不是对象', %m)
        unless %prov ~~ Hash && %prov.elems;

    # 可选 semantic profiles（profile-exec）：adapter 必须在 provides；match 为声明式 argv 模式
    my %profiles-check;
    if (%m<profiles> // Nil).defined {
        my $profs = %m<profiles>;
        return fail('manifest_profile', 'manifest profiles 不是对象', %m)
            unless $profs ~~ Hash;
        for $profs.kv -> $pn, $p {
            return fail('manifest_profile', "profile {$pn} 不是对象", %m)
                unless $p ~~ Hash;
            my $ad = $p<adapter>;
            return fail('manifest_profile', "profile {$pn} 缺 adapter.module/handler", %m)
                unless $ad ~~ Hash && ($ad<module> // '') ~~ Str && ($ad<module> // '').chars
                    && ($ad<handler> // '') ~~ Str
                    && ($ad<handler> // '').match(/^ <[A..Z a..z _]> <[A..Z a..z 0..9 _ -]>* $/);
            return fail('manifest_profile', "profile {$pn} adapter 模块 {$ad<module>} 不在 manifest provides 中", %m)
                unless %prov{$ad<module>}:exists;
            return fail('manifest_profile', "profile {$pn} protocol 不受支持（仅 1）", %m)
                unless ($p<protocol> // 1) ~~ Int && ($p<protocol> // 1) == 1;
            my Str $iso = ($p<isolation> // 'auto').Str;
            return fail('manifest_profile', "profile {$pn} isolation 非法：{$iso}", %m)
                unless $iso (elem) <auto shared recycled isolated>;
            my $match = $p<match>;
            return fail('manifest_profile', "profile {$pn} 缺 match.argv 模式", %m)
                unless $match ~~ Hash && ($match<argv> // Nil) ~~ Positional && ($match<argv> // ()).elems;
            for @($match<argv>) -> $pat {
                return fail('manifest_profile', "profile {$pn} match.argv 元素须为字符串或 bind 描述符", %m)
                    unless $pat ~~ Str || ($pat ~~ Hash && ($pat<bind> // '') ~~ Str && ($pat<bind> // '').chars);
            }
            %profiles-check{$pn.Str} = $p;
        }
    }

    my @missing;
    for %prov.kv -> $mod, $info {
        my $pc = ($info ~~ Hash ?? ($info<precomp> // '') !! '').Str;
        if !$pc.chars || !$bdir.add($pc).f {
            @missing.push: "{$mod}（{$pc}）";
        }
    }
    return fail('precomp_missing', 'provides.precomp 文件缺失：' ~ @missing.join(', '), %m)
        if @missing.elems;

    # include 根：manifest 显式 precomp_include，或由 precomp/source 推导
    my Str $inc-rel = (%m<precomp_include> // '').Str;
    unless $inc-rel.chars {
        my $first = %prov.values[0];
        my $src = ($first ~~ Hash ?? ($first<source> // '') !! '').Str;
        my $pc  = ($first ~~ Hash ?? ($first<precomp> // '') !! '').Str;
        if $src.chars && $pc.ends-with($src) {
            my $prefix = $pc.substr(0, $pc.chars - $src.chars);   # e.g. "precomp/"
            my $top = $src.split('/')[0];                         # e.g. "lib"
            $inc-rel = $prefix ~ $top;
        }
    }
    my $inc-dir = $inc-rel.chars ?? $bdir.add($inc-rel) !! IO::Path;
    return fail('precomp_missing', "预编译 include 目录缺失（{$inc-rel}）", %m)
        unless $inc-rel.chars && $inc-dir.d;

    my @preload = @(%m<preload> // ()).map(*.Str).grep(*.chars).List;
    my %summary = %(
        bundle_id    => %m<bundle_id>.Str,
        package      => %m<package>.Str,
        version      => %m<version>.Str,
        platform     => (%p<tag> // '').Str,
        preload      => @preload.elems,
        preload_list => @preload,
        entry        => (%m<entry> // '').Str,
        mode         => (%m<mode> // 'eval').Str,
        isolation    => (%m<isolation> // 'auto').Str,
        source_digest => %m<source_digest>.Str,
        install_root => (%m<install_root> // '').Str,
        manifest     => $path.absolute.Str,
    );
    %( ok => True, code => 'ok', reason => '', manifest => %m,
       bundle-dir => $bdir.absolute.Str, include => ($inc-dir.absolute.Str,),
       preload => @preload, provides => %prov, profiles => %profiles-check,
       bundle_id => %m<bundle_id>.Str,
       package => %m<package>.Str, version => %m<version>.Str,
       platform => (%p<tag> // '').Str, platform-map => %p,
       isolation => (%m<isolation> // 'auto').Str,
       install-root => (%m<install_root> // '').Str,
       summary => %summary );
}

#| 声明式 argv 匹配：按 manifest profiles 的 match.argv（字面量 Str 或 {bind:name}）。
#| exact 默认 true；命中返回 %(ok, name, profile, binds)，否则 ok=False。
our sub match-profile(%m, @argv --> Hash) is export {
    my $profs = %m<profiles>;
    return %( ok => False, name => '', profile => %(), binds => %() )
        unless $profs ~~ Hash && $profs.elems;
    for $profs.keys.sort -> $pn {
        my $p = $profs{$pn};
        next unless $p ~~ Hash;
        my $match = $p<match>;
        next unless $match ~~ Hash && ($match<argv> // Nil) ~~ Positional;
        my @pat = @($match<argv>);
        my Bool $exact = ($match<exact> // True) ?? True !! False;
        if $exact {
            next unless @argv.elems == @pat.elems;
        }
        else {
            next unless @argv.elems >= @pat.elems;
        }
        my %binds;
        my Bool $ok = True;
        for ^@pat.elems -> $i {
            my $want = @pat[$i];
            my Str $got = (@argv[$i] // '').Str;
            if $want ~~ Str {
                unless $got eq $want { $ok = False; last }
            }
            elsif $want ~~ Hash && ($want<bind> // '') ~~ Str {
                %binds{$want<bind>.Str} = $got;
            }
            else { $ok = False; last }
        }
        next unless $ok;
        return %( ok => True, name => $pn.Str, profile => $p, binds => %binds );
    }
    %( ok => False, name => '', profile => %(), binds => %() );
}
