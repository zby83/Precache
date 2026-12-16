unit module Precache::Proc;

# 进程观测小工具（Windows 无 FFI：走 tasklist /FO CSV /NH 解析）。
# 失败 / 查无此进程 → 0（调用方把 0 当“未超阈值”，不误杀）。

#| 进程当前工作集（MB，四舍五入）。
our sub rss-mb(Int:D $pid --> Int:D) is export {
    return 0 if $pid <= 0;
    my $o = try {
        my $p = run('tasklist', '/FI', "PID eq $pid", '/FO', 'CSV', '/NH', :out, :err);
        my $out = $p.out.slurp(:close);
        $p.err.slurp(:close);
        $out;
    } // '';
    my $m = $o ~~ / '"' (<[\d,]>+) ' K"' /;
    return 0 unless $m;
    my $kb = $m[0].Str.subst(',', '', :g).Int;
    ($kb / 1024).round.Int;
}
