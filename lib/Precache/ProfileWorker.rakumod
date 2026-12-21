unit module Precache::ProfileWorker;

# 通用语义 profile worker（Precache 侧，不含任何项目业务）。
# 调用方（daemon 生成的 bootstrap）在编译期 `use` 适配模块并把已绑定的 Callable 交给
# serve()；之后请求直接调用，不再每次 EVAL 里 use/require。
#
# 适配器协议 v1：handler(%req --> Hash) 返回
#   %( fallback => True, reason => Str )
#   或 %( fallback => False, exit => Int, out => Str, err => Str )
# serve 负责把结果转成 protocol 帧：fallback / chunk(out/err)* / done(exit_code)。

use Precache::Proto;
use JSON::Fast;

class Capture {
    has Str $!text = '';
    method text(--> Str:D) { $!text }
    method print(*@a) { $!text ~= @a.map(*.Str).join; True }
    method put(*@a)   { $!text ~= @a.map(*.Str).join("\n") ~ "\n"; True }
    method say(*@a)   { $!text ~= @a.map(*.Str).join ~ "\n"; True }
    method flush(--> Bool:D) { True }
    method t(--> Bool:D) { False }
    method nl-out(--> Str:D) { "\n" }
}

our sub serve(&handler, Int :$port!, Str :$token = '', Str :$adapter = '' --> Nil) is export {
    my $sock = IO::Socket::INET.new(:host<127.0.0.1>, :port($port));
    $sock.write(encode-frame(%(
        op => 'worker-hello', token => $token, proto => PROTO-VERSION, pid => $*PID,
        preloaded => ["profile:{$adapter}"], preload_failed => [],
    )));
    my $rd = FrameReader.new(sock => $sock);
    loop {
        my $req = $rd.next-frame;
        last unless $req.defined;
        my $op = $req<op> // '';
        if $op eq 'ping' {
            $sock.write(encode-frame(%( op => 'pong', id => ($req<id> // 0) )));
            next;
        }
        next unless $op eq 'profile-exec';
        my $id = ($req<id> // 0).Int;
        my %req = %(
            profile => ($req<profile> // '').Str,
            argv => @($req<argv> // ()).map(*.Str).List,
            binds => (%($req<binds> // %())).Hash,
            cwd => ($req<cwd> // '').Str,
            client_tty => ?($req<client_tty> // False),
            direct => ($req<direct> // '').Str,
        );
        my $outer-out = Capture.new;
        my $outer-err = Capture.new;
        my %res;
        {
            temp $*OUT = $outer-out;
            temp $*ERR = $outer-err;
            try {
                %res = handler(%req);
                CATCH { default { %res = %( fallback => False, exit => 1,
                                             out => '', err => (.message // 'adapter failed') ) } }
            }
        }
        if (%res<fallback> // False) {
            $sock.write(encode-frame(%( op => 'fallback', id => $id,
                code => 'profile_fallback',
                reason => (%res<reason> // 'adapter returned fallback').Str )));
            next;
        }
        my Str $o = (%res<out> // $outer-out.text).Str;
        my Str $e = (%res<err> // $outer-err.text).Str;
        if $outer-out.text.chars && !(%res<out> // '').Str.contains($outer-out.text) {
            $o ~= $outer-out.text;
        }
        if $outer-err.text.chars && !(%res<err> // '').Str.contains($outer-err.text) {
            $e ~= $outer-err.text;
        }
        $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'out', data => $o ))) if $o.chars;
        $sock.write(encode-frame(%( op => 'chunk', id => $id, stream => 'err', data => $e ))) if $e.chars;
        $sock.write(encode-frame(%( op => 'done', id => $id,
                                    exit_code => (%res<exit> // 1).Int, err => '' )));
    }
}
