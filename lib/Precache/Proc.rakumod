unit module Precache::Proc;

# 进程观测小工具：
#   Linux  → /proc/<pid>/status 的 VmRSS（不回退 shell）；不可用时回退 ps
#   macOS/BSD → ps -o rss= -p <pid>
#   Windows → tasklist /FO CSV /NH 解析（无 FFI）
# 失败 / 查无此进程 → 0（调用方把 0 当“未超阈值”，不误杀）。

#| 进程当前工作集（MB，四舍五入）。
our sub rss-mb(Int:D $pid --> Int:D) is export {
    return 0 if $pid <= 0;

    if !$*DISTRO.is-win {
        my $proc-status = "/proc/$pid/status".IO;
        if $proc-status.e {
            my $txt = try $proc-status.slurp(:enc('utf8')) // '';
            if $txt ~~ / 'VmRSS:' \s* (<[0..9]>+) \s* 'kB' / {
                return ($0.Int / 1024).round.Int;
            }
        }
        my $ps-out = try {
            my $p = run('ps', '-o', 'rss=', '-p', $pid.Str, :out, :err);
            my $out = $p.out.slurp(:close);
            $p.err.slurp(:close);
            $out;
        } // '';
        my $pm = $ps-out ~~ / \S+ /;
        return 0 unless $pm;
        my $kb = $pm[0].Str.Int;
        return ($kb / 1024).round.Int;
    }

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
