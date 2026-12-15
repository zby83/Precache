unit module Precache::Proto;

# Precache 线协议（设计文档 §8）：4 字节大端长度前缀 + UTF-8 JSON body。
# 传输层是 loopback TCP（127.0.0.1，端口由系统分配后写 runtime.json），
# Proto 只管帧编解码，不碰 socket —— 单测无需网络。
#
# 帧布局：
#   +--------+--------+--------+--------+--------------------------+
#   | len>>24| len>>16| len>>8 | len    |  UTF-8 JSON body (len B) |
#   +--------+--------+--------+--------+--------------------------+
#
# 解码返回 Nil = 字节还不够（TCP 流可能半包）；返回 %( msg => …, rest => … )
# 时 rest 是同一缓冲里下一帧的起点（一包多帧）。

use JSON::Fast;

#| 协议版本（hello 握手用）。
our constant PROTO-VERSION is export = '1';

#| 单帧上限 16 MiB（防畸形长度把内存吃光；正常帧远小于此）。
our constant MAX-FRAME is export = 16 * 1024 * 1024;

#| 编码一条消息 → 一个完整帧。
our sub encode-frame(%msg --> Buf:D) is export {
    my $json := to-json(%msg).encode('utf8');
    my $n = $json.elems;
    die "Precache::Proto: 帧过大（$n 字节 > 上限 MAX-FRAME）" if $n > MAX-FRAME;
    my $out := Buf.new(($n +> 24) +& 0xff, ($n +> 16) +& 0xff,
                       ($n +> 8) +& 0xff, $n +& 0xff);
    $out.append($json);
    $out
}

#| 尝试从缓冲里解出一帧：
#|   字节不足 → Nil（调用方继续 read）
#|   → %( msg => 解码后的 Hash, rest => 剩余未消费 Buf )
our sub decode-frame(Buf:D $buf --> Hash) is export {
    return Nil if $buf.elems < 4;
    my $n = ($buf[0] +< 24) + ($buf[1] +< 16) + ($buf[2] +< 8) + $buf[3];
    die "Precache::Proto: 帧长 $n 超过上限 MAX-FRAME" if $n > MAX-FRAME;
    return Nil if $buf.elems < 4 + $n;
    my $body := $buf.subbuf(4, $n).decode('utf8');
    my $msg = from-json($body);
    %( msg => $msg, rest => $buf.subbuf(4 + $n) )
}

#| hello 握手帧（C→D）。
our sub hello-frame(Str:D $token --> Buf:D) is export {
    encode-frame(%( op => 'hello', token => $token, proto => PROTO-VERSION ))
}

#| ping 心跳帧（双向）。
our sub ping-frame(Int:D $id --> Buf:D) is export {
    encode-frame(%( op => 'ping', id => $id ))
}

#| 从 socket 上按帧读：每次 next-frame 阻塞到拿到一条完整消息（分片自动累积）；
#| 连接关闭/EOF → Nil。调用方持有同一对象连续读（半包粘包都靠 $!buf 消化）。
class FrameReader is export {
    has $.sock;
    has Buf $.buf = Buf.new;

    method next-frame(--> Hash) {
        loop {
            my $dec = decode-frame($!buf);
            if $dec.defined {
                $!buf = $dec<rest>;
                return $dec<msg>;
            }
            my $more = try $!sock.recv(65536, :bin);
            return Nil unless $more.defined && $more.elems;
            $!buf.append($more);
        }
    }
}
