unit module Precache::Isolation;

# 隔离分级静态筛查（设计文档 §7.1）：按代码文本判 shared / recycled / isolated。
# 哲学：宁可慢 1.6 s（isolated），不可给错结果（G5 硬约束）——判不准就升级别。
#
#   isolated：命中任一强标记（文件 IO / 环境变量、元编程修改、编译期执行、
#             use/require、sub MAIN、exit）
#   recycled：弱标记（our / class / role / multi / sub 定义）或调用了
#             无法证明是纯函数的未知函数
#   shared  ：其余（表达式求值、只读计算）
#
# 这是 v0.1.0 的第一版启发式：先剥注释与字符串字面量，再按词面匹配。
# 语料验证（Q-02）留到 M2 后回填文档。

# --- 强标记 → isolated -----------------------------------------------------
my @ISOLATED = (
    rx/ '%*ENV' /,                                                      # 环境变量
    rx/ « ['spurt' | 'slurp' | 'shell' | 'run' | 'proc' | 'open'] » /,  # 文件 IO / 子进程
    rx/ '.^' ['add_method' | 'compose' | 'set_' | 'add_role'] /,        # MOP 修改
    rx/ « ['does' | 'but'] » /,                                         # 角色混入 / mixin
    rx/ « ['BEGIN' | 'CHECK' | 'INIT'] » /,                             # 编译期执行
    rx/ « ['use' | 'require'] » /,                                      # 显式加载（破坏 Tier 假设）
    rx/ « 'sub' » \s+ « 'MAIN' » /,                                     # sub MAIN
    rx/ « ['exit' | 'quit'] » /,                                        # 会直接杀 worker（§7.1 未列，保守补上）
);

# --- 弱标记 → recycled -----------------------------------------------------
my @RECYCLED = (
    rx/ « ['our' | 'class' | 'role' | 'multi'] » /,  # 可改全局状态的定义
    rx/ « 'sub' » /,                                 # sub 定义（同上）
);

# 已知纯函数白名单：出现在 `name(` 形态里也不算「未知函数」。
my %PURE-CALLS = <
    say print put note sort map grep join elems defined so chars Str Int Num Bool not
    abs min max floor ceil round sum keys values pairs lines words comb split subst
    lc uc trim chomp flip reverse unique first head tail
>.Set;

# 剥注释与字符串字面量：减少「字符串里出现普通单词」造成的误判 isolated。
# 只做行级保守剥离，不做完整词法（够用即可）。
my sub strip-noise(Str:D $s --> Str:D) {
    my $t = $s;
    $t = $t.subst(rx/ '#' <-[\n]>* /, '', :g);       # 行注释
    $t = $t.subst(rx/ '"' <-["]>* '"' /, '""', :g);  # 双引号字面量
    $t = $t.subst(rx/ "'" <-[']>* "'" /, "''", :g);  # 单引号字面量
    $t
}

# 是否存在「不在白名单里的函数调用」：`foo(` / `Bar::Baz(` 形态。
my sub has-unknown-call(Str:D $t --> Bool:D) {
    for $t.match(rx/ « (<[A..Z a..z _]> \w*) \s* \( /, :g) -> $m {
        return True unless %PURE-CALLS{$m[0].Str};
    }
    False
}

#| 判一组代码文本该走哪档隔离：'shared' | 'recycled' | 'isolated'。
our sub classify(Str:D $code --> Str:D) is export {
    my $t = strip-noise($code);
    for @ISOLATED -> $pat {
        return 'isolated' if $t ~~ $pat;
    }
    for @RECYCLED -> $pat {
        return 'recycled' if $t ~~ $pat;
    }
    return 'recycled' if has-unknown-call($t);
    'shared'
}

#| 把 auto 请求的判定结果落成实际模式：
#|   显式指定（shared/isolated/recycled）→ 原样返回；
#|   auto → classify()；未知值 → 保守按 isolated。
our sub resolve-mode(Str:D $requested, Str:D $code --> Str:D) is export {
    return classify($code) if $requested eq 'auto';
    return $requested if $requested eq any(<shared isolated recycled>);
    'isolated'
}

#| 该模式是否必须用一次性进程（isolated 用完即弃）。
our sub one-shot(Str:D $mode --> Bool:D) is export { $mode eq 'isolated' }
