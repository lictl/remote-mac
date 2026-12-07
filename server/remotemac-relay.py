#!/usr/bin/env python3
"""
RemoteMac WAN 中转 relay —— 跑在公网 VPS 上,把两台 Mac(Host 被控 / Client 远控)按房间号配对、
字节级双向转发。两端都【出站】连本服务器,故不惧家里双层 NAT + 无公网(出站连接天然穿透 NAT)。

适配用户实际网络:P2P 直连打不通 → 本就得中转 → 直接中转,比 WebRTC+coturn 简单一个数量级,
且 Host/Client 的封包/分帧(VideoFramePacket/AudioPacket/InputEvent/StreamFramer)一行不用改,
原样穿过本中转。

协议(v2):连上后先发一行 ASCII 握手 `ZKRELAY <HOST|CLIENT> <ROOM> <TOKEN>\n`,之后即长度前缀帧双向转发。
ROOM 是远控码(配对用);TOKEN 是两端由**配对口令**派生的房间令牌(32 位十六进制)。
准入规则(防"只知道远控码"的陌生人踢人/占位):
  - **记住被控端**:某房间第一次有 HOST 加入时,记下它的令牌(内存,ROOM_MEMORY_TTL 内有效、
    房间每次被使用都续期)。此后该房间只认这个令牌——HOST 短暂离线(断线重连/重启/关开关)期间,
    冒名者也既进不来、也挤不走在等的控制端;
  - 令牌不符的加入者收到 ZKRX 拒绝帧后被断开,**绝不顶掉**在场者;
  - 例外:从未有 HOST 用过的房间里只有 CLIENT 时,HOST 以自己的令牌为准(令牌不符的 CLIENT
    被拒)——防止一个配错口令的控制端把被控端挡在门外;
  - 同角色、同令牌的重连顶掉旧连接(同一台设备断线重连);
  - 对端发来的、形似中转控制帧(5 字节 ZKR*)的帧不转发——控制帧只能由中转自己发。
剩余风险:有人在被控端**第一次**用某个新远控码之前抢先以 HOST 占住它(需事先知道这个码);
被控端会提示"远控码被占用",刷新远控码即可。令牌明文上链路,链路窃听者可重放它进入房间
(但仍解不开、伪造不了会话)。
TOKEN 推不出会话密钥;中转仍只是转发密文。

实时策略:某端没有对端在场时,其数据直接丢弃(实时流不缓存旧帧)。

安全模型:两端 app 自带**端到端加密 + 认证握手**(ChaCha20-Poly1305,会话密钥由配对口令与双方随机数
经 HKDF 派生,口令绝不发给本中转)——本中转只看得到明文的长度前缀、房间码、房间令牌与密文,
无法解密/篡改会话内容。

用法:python3 remotemac-relay.py [PORT]   (默认 7777;记得在主机商安全组放行该 TCP 端口)
"""
import asyncio
import logging
import re
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 7777
HANDSHAKE_TIMEOUT = 15
CHUNK = 65536
# 视频向:对端写缓冲超此阈值=消费者跟不上(窄链路)→ 丢帧,保实时、防反压把上游也堵断。
DROP_THRESHOLD = 1024 * 1024  # 1MB

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
log = logging.getLogger("remotemac-relay")

# room -> { "HOST": writer_or_None, "CLIENT": writer_or_None, "token": str }
# (不用 PEP585/604 类型注解,兼容 VPS 上较老的 Python 3.7+)
peers = {}

ROOM_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
TOKEN_RE = re.compile(r"^[0-9a-f]{32}$")
REJECT_TOKEN_MISMATCH = 1

# room -> (host_token, last_used_monotonic):见上"记住被控端"。
ROOM_MEMORY_TTL = 7 * 24 * 3600
ROOM_MEMORY_MAX = 100000
host_tokens = {}


def remembered_token(room):
    entry = host_tokens.get(room)
    if entry is None:
        return None
    token, last = entry
    if asyncio.get_event_loop().time() - last > ROOM_MEMORY_TTL:
        host_tokens.pop(room, None)
        return None
    return token


def remember_host(room, token):
    if room not in host_tokens and len(host_tokens) >= ROOM_MEMORY_MAX:
        # 满了:丢掉最久未用的一条(粗略 LRU,足够应付个人中转)
        oldest = min(host_tokens, key=lambda r: host_tokens[r][1])
        host_tokens.pop(oldest, None)
    host_tokens[room] = (token, asyncio.get_event_loop().time())


def is_relay_control(frame):
    """形似中转控制帧(长度 5 且以 ZKR 开头):只允许中转自己发,对端发来的一律丢弃。"""
    return len(frame) == 4 + 5 and frame[4:7] == b"ZKR"


def presence_frame(present):
    """中转控制帧:告知对端在不在线。线格式 = 4 字节大端长度(5) + b'ZKRL' + present(1)。"""
    return (5).to_bytes(4, "big") + b"ZKRL" + (b"\x01" if present else b"\x00")


def reject_frame(reason):
    """中转拒绝帧:4 字节大端长度(5) + b'ZKRX' + reason(1)。收到后端会提示"口令不符/远控码被占用"。"""
    return (5).to_bytes(4, "big") + b"ZKRX" + bytes([reason])


async def _reject(writer, reason):
    try:
        writer.write(reject_frame(reason))
        await asyncio.wait_for(writer.drain(), timeout=2)
    except Exception:
        pass
    writer.close()


