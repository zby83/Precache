# =============================================================================
# Precache::Redact —— 输出脱敏：把绝对路径替换为稳定占位符。
#
# 目的：xray / explain / bench / doctor 的报告要贴到 CI 日志、issue、PR 里时，
# 不希望泄露本机用户名 / 工作目录。只做「路径 → 占位符」的确定性替换：
#   <HOME>  用户家目录（$*HOME）
#   <WORK>  当前工作目录（$*CWD）
#   <TMP>   临时目录（$*TMPDIR）
#   <PATH>  其它绝对路径（Windows 盘符路径 / POSIX 绝对路径）
# 保持 JSON 结构与字段名不变；不触碰模块名、版本号、错误码等非路径文本。
# =============================================================================
unit module Precache::Redact;

use nqp;

sub root-pairs(--> List:D) {
    my @pairs;
    my @roots = (
        ($*HOME.defined ?? $*HOME.Str !! '', '<HOME>'),
        ($*CWD.defined ?? $*CWD.Str !! '', '<WORK>'),
        ($*TMPDIR.defined ?? $*TMPDIR.Str !! '', '<TMP>'),
    );
    for @roots -> $r {
        my Str $path = $r[0].Str;
        next unless $path.chars > 1;
        @pairs.push([$path, $r[1]]);
        my Str $fwd = $path.subst('\\', '/', :g);
        @pairs.push([$fwd, $r[1]]) if $fwd ne $path;
    }
    # 长路径优先替换（避免子路径先被吃掉一部分）
    @pairs.sort({ $^b[0].chars <=> $^a[0].chars }).List;
}

sub redact-posix-paths(Str:D $s --> Str:D) {
    my Str $orig = $s;
    $s.subst(
        rx{ '/' <[A..Z a..z 0..9 _.~\-]> <-[\s"'<>|,;:()\[\]{}]>* },
        -> $m {
            my Int $i = $m.from;
            if $i == 0 {
                '<PATH>';
            }
            else {
                my Str $prev = $orig.substr($i - 1, 1);
                # 前一个字符是字母/数字/_ . : / > - 说明是相对路径或 URL 片段，保持原样
                ($prev ~~ rx{ <[A..Z a..z 0..9 _ . : / > \-]> }) ?? $m.Str !! '<PATH>';
            }
        },
        :g
    );
}

#| 文本脱敏：已知根 → 占位符；其余绝对路径 → <PATH>。
our sub redact-text(Str:D $s, :@roots --> Str:D) is export {
    return $s unless $s.chars;
    my Str $out = $s;
    my @pairs = @roots.elems ?? @roots.List !! root-pairs();
    for @pairs -> $p {
        my Str $from = $p[0].Str;
        my Str $to = $p[1].Str;
        next unless $from.chars > 1;
        $out = $out.subst($from, $to, :g);
    }
    # Windows 盘符绝对路径（排除已替换的占位符）
    $out = $out.subst(
        rx{ <!after <[A..Z a..z 0..9]>> <[A..Z a..z]> ':' ['\\' | '/'] <-[\s"'<>|,;:()\[\]{}]>+ },
        '<PATH>', :g
    );
    # POSIX 绝对路径（前面不是字母/数字/_: / >，排除 http:// 与 <HOME>/... 片段）
    $out = redact-posix-paths($out);
    $out;
}

#| 递归脱敏任意 JSON 结构（Hash / Array / Str）；非字符串值原样保留。
our sub redact-json($v, :@roots --> Mu) is export {
    if $v ~~ Associative {
        my %h;
        for $v.kv -> $k, $val {
            %h{$k} = redact-json($val, :@roots);
        }
        return %h;
    }
    if $v ~~ Positional {
        return $v.map({ redact-json($_, :@roots) }).List;
    }
    if $v ~~ Str {
        return redact-text($v, :@roots);
    }
    $v;
}
