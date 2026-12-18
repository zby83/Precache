unit module Precache::Metrics;

# 请求指标（设计文档 §9 metrics.jsonl / §13.2 A5）。
#
# 每请求一行 JSON：
#   {"ts":"…","op":"eval","mode":"shared","exit_code":0,"total_ms":68,"degraded":false}
#   {"ts":"…","op":"degrade","reason":"daemon_not_running","degraded":true}
#
# 写侧两处：
#   · daemon：每个 eval 完成（done/timeout/died）后追加一行；
#   · shim：每次透明降级（degrade）追加一行，reason 标明降级原因。
# 追加写失败不影响主流程（G5：指标是附属品，不能反过来弄坏加速）。

use Precache::Paths;
use JSON::Fast;

#| 追加一行指标（自动补 ts）；写失败静默吞掉。
our sub append(%row --> Nil) is export {
    my %r = %row;
    %r<schema> = 'precache/metrics-event' unless %r<schema>.defined;
    %r<schema_version> = 1 unless %r<schema_version>.defined;
    %r<ts> = DateTime.now.Str unless %r<ts>.defined;
    try {
        metrics-file.parent.mkdir unless metrics-file.parent.e;
        my $line = to-json(%r, :sorted-keys, :!pretty) ~ "\n";
        metrics-file.spurt($line, :append, :enc('utf8'));
        CATCH { default { Nil } }
    }
}

#| 读全部指标行（坏行跳过；文件不存在 → 空表）。
our sub read(--> List) is export {
    my @rows;
    return @rows.List unless metrics-file.e;
    my $text = try metrics-file.slurp(:enc('utf8')) // '';
    return @rows.List unless $text.defined;
    for $text.lines -> $line {
        my $j = try from-json($line);
        @rows.push($j) if $j.defined && $j ~~ Associative;
    }
    @rows.List;
}

#| 汇总：count / degraded / eval_count / avg_ms / p95_ms / last_reason。
our sub summarize(--> Hash) is export {
    my @rows = read;
    my @evals = @rows.grep({ ($_<op> // '') eq 'eval' }).List;
    my @degraded = @rows.grep({ ($_<degraded> // False) ?? True !! False }).List;
    my @ms = @evals.map({ ($_<total_ms> // Nil) })
                   .grep({ $_.defined && $_ >= 0 }).List.sort;
    my $p95 = 0;
    if +@ms {
        my $idx = (+@ms - 1) * 0.95;
        $idx = ceiling($idx);
        $idx = +@ms - 1 if $idx >= +@ms;
        $p95 = @ms[$idx].Int;
    }
    my $avg = +@ms ?? (@ms.sum / +@ms).round(1) !! 0;
    my $last = @rows.tail;
    %(
        count        => +@rows,
        eval_count   => +@evals,
        degraded     => +@degraded,
        avg_ms       => $avg,
        p95_ms       => $p95,
        last_reason  => ($last<reason> // ($last<op> // '')),
    );
}
