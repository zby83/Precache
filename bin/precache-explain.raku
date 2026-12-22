#!/usr/bin/env raku
# =============================================================================
# precache-explain —— precomp 失效归因（P2 余项）
#
# 用法：
#   precache-explain --facts=FILE [--json] [--redact] [--assert-expected]
#   precache-explain --module-log=FILE [--manifest=FILE] [--root=DIR]
#                    [--startup-json=FILE] [--json] [--redact]
# =============================================================================
use lib $?FILE.IO.parent.parent.add('lib').Str;
use JSON::Fast;
use Precache::Explain;
use Precache::Contract;
use Precache::Redact;

my Str $module-log = '';
my Str $startup-json = '';
my Str $root = '';
my Str $manifest = '';
my Str $facts = '';
my Bool $json = False;
my Bool $redact = False;
my Bool $assert-expected = False;

for @*ARGS -> $a {
    given $a.Str {
        when '--help' | '-h' {
            say '用法: precache-explain [--facts=FILE | --module-log=FILE] '
              ~ '[--manifest=FILE] [--root=DIR] [--startup-json=FILE] '
              ~ '[--json] [--redact] [--assert-expected]';
            exit 0;
        }
        when '--json' { $json = True }
        when '--redact' { $redact = True }
        when '--assert-expected' { $assert-expected = True }
        when /^ '--module-log=' (.+) $/ { $module-log = ~$0 }
        when /^ '--startup-json=' (.+) $/ { $startup-json = ~$0 }
        when /^ '--root=' (.+) $/ { $root = ~$0 }
        when /^ '--manifest=' (.+) $/ { $manifest = ~$0 }
        when /^ '--facts=' (.+) $/ { $facts = ~$0 }
        default {
            note "precache-explain: 未知参数 $a";
            exit 2;
        }
    }
}

if $module-log.chars == 0 && $startup-json.chars == 0 && $root.chars == 0
   && $manifest.chars == 0 && $facts.chars == 0 {
    note 'precache-explain: 至少提供一个输入：--facts / --module-log / --manifest / --root / --startup-json';
    exit 2;
}

my %report = try { Precache::Explain::explain(:$module-log, :$startup-json, :$root, :$manifest, :facts-file($facts)) };
if $! {
    note 'precache-explain: ' ~ $!.message;
    exit 2;
}

my Int $exit = 0;
if $assert-expected {
    my %exp = %(%report<fixture><expected> // %());
    my Str $want = (%exp<cause> // '').Str;
    if $want.chars {
        if $want ne (%report<primary_cause> // '').Str {
            note "precache-explain: expected={$want} actual={%report<primary_cause>}";
            $exit = 1;
        }
    }
    else {
        note 'precache-explain: --assert-expected 需要 fixture 带 expected.cause';
        $exit = 2;
    }
}

if $json {
    my %out = contract-json(%report);
    %out = redact-json(%out) if $redact;
    say to-json(%out, :sorted-keys);
}
else {
    my @lines = Precache::Explain::format-explain(%report);
    @lines = @lines.map({ redact-text($_) }) if $redact;
    say @lines.join("\n");
}
exit $exit;
