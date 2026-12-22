# =============================================================================
# Precache::Watch::InotifyParser —— inotify 事件缓冲区解析（纯函数，跨平台单测）
# =============================================================================

unit module Precache::Watch::InotifyParser;

constant IN-MODIFY = 0x00000002;
constant IN-CLOSE-WRITE = 0x00000008;
constant IN-MOVED-FROM = 0x00000040;
constant IN-MOVED-TO = 0x00000080;
constant IN-CREATE = 0x00000100;
constant IN-DELETE = 0x00000200;
constant IN-ISDIR = 0x04000000;
constant IN-IGNORED = 0x00008000;

my sub rb32(Buf $b, int $o --> Int:D) {
    $b[$o].Int + $b[$o + 1].Int * 256 + $b[$o + 2].Int * 65536 + $b[$o + 3].Int * 16777216;
}

my sub kind-of(uint32 $mask --> Str:D) {
    return 'ignored' if ($mask +& IN-IGNORED) != 0;
    return 'added' if ($mask +& (IN-CREATE +| IN-MOVED-TO)) != 0;
    return 'removed' if ($mask +& (IN-DELETE +| IN-MOVED-FROM)) != 0;
    return 'modified' if ($mask +& (IN-MODIFY +| IN-CLOSE-WRITE)) != 0;
    'modified';
}

#| 解析一个 read(fd) 得到的原始缓冲区。%wd-map 把 wd 映射到目录路径（用于拼相对/绝对路径）。
our sub parse-inotify-buffer(Buf:D $data, :%wd-map = %() --> List:D) is export {
    my @out;
    my int $off = 0;
    my int $total = $data.elems;
    while $off + 16 <= $total {
        my uint32 $wd = rb32($data, $off);
        my uint32 $mask = rb32($data, $off + 4);
        my uint32 $cookie = rb32($data, $off + 8);
        my uint32 $len = rb32($data, $off + 12);
        my int $len-i = $len.Int;
        $len-i = $total - ($off + 16) if $off + 16 + $len-i > $total;
        my Str $name = '';
        if $len-i > 0 {
            my $raw = $data.subbuf($off + 16, $len-i);
            $name = $raw.decode('utf-8').subst("\0", '', :g);
        }
        my Str $base = %wd-map{$wd}:exists ?? %wd-map{$wd}.Str !! '';
        my Str $path = '';
        if $name.chars {
            $path = $base.chars ?? ($base ~ '/' ~ $name) !! $name;
        }
        else {
            $path = $base;
        }
        @out.push: %(
            wd       => $wd.Int,
            mask     => $mask.Int,
            cookie   => $cookie.Int,
            kind     => kind-of($mask),
            name     => $name,
            path     => $path,
            is_dir   => (($mask +& IN-ISDIR) != 0),
        );
        $off += 16 + $len-i;
    }
    @out.List;
}
