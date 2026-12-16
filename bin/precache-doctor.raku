#!/usr/bin/env raku
# precache-doctor —— 诊断与运维（设计文档 §6.6，M5 完整版）。
#
#   precache-doctor            全检查项盘点（daemon / metrics / 快照 / 版本 / 磁盘）
#   precache-doctor --why      「为什么这次没加速」确定归因
#   precache-doctor --gc       快照清理（复用 Snapshot gc，--keep= / --max-mb=）
#   precache-doctor --check    同默认（语义化别名）

use lib $?FILE.IO.parent.parent.add('lib');
use Precache::Doctor;

my @args = @*ARGS;

if !@args || @args[0] eq any(<--help -h help>) {
    say q:to/USAGE/;
    precache-doctor            现在健康吗（全检查项盘点）
    precache-doctor --why      为什么这次没加速（确定归因）
    precache-doctor --gc       清理快照（--keep=3 --max-mb=100）
    USAGE
    exit 0;
}

if !@args || @args[0] eq '--check' {
    .say for Precache::Doctor::check();
    exit 0;
}

if @args[0] eq '--why' {
    .say for Precache::Doctor::why();
    exit 0;
}

if @args[0] eq '--gc' {
    my $keep = 3;
    my $max-mb = 100;
    for @args -> $a {
        $keep = $a.subst(/^ '--keep=' /, '').Int if $a.starts-with('--keep=');
        $max-mb = $a.subst(/^ '--max-mb=' /, '').Int if $a.starts-with('--max-mb=');
    }
    my @removed = Precache::Doctor::gc(keep => $keep, max-mb => $max-mb);
    say @removed ?? "已删 {+@removed} 个快照：{@removed.join(', ')}" !! '没有要删的快照';
    exit 0;
}

.say for Precache::Doctor::check();
