unit module Precache::PrecompPlan;

# P4 余项（0.23.0）：只读消费 `raku-pm precomp plan`（raku-pm/precomp-plan v1）。
# 约束：
#   · 只读：不写 META6 / 不调写操作；只解析 JSON 或调用 raku-pm 的 plan 子命令；
#   · 字段冻结：未知字段忽略并记录在 ignored_fields（前向兼容）；
#   · schema/version 不符时返回 ok=false + 明确 error，绝不猜测。

use JSON::Fast;

our constant PLAN-SCHEMA = 'raku-pm/precomp-plan';
our constant PLAN-SCHEMA-VERSION = 1;
our constant SUGGEST-SCHEMA = 'precache-suggest-1';
our constant VIEW-SCHEMA = 'precache-plan-1';

my @TOP-KNOWN = <schema schema_version command ok exit_code error tool source request
                 plan suggestions writes started_at finished_at duration_s warnings>;

#| 归一化一份 plan hash（纯函数）。可传 :json 文本或 :plan 哈希。
our sub consume-precomp-plan(Str:D :$json = '', :%plan = {} --> Hash:D) is export {
    my %out = %(
        schema         => VIEW-SCHEMA,
        kind           => 'precomp-plan-view',
        ok             => False,
        valid          => False,
        error          => '',
        source_plan_schema => '',
        source_plan_version => 0,
        source         => %(),
        request        => %(),
        plan           => %(),
        suggestions    => %(),
        writes         => (),
        writes_empty   => False,
        ignored_fields => (),
        warnings       => (),
        checks         => %(),
        next_step      => 'fix_error',
        invocation     => Nil,
    );

    my %raw;
    if %plan.elems {
        %raw = %plan;
    }
    elsif $json.chars {
        my $parsed;
        try { $parsed = from-json($json); CATCH { default { $parsed = Nil } } }
        unless $parsed.defined && $parsed ~~ Hash {
            %out<error> = 'invalid_json_or_not_object';
            %out<warnings> = ('plan 输入不是合法 JSON 对象',);
            return %out;
        }
        %raw = $parsed.Hash;
    }
    else {
        %out<error> = 'empty_input';
        return %out;
    }

    my Str $schema = (%raw<schema> // '').Str;
    my Int $ver = (%raw<schema_version> // 0).Int;
    %out<source_plan_schema> = $schema;
    %out<source_plan_version> = $ver;

    my @ignored = %raw.keys.grep({ $_ ne 'schema' && $_ ne 'schema_version' && $_ !(elem) @TOP-KNOWN }).sort.List;
    %out<ignored_fields> = @ignored;

    if $schema ne PLAN-SCHEMA {
        %out<error> = "schema_mismatch: got '$schema', expected '" ~ PLAN-SCHEMA ~ "'";
        %out<warnings> = ("plan schema 不匹配：$schema",);
        return %out;
    }
    if $ver != PLAN-SCHEMA-VERSION {
        %out<error> = $ver > PLAN-SCHEMA-VERSION ?? 'unsupported_schema_version' !! 'invalid_schema_version';
        %out<warnings> = ("plan schema_version=$ver 不受支持（本消费端支持 " ~ PLAN-SCHEMA-VERSION ~ "）",);
        return %out;
    }

    # 顶层类型校验
    my @problems;
    @problems.push('ok 非 Bool') unless %raw<ok> ~~ Bool;
    @problems.push('command 应为 "precomp plan"') unless (%raw<command> // '') eq 'precomp plan';
    @problems.push('plan 应为对象') unless (%raw<plan> // Nil) ~~ Hash;
    @problems.push('suggestions 应为对象') unless (%raw<suggestions> // Nil) ~~ Hash;
    @problems.push('writes 应为数组') unless (%raw<writes> // Nil) ~~ List | Array;
    @problems.push('source 应为对象') unless (%raw<source> // Nil) ~~ Hash;
    @problems.push('request 应为对象') unless (%raw<request> // Nil) ~~ Hash;

    my %src = %(%raw<source> // %());
    my %req = %(%raw<request> // %());
    my @writes = @(%raw<writes> // ());
    my Bool $writes-empty = @writes.elems == 0;

    my %p-raw = %(%raw<plan> // %());
    my %plan-out = %(
        entry      => (%p-raw<entry> // '').Str,
        req_mode   => (%p-raw<req_mode> // '').Str,
        isolation  => (%p-raw<isolation> // '').Str,
        modules    => @(%p-raw<modules> // ()).map(*.Str).List,
        preload    => @(%p-raw<preload> // ()).map(*.Str).List,
        provides   => %(%p-raw<provides> // %()),
        bins       => @(%p-raw<bins> // ()).map({ $_ ~~ Hash ?? %($_).Hash !! $_ }).List,
        profiles   => %(%p-raw<profiles> // %()),
        warmup     => @(%p-raw<warmup> // ()).map(*.Str).List,
        warmup_code => (%p-raw<warmup_code> // '').Str,
        warnings   => @(%p-raw<warnings> // ()).List,
    );
    if %p-raw.elems {
        my @p-known = <entry req_mode isolation modules preload provides bins profiles warmup warmup_code warnings>;
        my @p-extra = %p-raw.keys.grep({ $_ !(elem) @p-known }).sort.List;
        %plan-out<extra_fields> = @p-extra if @p-extra.elems;
    }

    my %s-raw = %(%raw<suggestions> // %());
    my %draft-raw = %(%s-raw<draft> // %());
    my %s-out = %(
        consumed      => (%s-raw<consumed> // False) ?? True !! False,
        source        => (%s-raw<source> // '').Str,
        schema        => (%s-raw<schema> // '').Str,
        confidence    => (%s-raw<confidence> // '').Str,
        draft         => %(
            write_ready => (%draft-raw<write_ready> // False) ?? True !! False,
            provides    => %(%draft-raw<provides> // %()),
            precache    => %(%draft-raw<precache> // %()),
        ),
        applied_fields => @(%s-raw<applied_fields> // ()).map(*.Str).List,
        warnings      => @(%s-raw<warnings> // ()).List,
    );
    my @s-known = <consumed source schema confidence draft applied_fields warnings>;
    my @s-extra = %s-raw.keys.grep({ $_ !(elem) @s-known }).sort.List;
    %s-out<extra_fields> = @s-extra if @s-extra.elems;

    my @warnings;
    @warnings.push('writes 非空：违反 raku-pm/precomp-plan 只读保证') unless $writes-empty;
    @warnings.push('suggestions.consumed=true 但 suggestions.schema != precache-suggest-1')
      if %s-out<consumed> && %s-out<schema> && %s-out<schema> ne SUGGEST-SCHEMA;
    my @applied = @(%s-out<applied_fields>);
    my Bool $applied-sorted = @applied.List eqv @applied.sort.List;
    @warnings.push('suggestions.applied_fields 未按字典序排序') unless $applied-sorted;

    my Bool $plan-ok = (%raw<ok> // False) ?? True !! False;
    my Bool $valid = @problems.elems == 0 && $writes-empty;
    my Bool $ok = $plan-ok && $valid;

    my Str $error = '';
    $error = (%raw<error> // '').Str if !$plan-ok;
    $error = @problems.join('; ') if $error.chars == 0 && @problems.elems;
    $error = 'writes_non_empty' if $error.chars == 0 && !$writes-empty;

    %out<valid> = $valid;
    %out<ok> = $ok;
    %out<error> = $error;
    %out<source> = %src;
    %out<request> = %req;
    %out<plan> = %plan-out;
    %out<suggestions> = %s-out;
    %out<writes> = @writes.List;
    %out<writes_empty> = $writes-empty;
    %out<warnings> = @warnings.List;
    %out<checks> = %(
        schema_ok => True,
        version_ok => True,
        fields_ok => @problems.elems == 0,
        writes_empty => $writes-empty,
        applied_fields_sorted => $applied-sorted,
        plan_ok => $plan-ok,
        suggestions_consumed => %s-out<consumed>,
        suggestions_write_ready => %s-out<draft><write_ready>,
    );

    my Str $next = 'noop';
    if !$ok { $next = 'fix_error' }
    elsif %s-out<consumed> && @applied.elems > 0 { $next = 'precache-suggest --write' }
    elsif @(%plan-out<modules>).elems > 0 { $next = 'plan_ready' }
    %out<next_step> = $next;

    %out;
}

#| 解析 raku-pm 命令 argv（显式路径 / .raku 脚本 / PATH 上的 raku-pm）。
sub raku-pm-argv(Str:D $explicit, Str:D $root, Str:D $mode, Str:D $version, Str:D $from-suggest --> List:D) {
    my @cmd;
    if $explicit.chars {
        my Str $e = $explicit;
        @cmd = ($e.ends-with('.raku') || $e.ends-with('.rakumod'))
            ?? ($*EXECUTABLE.Str, $e).List !! ($e,).List;
    }
    else {
        my Str $env = (%*ENV<PRECACHE_RAKU_PM> // '').Str;
        if $env.chars {
            @cmd = ($env.ends-with('.raku') || $env.ends-with('.rakumod'))
                ?? ($*EXECUTABLE.Str, $env).List !! ($env,).List;
        }
        else {
            @cmd = ('raku-pm',).List;
        }
    }
    @cmd.push: 'precomp', 'plan', $root, '--json';
    @cmd.push: '--mode=' ~ $mode if $mode.chars;
    @cmd.push: '--version=' ~ $version if $version.chars;
    @cmd.push: '--from-suggest=' ~ $from-suggest if $from-suggest.chars;
    @cmd.List;
}

#| 调用 `raku-pm precomp plan <root> --json`（只读）并消费其输出。
#| 不直接 die：spawn 失败/非 JSON/非零退出都转成结构化结果（ok=false）。
our sub run-precomp-plan(
    Str:D :$root = '.',
    Str:D :$raku-pm = '',
    Str:D :$mode = '',
    Str:D :$version = '',
    Str:D :$from-suggest = '',
    Num:D :$timeout = 60e0,
    --> Hash:D
) is export {
    my Str $root-abs = $root.IO.absolute.Str;
    my @argv = raku-pm-argv($raku-pm, $root-abs, $mode, $version, $from-suggest);
    my Str $out = ''; my Str $err = ''; my Int $code = -1;
    my Bool $spawned = False;
    my Str $spawn-err = '';
    {
        my $p;
        try {
            $p = Proc::Async.new(|@argv);
            my $out-done = Promise.new;
            my $err-done = Promise.new;
            my $ob = ''; my $eb = '';
            $p.stdout.tap(-> $c { $ob ~= $c }, :done({ $out-done.keep(True) }), :quit({ $out-done.keep(False) }));
            $p.stderr.tap(-> $c { $eb ~= $c }, :done({ $err-done.keep(True) }), :quit({ $err-done.keep(False) }));
            my $start = $p.start;
            $spawned = True;
            await Promise.anyof($start, Promise.in($timeout));
            if $start.status ~~ Planned {
                try { $p.kill('KILL'); CATCH { default { } } }
                await Promise.anyof($start, Promise.in(2));
            }
            await Promise.anyof($out-done, $err-done, Promise.in(2));
            sleep 0.02;
            $out = $ob; $err = $eb;
            if $start.status ~~ Kept {
                my $res = $start.result;
                $code = ($res ~~ Proc) ?? $res.exitcode.Int !! -1;
            }
            CATCH { default { $spawn-err = .message.Str } }
        }
    }

    my %view = consume-precomp-plan(:json($out));
    my %invocation = %(
        argv => @argv.List,
        spawned => $spawned,
        exit_code => $code,
        stdout_bytes => $out.encode('utf8').elems,
        stderr_bytes => $err.encode('utf8').elems,
        stderr_preview => ($err.chars > 400 ?? $err.substr(0, 400) ~ '…' !! $err),
    );
    %view<invocation> = %invocation;

    if !$spawned {
        %view<ok> = False;
        %view<valid> = False;
        %view<error> = 'raku_pm_unavailable: ' ~ ($spawn-err.chars ?? $spawn-err !! '无法启动 raku-pm');
        %view<next_step> = 'fix_error';
        %view<warnings> = (|@(%view<warnings>), '无法调用 raku-pm（可 --raku-pm=PATH 指定）').List;
    }
    elsif $code != 0 && !%view<valid> {
        # plan 本身返回 ok=false 但回执合法时，保持其 error；非法输出则补充 exit_code
        if (%view<error> // '').chars == 0 {
            %view<error> = "raku_pm_exit_$code";
        }
    }
    %view;
}
