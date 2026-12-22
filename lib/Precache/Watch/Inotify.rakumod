# =============================================================================
# Precache::Watch::Inotify —— Linux inotify 原生实现（poll(2) 超时 + 递归 watch）
#
# 注意：本分支在 Windows 上不会被加载（Precache::Watch 按平台 require）；
# 解析逻辑在 Precache::Watch::InotifyParser（纯 Raku，跨平台单测覆盖）。
# Linux 上的原生调用由 t/25 的 Linux 分支用例验证（非 Linux 自动 skip）。
# =============================================================================

use NativeCall;
use Precache::Watch::InotifyParser;

class POLLFD is repr('CStruct') {
    has int32 $.fd;
    has int16 $.events;
    has int16 $.revents;
}

constant POLLIN = 0x0001;
constant IN-MASK = 0x2 +| 0x4 +| 0x8 +| 0x40 +| 0x80 +| 0x100 +| 0x200 +| 0x400 +| 0x800;
my constant BUF-SIZE = 65536;

sub inotify_init1(int32 $flags) returns int32 is native('libc.so.6') { * }
sub inotify_add_watch(int32 $fd, Str $path, uint32 $mask) returns int32 is native('libc.so.6') { * }
sub inotify-rm-watch(int32 $fd, int32 $wd) returns int32 is native('libc.so.6') is symbol('inotify_rm_watch') { * }
sub c-poll(POLLFD $fds, uint64 $nfds, int32 $timeout) returns int32 is native('libc.so.6') is symbol('poll') { * }
sub c-read(int32 $fd, CArray[uint8] $buf, uint64 $count) returns int64 is native('libc.so.6') is symbol('read') { * }
sub c-close(int32 $fd) returns int32 is native('libc.so.6') is symbol('close') { * }

our sub inotify-open(Str:D $root --> Hash:D) is export {
    my Str $root-abs = $root.IO.absolute.Str.subst('\\', '/', :g).subst(rx{ '/'+ $ }, '');
    die "目录不存在：{$root-abs}" unless $root-abs.IO.d;
    my int32 $fd = inotify_init1(0);
    die 'inotify_init1 失败' if $fd < 0;
    my %wd-map;
    my @fail;
    my sub add-dir(IO::Path $d) {
        my Str $p = $d.absolute.Str.subst('\\', '/', :g).subst(rx{ '/'+ $ }, '');
        my int32 $wd = inotify_add_watch($fd, $p, IN-MASK);
        if $wd < 0 {
            @fail.push($p);
            return;
        }
        %wd-map{$wd.Int} = $p;
        for $d.dir -> $e {
            next unless $e.d;
            my Str $bn = $e.basename;
            next if $bn eq any('.precomp', '.git', '.hg', '.svn');
            add-dir($e);
        }
    }
    add-dir($root-abs.IO);
    die "inotify_add_watch 失败：{@fail[0]}" if @fail.elems;
    %( fd => $fd.Int, wd-map => %wd-map, root => $root-abs, buf => CArray[uint8].new(0 xx BUF-SIZE), open => True );
}

our sub inotify-poll(%h, Int:D $timeout-ms --> List:D) is export {
    return ().List unless %h<open>;
    my $pfd = CArray[POLLFD].new(POLLFD.new(:fd(%h<fd>.Int), :events(POLLIN), :revents(0)));
    my int32 $pr = c-poll($pfd, 1, $timeout-ms);
    return ().List if $pr <= 0;
    return ().List if ($pfd[0].revents.Int +& POLLIN) == 0;
    my int64 $n = c-read(%h<fd>.Int, %h<buf>, BUF-SIZE);
    return ().List if $n <= 0;
    my $raw = Buf.new;
    for 0 ..^ $n.Int -> $i { $raw.push(%h<buf>[$i].Int) }
    my $root = %h<root>;
    parse-inotify-buffer($raw, :wd-map(%h<wd-map>)).map(-> $e {
        my Str $p = $e<path>.Str;
        $p = $root ~ '/' ~ $p unless $p.starts-with($root) || $p.chars == 0;
        %( path => $p, kind => $e<kind>, is_dir => $e<is_dir> );
    }).List;
}

our sub inotify-close(%h --> Nil) is export {
    return unless %h<open>;
    %h<open> = False;
    try c-close(%h<fd>.Int);
}
