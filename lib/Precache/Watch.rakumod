# =============================================================================
# Precache::Watch —— 真 OS 文件监听（P3 余项）
#
# 后端：
#   windows  ReadDirectoryChangesW + OVERLAPPED + 事件（Precache::Watch::Windows）
#   inotify  Linux inotify + poll(2)（Precache::Watch::Inotify）
#   poll     纯 Raku 轮询兜底（任意平台）
#
# 失败透明降级：请求的原生后端不可用时自动回退 poll，并把原因写入 fallback_reason。
# =============================================================================

unit module Precache::Watch;
use Precache::Watch::Windows;
use Precache::Watch::Inotify;
use Precache::Events;

our sub platform-backend(--> Str:D) is export {
    return 'windows' if $*DISTRO.is-win;
    return 'inotify' if $*DISTRO.name.lc.starts-with('linux');
    'poll';
}

our sub resolve-backend(Str:D :$backend = 'auto' --> Str:D) is export {
    my Str $b = $backend.lc;
    my Str $env = (%*ENV<PRECACHE_WATCH_BACKEND> // '').lc;
    $b = $env if $b eq 'auto' && $env.chars;
    return platform-backend() if $b eq 'auto' || $b eq 'os';
    return $b if $b eq any('windows', 'inotify', 'poll');
    platform-backend();
}

my sub native-open(Str:D $backend, Str:D $root --> Hash:D) {
    if $backend eq 'windows' {
        win-open($root);
    }
    else {
        inotify-open($root);
    }
}

my sub native-poll(Str:D $backend, %native, Int:D $timeout-ms --> List:D) {
    return ().List unless %native.elems;
    if $backend eq 'windows' {
        win-poll(%native, $timeout-ms);
    }
    else {
        inotify-poll(%native, $timeout-ms);
    }
}

my sub rel-path(Str:D $abs, Str:D $root --> Str:D) {
    my Str $r = $abs.IO.relative($root).Str.subst('\\', '/', :g);
    $r;
}

my sub is-ignored(Str:D $abs, Str:D $root, @ignore --> Bool:D) {
    my Str $rel = rel-path($abs, $root);
    my Str $last = $rel.IO.basename;
    return True if $last eq any(@ignore);
    for @ignore -> $ig {
        return True if $last eq $ig || $rel eq $ig || $rel.starts-with($ig ~ '/');
    }
    False;
}

my sub tree-stamp(Str:D $root, @ignore --> Hash:D) {
    my Str $root-n = $root.subst('\\', '/', :g).subst(rx{ '/'+ $ }, '');
    my %files;
    my sub walk(IO::Path $d) {
        for $d.dir -> $e {
            if $e.d {
                next if $e.basename eq any(@ignore);
                walk($e);
            }
            else {
                my Str $abs = $e.absolute.Str.subst('\\', '/', :g);
                my Str $rel = $abs.IO.relative($root-n).Str.subst('\\', '/', :g);
                %files{$rel} = $e.modified.Str ~ ':' ~ $e.s;
            }
        }
    }
    walk($root-n.IO);
    %files;
}

#| 启动监听。返回 handle（backend/root/raw/stop/thread/native/fallback_reason）。
our sub watch-start(
    Str:D :$root = '.',
    Str:D :$backend = 'auto',
    :@ignore,
    Int:D :$debounce-ms = 200,
    --> Hash:D
) is export {
    my Str $root-abs = $root.IO.absolute.Str;
    die "目录不存在：{$root-abs}" unless $root-abs.IO.d;
    my @ig = ('.precomp', '.git', '.hg', '.svn', |@ignore.map(*.Str)).unique.List;
    my Str $req = resolve-backend(:$backend);
    my Str $actual = $req;
    my Str $fallback = '';
    my %native;
    if $req eq any('windows', 'inotify') {
        my Bool $ok = False;
        try {
            %native = native-open($req, $root-abs);
            $ok = True;
        }
        if !$ok {
            $fallback = '原生监听不可用（' ~ $req ~ '）：' ~ ($!.message.Str // '未知错误');
            $actual = 'poll';
            %native = %();
        }
    }
    my %h = %(
        root            => $root-abs,
        backend         => $actual,
        requested       => $backend,
        debounce_ms     => $debounce-ms,
        ignore          => @ig,
        stop            => Channel.new,
        raw             => Channel.new,
        native          => %native,
        fallback_reason => $fallback,
        error           => '',
    );
    %h<thread> = Thread.start(-> {
        if $actual eq 'poll' {
            my %prev = tree-stamp($root-abs, @ig);
            loop {
                last if %h<stop>.poll.defined;
                sleep 0.2;
                my %cur = tree-stamp($root-abs, @ig);
                for %cur.keys.sort -> $p {
                    my Bool $is-new = !(%prev{$p}:exists);
                    if $is-new || %prev{$p} ne %cur{$p} {
                        %h<raw>.send(%( path => $root-abs ~ '/' ~ $p, kind => $is-new ?? 'added' !! 'modified' ));
                    }
                }
                for %prev.keys.sort -> $p {
                    %h<raw>.send(%( path => $root-abs ~ '/' ~ $p, kind => 'removed' )) if !(%cur{$p}:exists);
                }
                %prev = %cur;
            }
        }
        else {
            loop {
                last if %h<stop>.poll.defined;
                my @ev;
                try { @ev = native-poll($actual, %native, 250); }
                for @ev -> $e {
                    next if is-ignored($e<path>.Str, $root-abs, @ig);
                    %h<raw>.send(%( path => $e<path>.Str, kind => ($e<kind> // 'modified').Str ));
                }
            }
        }
        try %h<raw>.close;
    });
    %h;
}

#| 取下一批变更（去抖；超时返回空列表）。返回按 path 去重后的事件列表。
our sub watch-next(%h, Int:D :$timeout-ms = 2000 --> List:D) is export {
    my Instant $deadline = now + $timeout-ms / 1000;
    my Num $debounce = (%h<debounce_ms>.Int // 200) / 1000e0;
    my %last;
    my Instant $last-at = now;
    my Bool $got = False;
    loop {
        while (my $ev = %h<raw>.poll).defined {
            %last{$ev<path>} = $ev;
            $last-at = now;
            $got = True;
        }
        last if $got && (now - $last-at) >= $debounce;
        last if now >= $deadline;
        last if %h<raw>.closed && !$got;
        sleep 0.01;
    }
    %last.values.sort(*.<path>).List;
}

#| 非阻塞排空当前已到达的变更（daemon 主循环用）。
our sub watch-drain(%h --> List:D) is export {
    my %last;
    while (my $ev = %h<raw>.poll).defined { %last{$ev<path>} = $ev; }
    %last.values.sort(*.<path>).List;
}

#| 停止监听并释放原生资源（线程最多等 3 秒）。
our sub watch-stop(%h --> Nil) is export {
    try %h<stop>.send(True) unless %h<stop>.closed;
    if %h<thread>.defined {
        my $t = %h<thread>;
        my $done = start { $t.finish };
        await Promise.anyof($done, Promise.in(3));
    }
    if %h<native>.elems {
        if %h<backend> eq 'windows' { try win-close(%h<native>) }
        elsif %h<backend> eq 'inotify' { try inotify-close(%h<native>) }
    }
    try %h<raw>.close unless %h<raw>.closed;
    Nil;
}

#| 一次性监听：在 timeout-ms 内等待第一批变更后自动停止。
#| events=True 时同时在监听窗口前后比对 Precache::Events 事件源（git/lockfile/RakuPM/runtime），
#| 事件源变化也会写入 event_diff 并使 timed_out=false（文件监听可能忽略 .git/lockfile 等路径）。
our sub watch-once(
    Str:D :$root = '.',
    Int:D :$timeout-ms = 5000,
    Int:D :$debounce-ms = 150,
    Str:D :$backend = 'auto',
    :@ignore,
    Bool :$events = False,
    Str:D :$rakupm-home = '',
    --> Hash:D
) is export {
    my %h = watch-start(:$root, :$backend, :$debounce-ms, :@ignore);
    my Str $root-abs-str = %h<root>;
    my %ev0 = ();
    if $events {
        try { %ev0 = event-stamps(root => $root-abs-str, :$rakupm-home) };
    }
    my List $changes = ().List;
    my Str $err = '';
    try { $changes = watch-next(%h, :$timeout-ms); }
    if $! { $err = $!.message.Str }
    my %ed = %();
    if $events {
        my %ev1 = ();
        try { %ev1 = event-stamps(root => $root-abs-str, :$rakupm-home) };
        %ed = event-diff(%ev0, %ev1);
    }
    my Str $be = %h<backend>;
    my Str $fb = %h<fallback_reason>;
    my Str $root-abs = %h<root>;
    watch-stop(%h);
    my Int $event-count = (%ed<count> // 0).Int;
    %(
        schema          => 'precache-watch-1',
        kind            => 'watch-once',
        ok              => $err.chars == 0,
        root            => $root-abs,
        backend         => $be,
        requested       => $backend,
        debounce_ms     => $debounce-ms,
        timed_out       => ($changes.elems == 0 && $event-count == 0),
        changes         => $changes.List,
        events_enabled  => $events,
        event_diff      => %ed,
        fallback_reason => $fb,
        error           => $err,
    );
}
