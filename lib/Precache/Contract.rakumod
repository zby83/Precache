unit module Precache::Contract;

# 统一 legacy JSON 契约附加字段（不改已有 schema 名）：schema_version/tool/ok。
# 供 precache-xray / precache-warm / precache-suggest / precache-doctor 的 --json 输出使用。

use JSON::Fast;

our sub precache-version(--> Str:D) is export {
    for $?FILE.IO.parent.parent.parent.add('META6.json'),
        $?FILE.IO.parent.parent.add('META6.json') -> $p {
        next unless $p.f;
        my $data;
        try { $data = from-json($p.slurp(:enc('utf8'))); CATCH { default { Nil } } };
        return ~$data<version> if $data ~~ Hash && $data<version>.defined;
    }
    'unknown';
}

our sub contract-json(%h --> Hash:D) is export {
    my %out = %h;
    %out<schema_version> //= 1;
    %out<tool> //= %( name => 'Precache', version => precache-version() );
    %out<ok> = True unless %out<ok>:exists;
    %out;
}