def _notify(writer, present):
    if writer is None:
        return
    try:
        writer.write(presence_frame(present))
    except Exception:
        pass


async def handle(reader, writer):
    addr = writer.get_extra_info("peername")
    # 1) 握手行。ValueError:readline 在行长超过 asyncio 流默认 limit(64KB)时抛——
    #    乱连的非RemoteMac客户端常触发;不接住会让本协程带异常退出且 writer 永不关闭(连接泄漏)。
    try:
        line = await asyncio.wait_for(reader.readline(), timeout=HANDSHAKE_TIMEOUT)
    except (asyncio.TimeoutError, ConnectionError, ValueError):
        writer.close()
        return
    parts = line.decode("ascii", "ignore").strip().split()
    if (len(parts) != 4 or parts[0] != "ZKRELAY" or parts[1] not in ("HOST", "CLIENT")
            or not ROOM_RE.match(parts[2]) or not TOKEN_RE.match(parts[3])):
        log.info("拒绝 %s:握手非法(旧版客户端?)%r", addr, line[:64])
        writer.close()
        return
    role, room, token = parts[1], parts[2], parts[3]
    other = "CLIENT" if role == "HOST" else "HOST"

    known = remembered_token(room)
    if known is not None and known != token:
        log.info("拒绝 %s %s:room=%s 令牌与记住的被控端不符", addr, role, room)
        await _reject(writer, REJECT_TOKEN_MISMATCH)
        return
    slot = peers.get(room)
    if slot is not None and slot["token"] != token:
        if role == "HOST" and slot["HOST"] is None and known is None:
            # 只有(令牌不符的)CLIENT 在场:被控端为准,拒掉那个 CLIENT。
            # 先同步换成新房间(以 HOST 令牌为准),再 await 拒绝旧 CLIENT——避免 await 期间被别人插队建房。
            stale = slot["CLIENT"]
            log.info("room=%s HOST 到场,拒绝令牌不符的 CLIENT", room)
            slot = {"HOST": None, "CLIENT": None, "token": token}
            peers[room] = slot
            if stale is not None:
                asyncio.ensure_future(_reject(stale, REJECT_TOKEN_MISMATCH))
        else:
            log.info("拒绝 %s %s:room=%s 令牌不符", addr, role, room)
            await _reject(writer, REJECT_TOKEN_MISMATCH)
            return
    if slot is None:
        slot = peers.setdefault(room, {"HOST": None, "CLIENT": None, "token": token})
    # 同角色、同令牌重连:踢掉旧连接(同一台设备断线重连)
    if slot[role] is not None:
        try:
            slot[role].close()
        except Exception:
            pass
    slot[role] = writer
    if role == "HOST":
        remember_host(room, token)
    peer = slot[other]
    log.info("%s 加入 room=%s（%s）；对端%s", role, room, addr, "在场" if peer else "未到")
    # 在线状态:告诉自己对端在不在,并告诉对端"我来了"。
    _notify(writer, peer is not None)
    _notify(peer, True)

    # 2) 持续读本端,按【4 字节大端长度前缀】切出完整帧,只转发完整帧。
    #    关键:字节级转发会让"中途加入的一方"从某帧中间收起 → 分帧器永久错位 → 黑屏。
    #    按帧边界转发,则任何时刻加入的对端都从帧边界对齐。无对端时整帧丢弃(实时流)。
    buf = bytearray()
    MAX_FRAME = 16 * 1024 * 1024  # 安全上限,防错位/垃圾长度撑爆内存
    try:
        while True:
            data = await reader.read(CHUNK)
            if not data:
                break
            buf.extend(data)
            while len(buf) >= 4:
                flen = int.from_bytes(buf[0:4], "big")
                if flen > MAX_FRAME:
                    log.info("%s room=%s 帧长异常 %d → 断开", role, room, flen)
                    raise ConnectionError("bad frame length")
                total = 4 + flen
                if len(buf) < total:
                    break  # 半帧,留待下次补齐
                frame = bytes(buf[0:total])
                del buf[0:total]
                cur = peers.get(room)
                if cur is None or cur.get(role) is not writer:
                    # 本连接已被顶替/拒绝(房间已换主):不再转发它的任何帧,等它断开即可。
                    raise ConnectionError("evicted")
                dst = cur.get(other)
                if dst is not None and not is_relay_control(frame):
                    if role == "HOST":
                        # 视频向(Host→Client):慢链路丢帧不阻塞;写缓冲未堆积才发,堆了就丢本帧。
                        tr = dst.transport
                        if tr is None or tr.get_write_buffer_size() < DROP_THRESHOLD:
                            dst.write(frame)
                    else:
                        # 输入向(Client→Host):低频且不可丢,正常写+背压。
                        dst.write(frame)
                        await dst.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        # 仅当槽位仍是自己时才清空(避免误清掉替换进来的新连接)
        cur = peers.get(room, {})
        if cur.get(role) is writer:
            cur[role] = None
            if role == "HOST":
                remember_host(room, token)   # 续期:记忆期从被控端最后一次在场算起
            _notify(cur.get(other), False)   # 告诉对端"我走了"
            if cur.get("HOST") is None and cur.get("CLIENT") is None:
                peers.pop(room, None)
        try:
            writer.close()
        except Exception:
            pass
        log.info("%s 离开 room=%s", role, room)


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", PORT)
    log.info("RemoteMac中转已启动,监听 0.0.0.0:%d", PORT)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
