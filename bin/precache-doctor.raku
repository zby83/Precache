#!/usr/bin/env raku
# precache-doctor —— 诊断与运维（设计文档 §6.6）。
# v0.1.0 骨架版：只做「状态盘点」；--why 归因（M5）/ --gc 清理（M4）留待后续里程碑。

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Paths;
use JSON::Fast;

my @args = @*ARGS;

if @args && @args[0] eq any(<--help -h help>) {
    say q:to/USAGE/;
    precache-doctor            现在健康吗（状态盘点）
    precache-doctor --why      为什么这次没加速（M5 待实现）
    precache-doctor --gc       清理过期快照（M4 待实现）
    USAGE
    exit 0;
}

my $root = Precache::Paths::precache-root;
say "Precache 状态（v0.1.0 骨架版）";
say "  home: {$root}";

my $rt := Precache::Paths::runtime-file;
if $rt.e {
    my $j = try from-json($rt.slurp);
    if $j.defined && $j ~~ Associative {
        say "  runtime.json: pid={$j<pid> // '?'} port={$j<port> // '?'}"
          ~ " proto={$j<proto> // '?'} started_at={$j<started_at> // '?'}";
    }
    else {
        say "  runtime.json: 无法解析（daemon 会重建）";
    }
}
else {
    say "  daemon: not running（无 runtime.json → 客户端走降级直跑，L2）";
}

my $snaps = Precache::Paths::snapshots-dir;
my @items = $snaps.e ?? $snaps.dir.grep({ .d }).List !! ();
say "  snapshots: {@items.elems} 个";
for @items -> $d {
    say "    · {$d.basename}";
}

if @args && @args[0] eq '--why' {
    say "  --why: 待 M5 实现（按设计文档 §6.6 输出确定归因）";
}
if @args && @args[0] eq '--gc' {
    say "  --gc: 待 M4 实现（保留最近 3 个快照 + 每版本 1 个，上限 100 MB）";
}
