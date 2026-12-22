#!/usr/bin/env raku
# precache-doctor —— 诊断与运维（设计文档 §6.6，M5 完整版）。
#
#   precache-doctor            全检查项盘点（daemon / metrics / 快照 / 版本 / 磁盘）
#   precache-doctor --why      「为什么这次没加速」确定归因
#   precache-doctor --gc       快照清理（复用 Snapshot gc，--keep= / --max-mb=）
#   precache-doctor --check    同默认（语义化别名）
#   precache-doctor --precomp  precomp 归因（与 precache explain 共用引擎；
#                              --module-log= --manifest= --root= --facts= --redact）

use lib $?FILE.IO.parent.parent.add('lib');
use JSON::Fast;
use Precache::Doctor;
use Precache::Explain;
use Precache::Contract;
use Precache::Redact;

my Bool $as-json = ?@*ARGS.grep({ $_ eq '--json' });
my Bool $redact = ?@*ARGS.grep({ $_ eq '--redact' });
my @args = @*ARGS.grep({ $_ ne '--json' && $_ ne '--redact' }).List;

if !@*ARGS.elems || (@args && @args[0] eq any(<--help -h help>)) {
    say q:to/USAGE/;
    precache-doctor            现在健康吗（全检查项盘点）
    precache-doctor --why      为什么这次没加速（确定归因）
    precache-doctor --gc       清理快照（--keep=3 --max-mb=100）
    precache-doctor --precomp  precomp 失效归因（--module-log= --manifest= --root= --facts=）
    precache-doctor --json     机器可读 JSON（check / --why / --gc / --precomp；schema=precache-doctor-1）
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

if @args[0] eq '--precomp' {
    my Str $module-log = '';
    my Str $startup-json = '';
    my Str $root = '';
    my Str $manifest = '';
    my Str $facts = '';
    for @args[1 .. *] -> $a {
        given $a.Str {
            when /^ '--module-log=' (.+) $/ { $module-log = ~$0 }
            when /^ '--startup-json=' (.+) $/ { $startup-json = ~$0 }
            when /^ '--root=' (.+) $/ { $root = ~$0 }
            when /^ '--manifest=' (.+) $/ { $manifest = ~$0 }
            when /^ '--facts=' (.+) $/ { $facts = ~$0 }
            default {
                note "precache-doctor: 未知参数 $a";
                exit 2;
            }
        }
    }
    if $module-log.chars == 0 && $startup-json.chars == 0 && $root.chars == 0
       && $manifest.chars == 0 && $facts.chars == 0 {
        note 'precache-doctor --precomp: 至少提供一个输入：--facts / --module-log / --manifest / --root / --startup-json';
        exit 2;
    }
    my %res = try { Precache::Doctor::precomp(:$module-log, :$startup-json, :$root, :$manifest, :$facts) };
    if $! {
        note 'precache-doctor: ' ~ $!.message;
        exit 2;
    }
    if $as-json {
        my %out = contract-json(%res);
        %out = redact-json(%out) if $redact;
        say to-json(%out, :sorted-keys);
    }
    else {
        my @lines = Precache::Explain::format-explain(%(%res<precomp>));
        @lines = @lines.map({ redact-text($_) }) if $redact;
        say @lines.join("\n");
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
