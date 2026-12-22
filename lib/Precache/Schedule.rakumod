# =============================================================================
# Precache::Schedule —— 预热任务的调度原语：合并 / 取消 / 优先级 / 资源避让 / 队列可观测 + ETA。
#
# 设计要点：
#   - CancelToken：线程安全取消令牌（布尔标志 + 原因）；Precache::Warm 会在每个任务前后检查。
#   - 优先级：数值越大越先跑（1..9）。event-priority 按事件类型定基准；
#     module-priorities 再叠加模块“热度”（%heat 使用计数 + 反向依赖数）。
#   - TaskQueue：按 key（通常是模块名）合并同一窗口内重复入队的任务；
#     同 key 正在跑时只保留一个 pending 重跑（多次重复入队合并成一次）；
#     依赖（deps）未完成的、或与在跑任务共享资源（resources，如传递依赖闭包 /
#     .precomp 条目）的任务不会被 next-task 选中 —— 避免并行改同一个 precomp 目录。
#   - stats()：队列深度/进行中/已完成/合并数/峰值并行/耗时 + ETA；
#     只有至少完成 1 个任务时才给 eta_ms（真实依据 = 已完成平均耗时 × 剩余任务数）。
# =============================================================================
unit module Precache::Schedule;

#| 线程安全取消令牌。
class CancelToken is export {
    has Lock $!lock .= new;
    has Bool $!cancelled = False;
    has Str  $!reason = '';

    method cancel(Str:D :$reason = 'cancelled' --> Nil) {
        $!lock.protect({ $!cancelled = True; $!reason = $reason; Nil });
    }

    method is-cancelled(--> Bool:D) {
        $!lock.protect({ $!cancelled });
    }

    method reason(--> Str:D) {
        $!lock.protect({ $!reason });
    }

    method throw-if-cancelled(--> Nil) {
        die "cancelled: {$!reason}" if self.is-cancelled;
    }
}

#| 优先级名/数值归一化：high=5 / normal=3 / low=1；数值夹在 1..9。
our sub priority-rank($value --> Int:D) is export {
    given $value {
        when Int { max(1, min(9, $value)) }
        when Str {
            given $value.lc {
                when 'high' | 'critical' | 'urgent' { 5 }
                when 'low' | 'idle' | 'background' { 1 }
                default { 3 }
            }
        }
        default { 3 }
    }
}

#| 事件类型 → 基准优先级（高：运行时/RakuPM 安装升级；中高：lockfile/git；普通：文件变化）。
our sub event-priority(*@reasons --> Int:D) is export {
    my Int $p = 3;
    for @reasons.flat -> $r {
        my Str $s = $r.Str.lc;
        given $s {
            when 'runtime_version_changed' | 'rakupm_install_or_upgrade' { $p = max($p, 5) }
            when 'lockfile_changed' | 'git_head_changed' | 'git_packed_refs_changed'
               | 'git_loose_ref_changed' | 'git_index_changed' | 'git_repo_changed' { $p = max($p, 4) }
            when 'files_changed' | 'module_changed' | 'file_changed' | 'rakupm_state_changed' {
                $p = max($p, 3)
            }
            default { }
        }
    }
    $p;
}

