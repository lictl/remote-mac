#!/usr/bin/env python3
"""
RemoteMac WAN relay. Runs on a public VPS, pairs two Macs (the host being
controlled and the client controlling it) by room code, and forwards bytes
both ways. Both ends connect OUTBOUND to this server, so double NAT and no
public IP at home are fine (outbound connections traverse NAT naturally).

Fits the user's real network: direct P2P cannot get through, so relaying is
needed anyway. Relaying directly is an order of magnitude simpler than
WebRTC + coturn, and the host/client packet framing (VideoFramePacket /
AudioPacket / InputEvent / StreamFramer) passes through unchanged.

Protocol (v2): after connecting, send one ASCII handshake line
`ZKRELAY <HOST|CLIENT> <ROOM> <TOKEN>\n`; after that, length-prefixed frames
are forwarded both ways.
ROOM is the remote code (used for pairing); TOKEN is the room token both ends
derive from the **pairing passphrase** (32 hex chars).
Admission rules (stop a stranger who only knows the remote code from kicking
peers out or squatting the room):
  - **Remember the host**: the first time a HOST joins a room, remember its
    token (in memory, valid for ROOM_MEMORY_TTL, renewed each time the room
    is used). From then on the room accepts only that token. While the HOST
    is briefly offline (reconnect / restart / toggled off), an impostor can
    neither get in nor push out a waiting client;
  - a joiner with a mismatched token gets a ZKRX reject frame and is
    disconnected; it **never displaces** whoever is present;
  - exception: in a room no HOST has ever used, where only a CLIENT is
    present, the HOST's token wins (the mismatched CLIENT is rejected). This
    stops a client with a wrong passphrase from locking the host out;
  - a reconnect with the same role and same token displaces the old
    connection (the same device reconnecting);
  - frames from a peer that look like relay control frames (5-byte ZKR*)
    are not forwarded; only the relay itself may send control frames.
Residual risk: someone who already knows a new remote code can grab it as
HOST before the host uses it for the **first** time; the host then shows
"remote code taken" and the user just refreshes the remote code. The token
crosses the link in plaintext, so an eavesdropper on the link can replay it
to enter the room (but still cannot decrypt or forge the session).
The session key cannot be derived from TOKEN; the relay still only forwards
ciphertext.

Real-time policy: when one end has no peer present, its data is dropped
(a real-time stream does not buffer stale frames).

Security model: both apps have built-in **end-to-end encryption plus an
authenticated handshake** (ChaCha20-Poly1305; the session key is derived via
HKDF from the pairing passphrase and both sides' nonces, and the passphrase is
never sent to this relay). The relay sees only the plaintext length prefixes,
room code, room token and ciphertext; it cannot decrypt or tamper with the
session.

Usage: python3 remotemac-relay.py [PORT]   (default 7777; remember to open
that TCP port in your hosting provider's security group)
"""
import asyncio
import logging
import re
import sys

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 7777
HANDSHAKE_TIMEOUT = 15
CHUNK = 65536
# Video direction: peer write buffer above this = consumer can't keep up (narrow link)
# → drop frames to stay real-time and keep backpressure from stalling upstream too.
DROP_THRESHOLD = 1024 * 1024  # 1MB

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
log = logging.getLogger("remotemac-relay")

# room -> { "HOST": writer_or_None, "CLIENT": writer_or_None, "token": str }
# (no PEP 585/604 type annotations, to stay compatible with older Python 3.7+ on VPSes)
peers = {}

ROOM_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
TOKEN_RE = re.compile(r"^[0-9a-f]{32}$")
REJECT_TOKEN_MISMATCH = 1

# room -> (host_token, last_used_monotonic): see "Remember the host" above.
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
        # Full: drop the least recently used entry (rough LRU, enough for a personal relay)
        oldest = min(host_tokens, key=lambda r: host_tokens[r][1])
        host_tokens.pop(oldest, None)
    host_tokens[room] = (token, asyncio.get_event_loop().time())


def is_relay_control(frame):
    """Looks like a relay control frame (length 5, starts with ZKR): only the relay may send these; any from a peer are dropped."""
    return len(frame) == 4 + 5 and frame[4:7] == b"ZKR"


def presence_frame(present):
    """Relay control frame telling an end whether its peer is online. Wire format = 4-byte big-endian length (5) + b'ZKRL' + present (1)."""
    return (5).to_bytes(4, "big") + b"ZKRL" + (b"\x01" if present else b"\x00")


