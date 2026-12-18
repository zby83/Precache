#!/usr/bin/env raku
# precache-doctor —— 诊断与运维（设计文档 §6.6，M5 完整版）。
#
#   precache-doctor            全检查项盘点（daemon / metrics / 快照 / 版本 / 磁盘）
#   precache-doctor --why      「为什么这次没加速」确定归因
#   precache-doctor --gc       快照清理（复用 Snapshot gc，--keep= / --max-mb=）
#   precache-doctor --check    同默认（语义化别名）

use lib $?FILE.IO.parent.parent.add('lib');
use JSON::Fast;
use Precache::Doctor;
use Precache::Contract;

my Bool $as-json = ?@*ARGS.grep({ $_ eq '--json' });
my @args = @*ARGS.grep({ $_ ne '--json' }).List;

if !@*ARGS.elems || (@args && @args[0] eq any(<--help -h help>)) {
    say q:to/USAGE/;
    precache-doctor            现在健康吗（全检查项盘点）
    precache-doctor --why      为什么这次没加速（确定归因）
    precache-doctor --gc       清理快照（--keep=3 --max-mb=100）
    precache-doctor --json     机器可读 JSON（check / --why / --gc；schema=precache-doctor-1）
    USAGE
    exit 0;
}

if @args[0] eq '--why' {
    if $as-json {
        say to-json(contract-json(%(Precache::Doctor::why-json())), :sorted-keys);
    }
    else {
        .say for Precache::Doctor::why();
    }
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
    if $as-json {
        say to-json(contract-json(%(
            schema => 'precache-doctor-1', kind => 'gc', ok => True,
            removed => @removed.List, removed_count => @removed.elems,
        )), :sorted-keys);
    }
    else {
        say @removed ?? "已删 {+@removed} 个快照：{@removed.join(', ')}" !! '没有要删的快照';
    }
    exit 0;
}

if !@args || @args[0] eq '--check' {
    if $as-json {
        say to-json(contract-json(%(Precache::Doctor::check-json())), :sorted-keys);
    }
    else {
        .say for Precache::Doctor::check();
    }
    exit 0;
}

if $as-json {
    say to-json(contract-json(%(
        schema => 'precache-doctor-1', kind => 'error', ok => False,
        error => "未知参数：{@args[0]}",
    )), :sorted-keys);
    exit 2;
}
.say for Precache::Doctor::check();
