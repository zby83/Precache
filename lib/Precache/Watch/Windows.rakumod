# =============================================================================
# Precache::Watch::Windows —— ReadDirectoryChangesW 原生实现（异步 OVERLAPPED + 事件）
# =============================================================================

use NativeCall;

class OVERLAPPED is repr('CStruct') {
    has uint64 $.Internal;
    has uint64 $.InternalHigh;
    has uint32 $.Offset;
    has uint32 $.OffsetHigh;
    has uint64 $.hEvent is rw;
}

my constant BUF-SIZE = 65536;
my constant FILE-LIST-DIRECTORY = 0x0001;
my constant SHARE-ALL = 0x00000007;
my constant OPEN-EXISTING = 3;
my constant BACKUP-SEMANTICS = 0x02000000;
my constant FILE-FLAG-OVERLAPPED = 0x40000000;  # 必须异步打开，否则 ReadDirectoryChangesW 同步阻塞
my constant FILTER-ALL = 0x5F;   # FILE_NAME|DIR_NAME|ATTRIBUTES|SIZE|LAST_WRITE|CREATION

sub CreateFileA(Str $path, uint32 $access, uint32 $share, Pointer $sa, uint32 $disposition,
                uint32 $flags, Pointer $template) returns Pointer is native('kernel32') { * }
sub ReadDirectoryChangesW(Pointer $h, CArray[uint8] $buf, uint32 $len, int32 $subtree,
                          uint32 $filter, CArray[uint32] $bytes, OVERLAPPED $ov,
                          Pointer $completion) returns int32 is native('kernel32') { * }
sub CreateEventW(Pointer $attrs, int32 $manual, int32 $initial, Pointer $name)
    returns Pointer is native('kernel32') { * }
sub ResetEvent(Pointer $h) returns int32 is native('kernel32') { * }
sub WaitForSingleObject(Pointer $h, uint32 $ms) returns uint32 is native('kernel32') { * }
sub GetOverlappedResult(Pointer $h, OVERLAPPED $ov, CArray[uint32] $n, int32 $wait)
    returns int32 is native('kernel32') { * }
sub CloseHandle(Pointer $h) returns int32 is native('kernel32') { * }

my sub ru32(CArray[uint8] $b, int $o --> Int:D) {
    $b[$o].Int
        + $b[$o + 1].Int * 256
        + $b[$o + 2].Int * 65536
        + $b[$o + 3].Int * 16777216;
}

my sub decode-utf16(CArray[uint8] $b, int $start, int $bytes --> Str:D) {
    my Str $s = '';
    my int $chars = $bytes div 2;
    for 0 ..^ $chars -> $i {
        my int $o = $start + $i * 2;
        my int $code = $b[$o].Int + $b[$o + 1].Int * 256;
        $s ~= chr($code) if $code;
    }
    $s;
}

my sub action-kind(Int $action --> Str:D) {
    given $action {
        when 1 { 'added' }        # FILE_ACTION_ADDED
        when 2 { 'removed' }      # FILE_ACTION_REMOVED
        when 3 { 'modified' }     # FILE_ACTION_MODIFIED
        when 4 { 'renamed-old' }  # FILE_ACTION_RENAMED_OLD_NAME
        when 5 { 'renamed-new' }  # FILE_ACTION_RENAMED_NEW_NAME
        default { 'modified' }
    }
}

#| 解析 ReadDirectoryChangesW 缓冲区（纯函数，便于单测）。
our sub parse-win-buffer(CArray[uint8] $b, int $bytes, Str:D $root --> List:D) is export {
    my Str $base = $root.subst('\\', '/', :g).subst(rx{ '/'+ $ }, '');
    my @out;
    my int $off = 0;
    while $off + 12 <= $bytes {
        my uint32 $next = ru32($b, $off);
        my uint32 $action = ru32($b, $off + 4);
        my uint32 $name-len = ru32($b, $off + 8);
        my int $max-len = $bytes - ($off + 12);
        $name-len = $max-len if $name-len > $max-len;
        my Str $name = decode-utf16($b, $off + 12, $name-len.Int).subst('\\', '/', :g);
        if $name.chars {
            @out.push: %( path => $base ~ '/' ~ $name, kind => action-kind($action) );
        }
        last unless $next > 0;
        my int $step = $next.Int;
        last if $step <= 0;
        $off += $step;
    }
    @out.List;
}

#| 打开目录句柄并提交第一次异步 ReadDirectoryChangesW。
our sub win-open(Str:D $root --> Hash:D) is export {
    my Str $root-abs = $root.IO.absolute.Str;
    my $h = CreateFileA($root-abs, FILE-LIST-DIRECTORY, SHARE-ALL, Pointer,
                         OPEN-EXISTING, BACKUP-SEMANTICS +| FILE-FLAG-OVERLAPPED, Pointer);
    die "CreateFileA 失败：{$root-abs}" if !$h.defined || $h.Int == 0 || $h.Int == -1;
    my $ev = CreateEventW(Pointer, 1, 0, Pointer);
    die 'CreateEventW 失败' if !$ev.defined || $ev.Int == 0;
    my $ov = OVERLAPPED.new;
    $ov.hEvent = $ev.Int;
    my $buf = CArray[uint8].new(0 xx BUF-SIZE);
    my %handle = %(
        handle => $h, event => $ev, ov => $ov, buf => $buf,
        root => $root-abs.subst('\\', '/', :g).subst(rx{ '/'+ $ }, ''),
        open => True,
    );
    my $ok = ReadDirectoryChangesW($h, $buf, BUF-SIZE, 1, FILTER-ALL,
                                   CArray[uint32].new(0), $ov, Pointer);
    die 'ReadDirectoryChangesW 首次提交失败' unless $ok;
    %handle;
}

#| 最多等待 timeout-ms，返回已完成的变更事件（并重新提交下一次读取）。
our sub win-poll(%h, Int:D $timeout-ms --> List:D) is export {
    return ().List unless %h<open>;
    my uint32 $w = WaitForSingleObject(%h<event>, $timeout-ms);
    return ().List if $w != 0;   # WAIT_TIMEOUT / WAIT_FAILED
    my $n = CArray[uint32].new(0);
    my $g = GetOverlappedResult(%h<handle>, %h<ov>, $n, 0);
    my int $got = $n[0].Int;
    ResetEvent(%h<event>);
    my @ev;
    if $g && $got > 0 {
        @ev = parse-win-buffer(%h<buf>, $got, %h<root>);
    }
    my $ok = ReadDirectoryChangesW(%h<handle>, %h<buf>, BUF-SIZE, 1, FILTER-ALL,
                                   CArray[uint32].new(0), %h<ov>, Pointer);
    %h<open> = False unless $ok;
    @ev.List;
}

our sub win-close(%h --> Nil) is export {
    return unless %h<open>;
    %h<open> = False;
    try CloseHandle(%h<handle>);
    try CloseHandle(%h<event>);
}