#| 模块优先级：基准 + 热度加成（%heat 使用次数） + 反向依赖数（被多少模块依赖）。
our sub module-priorities(
    %graph,
    @modules,
    :%heat = {},
    Int :$base = 3,
    --> Hash:D
) is export {
    my %rev = %(%graph<reverse> // %());
    my %out;
    for @modules -> $m {
        my Str $mod = $m.Str;
        my Int $p = max(1, min(9, $base));
        my $h = %heat{$mod};
        if $h.defined && ($h ~~ Numeric || ($h.Str ~~ /^\d+$/)) {
            my Numeric $hv = $h ~~ Numeric ?? $h !! $h.Str.Numeric;
            if $hv > 0 { $p += ($hv >= 5 ?? 2 !! 1) }
        }
        my Int $rev-count = @(%rev{$mod} // ()).elems;
        $p += 1 if $rev-count >= 2;
        %out{$mod} = max(1, min(9, $p));
    }
    %out;
}

#| 任务队列：合并 / 优先级 / 依赖与资源避让 / 取消 / 统计（含 ETA）。
class TaskQueue is export {
    has Str  $!name = 'warm';
    has Int  $!parallel = 1;
    has Lock $!lock .= new;

    has %!tasks;         # key => 任务 hash（仅 queued / running）
    has %!status;        # key => queued | running | done | failed | cancelled
    has %!requeue;       # key => 运行中任务的待重跑合并体（最多一个）
    has Int  $!seq = 0;
    has Int  $!enqueued = 0;
    has Int  $!merged = 0;
    has Int  $!completed = 0;
    has Int  $!failed = 0;
    has Int  $!cancelled = 0;
    has Int  $!peak-parallel = 0;
    has Int  $!max-depth = 0;
    has Numeric $!started-at = 0;
    has Numeric $!total-ms = 0;
    has Int  $!finished = 0;

    submethod TWEAK(Str :$name = 'warm', Int :$parallel = 1) {
        $!name = $name;
        $!parallel = $parallel > 0 ?? $parallel !! 1;
    }

    #| 入队。同 key 已排队 → 合并（提升优先级、合并 deps/resources、替换 payload）；
    #| 同 key 正在跑 → 只登记一次 pending 重跑（再次入队继续合并）。
    method enqueue(
        Str:D :$key!,
        Str :$module = '',
        Int :$priority = 3,
        :@deps = (),
        :@resources = (),
        :%payload = {},
        --> Hash:D
    ) {
        $!lock.protect({
            my %res;
            my Str $cur = %!status{$key} // '';
            my Int $prio = max(1, min(9, $priority));
            if $cur eq 'running' {
                $!merged++;
                if %!requeue{$key}:exists {
                    my $t = %!requeue{$key};
                    $t<priority> = max($t<priority>, $prio);
                    $t<deps> = (@($t<deps>), @deps).flat.unique.List;
                    $t<resources> = (@($t<resources>), @resources).flat.unique.List;
                    $t<payload> = %payload;
                }
                else {
                    $!seq++;
                    %!requeue{$key} = %(
                        key => $key, module => $module, priority => $prio,
                        deps => @deps.List, resources => @resources.List,
                        payload => %payload, seq => $!seq,
                    );
                }
                %res = %( status => 'merged', key => $key, pending => True );
            }
            elsif $cur eq 'queued' && (%!tasks{$key}:exists) {
                my $t = %!tasks{$key};
                $t<priority> = max($t<priority>, $prio);
                $t<deps> = (@($t<deps>), @deps).flat.unique.List;
                $t<resources> = (@($t<resources>), @resources).flat.unique.List;
                $t<payload> = %payload;
                $!merged++;
                %res = %( status => 'merged', key => $key, pending => False );
            }
            else {
                $!seq++;
                $!enqueued++;
                $!started-at = now if $!started-at == 0;
                %!status{$key} = 'queued';
                %!tasks{$key} = %(
                    key => $key, module => $module, priority => $prio,
                    deps => @deps.List, resources => @resources.List,
                    payload => %payload, seq => $!seq,
                );
                my Int $queued = %!status.values.grep(* eq 'queued').elems;
                $!max-depth = $queued if $queued > $!max-depth;
                %res = %( status => 'enqueued', key => $key, pending => False );
            }
            %res;
        });
    }

    #| 取下一个可执行任务：优先级高者先（同优先级 FIFO）；跳过依赖未完成或资源冲突的任务。
    method next-task(--> Hash) {
        $!lock.protect({
            my %res-busy;
            for %!tasks.values -> $t {
                next unless (%!status{$t<key>} // '') eq 'running';
                %res-busy{$_} = True for @($t<resources>);
            }
            my $best;
            for %!tasks.values -> $t {
                my Str $k = $t<key>;
                next unless (%!status{$k} // '') eq 'queued';
                my Bool $blocked = False;
                for @($t<deps>) -> $d {
                    my Str $ds = %!status{$d} // '';
                    if $ds eq 'queued' || $ds eq 'running' { $blocked = True; last }
                }
                next if $blocked;
                for @($t<resources>) -> $r {
                    if %res-busy{$r} { $blocked = True; last }
                }
                next if $blocked;
                if !$best.defined
                   || $t<priority> > $best<priority>
                   || ($t<priority> == $best<priority> && $t<seq> < $best<seq>) {
                    $best = $t;
                }
            }
            if $best.defined {
                my Str $k = $best<key>;
                %!status{$k} = 'running';
                my Int $running = %!status.values.grep(* eq 'running').elems;
                $!peak-parallel = $running if $running > $!peak-parallel;
                my %out = %($best);
                %out<status> = 'running';
                %out;
            }
            else { %() }
        });
    }

    #| 标记任务结束（done/failed/cancelled）。若运行期间有合并的 pending 重跑，
    #| 非取消情况下会重新入队一次（多次重复请求只重跑一次）。
    method complete(Str:D $key, Str:D :$status = 'done', Numeric :$elapsed-ms = 0 --> Hash:D) {
        $!lock.protect({
            my Str $cur = %!status{$key} // '';
            my Bool $requeued = False;
            if $cur eq 'running' {
                $!finished++;
                $!total-ms += ($elapsed-ms > 0 ?? $elapsed-ms !! 0);
                given $status {
                    when 'done' { $!completed++ }
                    when 'cancelled' { $!cancelled++ }
                    default { $!failed++ }
                }
                %!status{$key} = $status;
                %!tasks{$key}:delete;
                if %!requeue{$key}:exists {
                    my $t = %!requeue{$key}:delete;
                    if $status ne 'cancelled' {
                        $!seq++;
                        $t<seq> = $!seq;
                        %!status{$key} = 'queued';
                        %!tasks{$key} = $t;
                        my Int $queued = %!status.values.grep(* eq 'queued').elems;
                        $!max-depth = $queued if $queued > $!max-depth;
                        $requeued = True;
                    }
                }
            }
            %( key => $key, status => $status, requeued => $requeued );
        });
    }

    #| 取消排队中的任务（运行中的任务由 CancelToken 通知执行者终止）。
    method cancel(Str:D $key --> Bool:D) {
        $!lock.protect({
            if (%!status{$key} // '') eq 'queued' && (%!tasks{$key}:exists) {
                %!tasks{$key}:delete;
                %!status{$key} = 'cancelled';
                $!cancelled++;
                True;
            }
            else { False }
        });
    }

    #| 取消全部排队任务，返回被取消的任务列表；同时丢弃运行中任务的 pending 重跑。
    method cancel-all(--> List:D) {
        $!lock.protect({
            my @out;
            my @keys = %!tasks.keys;
            for @keys -> $k {
                next unless (%!status{$k} // '') eq 'queued';
                my $t = %!tasks{$k}:delete;
                %!status{$k} = 'cancelled';
                $!cancelled++;
                @out.push($t);
            }
            my @rq = %!requeue.keys;
            for @rq -> $k { %!requeue{$k}:delete }
            @out.List;
        });
    }

    #| 是否还有排队/运行中的任务（含 pending 重跑）。
    method has-pending(--> Bool:D) {
        $!lock.protect({
            my Bool $any = %!requeue.elems > 0;
            if !$any {
                for %!status.values -> $s {
                    if $s eq 'queued' || $s eq 'running' { $any = True; last }
                }
            }
            $any;
        });
    }

    #| 队列快照：深度/进行中/完成/失败/取消/合并/峰值并行/耗时，以及 ETA（有已完成为依据才报）。
    method stats(--> Hash:D) {
        $!lock.protect({
            my Int $queued = %!status.values.grep(* eq 'queued').elems;
            my Int $running = %!status.values.grep(* eq 'running').elems;
            my Int $remaining = $queued + $running;
            my %s = %(
                name => $!name,
                parallel => $!parallel,
                total => $!enqueued,
                enqueued => $!enqueued,
                merged => $!merged,
                depth => $queued,
                queued => $queued,
                running => $running,
                completed => $!completed,
                failed => $!failed,
                cancelled => $!cancelled,
                remaining => $remaining,
                max_depth => $!max-depth,
                peak_parallel => $!peak-parallel,
                elapsed_ms => ($!started-at > 0 ?? (((now - $!started-at) * 1000).round(0.1)) !! 0),
            );
            if $!finished > 0 {
                my Numeric $avg = $!total-ms / $!finished;
                %s<avg_task_ms> = $avg.round(0.1);
                %s<eta_ms> = ($avg * $remaining).round(0.1);
            }
            %s;
        });
    }
}