def reject_frame(reason):
    """Relay reject frame: 4-byte big-endian length (5) + b'ZKRX' + reason (1). On receipt the app shows "passphrase mismatch / remote code taken"."""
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
    # 1) Handshake line. ValueError: readline raises it when the line exceeds the asyncio
    #    stream's default limit (64KB). Random non-RemoteMac clients trigger it often; if not
    #    caught, this coroutine exits with an exception and the writer is never closed (leak).
    try:
        line = await asyncio.wait_for(reader.readline(), timeout=HANDSHAKE_TIMEOUT)
    except (asyncio.TimeoutError, ConnectionError, ValueError):
        writer.close()
        return
    parts = line.decode("ascii", "ignore").strip().split()
    if (len(parts) != 4 or parts[0] != "ZKRELAY" or parts[1] not in ("HOST", "CLIENT")
            or not ROOM_RE.match(parts[2]) or not TOKEN_RE.match(parts[3])):
        log.info("Rejected %s: invalid handshake (old client?) %r", addr, line[:64])
        writer.close()
        return
    role, room, token = parts[1], parts[2], parts[3]
    other = "CLIENT" if role == "HOST" else "HOST"

    known = remembered_token(room)
    if known is not None and known != token:
        log.info("Rejected %s %s: room=%s token does not match the remembered host", addr, role, room)
        await _reject(writer, REJECT_TOKEN_MISMATCH)
        return
    slot = peers.get(room)
    if slot is not None and slot["token"] != token:
        if role == "HOST" and slot["HOST"] is None and known is None:
            # Only a (mismatched-token) CLIENT is present: the host wins, reject that CLIENT.
            # Swap in the new room (keyed to the HOST token) synchronously first, then await the
            # old CLIENT's rejection, so nobody can sneak in and create the room during the await.
            stale = slot["CLIENT"]
            log.info("room=%s HOST arrived, rejecting CLIENT with mismatched token", room)
            slot = {"HOST": None, "CLIENT": None, "token": token}
            peers[room] = slot
            if stale is not None:
                asyncio.ensure_future(_reject(stale, REJECT_TOKEN_MISMATCH))
        else:
            log.info("Rejected %s %s: room=%s token mismatch", addr, role, room)
            await _reject(writer, REJECT_TOKEN_MISMATCH)
            return
    if slot is None:
        slot = peers.setdefault(room, {"HOST": None, "CLIENT": None, "token": token})
    # Same role, same token reconnecting: kick the old connection (same device reconnecting)
    if slot[role] is not None:
        try:
            slot[role].close()
        except Exception:
            pass
    slot[role] = writer
    if role == "HOST":
        remember_host(room, token)
    peer = slot[other]
    log.info("%s joined room=%s (%s); peer %s", role, room, addr, "present" if peer else "absent")
    # Presence: tell this end whether the peer is here, and tell the peer "I'm here".
    _notify(writer, peer is not None)
    _notify(peer, True)

    # 2) Keep reading this end, cut complete frames on the 4-byte big-endian length prefix,
    #    and forward only complete frames.
    #    Key point: byte-level forwarding would let a peer that joins midway start reading
    #    in the middle of a frame → the framer is permanently misaligned → black screen.
    #    Forwarding on frame boundaries keeps a peer joining at any time aligned. With no
    #    peer, whole frames are dropped (real-time stream).
    buf = bytearray()
    MAX_FRAME = 16 * 1024 * 1024  # safety cap so misaligned/garbage lengths can't blow up memory
    try:
        while True:
            data = await reader.read(CHUNK)
            if not data:
                break
            buf.extend(data)
            while len(buf) >= 4:
                flen = int.from_bytes(buf[0:4], "big")
                if flen > MAX_FRAME:
                    log.info("%s room=%s bad frame length %d → disconnecting", role, room, flen)
                    raise ConnectionError("bad frame length")
                total = 4 + flen
                if len(buf) < total:
                    break  # partial frame, wait for the rest
                frame = bytes(buf[0:total])
                del buf[0:total]
                cur = peers.get(room)
                if cur is None or cur.get(role) is not writer:
                    # This connection was displaced/rejected (room changed owner): forward nothing more, just wait for it to close.
                    raise ConnectionError("evicted")
                dst = cur.get(other)
                if dst is not None and not is_relay_control(frame):
                    if role == "HOST":
                        # Video direction (Host→Client): on a slow link drop instead of blocking; send only if the write buffer isn't backed up, else drop this frame.
                        tr = dst.transport
                        if tr is None or tr.get_write_buffer_size() < DROP_THRESHOLD:
                            dst.write(frame)
                    else:
                        # Input direction (Client→Host): low rate and must not be dropped, so normal write + backpressure.
                        dst.write(frame)
                        await dst.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        # Clear the slot only if it's still ours (don't wipe a newer connection that replaced us)
        cur = peers.get(room, {})
        if cur.get(role) is writer:
            cur[role] = None
            if role == "HOST":
                remember_host(room, token)   # renew: the memory period counts from the host's last presence
            _notify(cur.get(other), False)   # tell the peer "I'm gone"
            if cur.get("HOST") is None and cur.get("CLIENT") is None:
                peers.pop(room, None)
        try:
            writer.close()
        except Exception:
            pass
        log.info("%s left room=%s", role, room)


async def main():
    server = await asyncio.start_server(handle, "0.0.0.0", PORT)
    log.info("RemoteMac relay started, listening on 0.0.0.0:%d", PORT)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
