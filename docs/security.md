# Security model

RemoteMac's protocol (version 2) is implemented in `Sources/Shared/SecureChannel.swift`,
`Sources/Host/HostServer.swift`, `Sources/Client/ClientConnection.swift` and
`server/remotemac-relay.py`.

## Pairing secret

The Host generates a secret of the form `XXXXX-XXXXX-XXXXX-XXXXX`: 20 characters from a
31-letter alphabet, about 99 bits. It's stored in the Host's Keychain and shown in the Host
window. A Controller stores it in its own Keychain after the first successful connection, one
entry per Host. A fixed secret in Settings or the second field of `relay.conf` can set a fixed secret
instead; it's compared case-insensitively, ignoring spaces and `-`.

Encryption can't be turned off, and the secret is never sent over the network.

## Handshake

Every connection starts with a mutual challenge-response before it may do anything else:

1. Controller → Host: `HELLO(nonceC)`
2. Host → Controller: `CHALLENGE(nonceC, nonceH, HMAC(auth, "H" ‖ nonceC ‖ nonceH))`
3. Controller → Host: `CONFIRM(HMAC(auth, "C" ‖ nonceC ‖ nonceH))`

The Controller checks the Host's MAC before revealing its own, so a fake Host learns nothing it
could use to guess the secret. Until `CONFIRM` checks out, a connection can't inject input and
can't replace the current session; on the local network, a Host drops a connection that fails.
`CHALLENGE` echoes `nonceC`, so a late reply to a retried `HELLO` is ignored rather than
reported as a wrong secret.

## Session keys and data frames

Session keys are derived with HKDF from the secret and both nonces, one key per direction, so
every session has fresh keys. Data frames use ChaCha20-Poly1305 with a strictly increasing
64-bit counter as the nonce:

- frames replayed or reordered within a session are rejected;
- frames recorded in an earlier session can't be opened;
- gaps in the counter (the relay dropping video frames) are allowed.

## Relay

The relay forwards whole length-prefixed frames and never sees plaintext.

- **Admission.** The relay handshake line carries a room token derived from the secret. The
  relay remembers the Host's token per room (in memory, 7 days after last use). A peer with the
  wrong token gets a `ZKRX` reject and is disconnected without evicting anyone, so knowing the
  room code isn't enough to kick or impersonate a paired peer, even while the Host is briefly
  offline. In a room no Host has used yet, the Host's token wins over a waiting Controller's, so
  a mis-paired Controller can't lock the Host out.
- **Control frames.** Presence (`ZKRL`) and reject (`ZKRX`) come only from the relay; frames
  that look like them are never forwarded from a peer.
- **Why not TLS.** The relay drops whole video frames when a receiver falls behind, and a
  Controller can join mid-stream. TLS records are chained, so the relay could neither drop them
  nor let a peer start mid-stream. Per-frame AEAD keeps both possible.

The room token can't be turned into session keys. Regenerating the pairing secret also rotates
the room code, because the relay remembers the old token for that room.

## Limits

- A **short custom secret** can be guessed offline, either from a recorded `CHALLENGE` (by
  someone posing as a Controller) or from the plaintext room token (by anyone on the network
  path to the relay). Use the generated secret or a long random one.
- The connection to the relay isn't TLS, so an on-path attacker can replay the room token to
  enter the room and disrupt it. That's denial of service, not access.
- Someone who learns a **new** room code before the Host first uses it could squat the room;
  the Host then reports that the room code is taken, and refreshing it fixes that.
- There's no PAKE yet, and no per-connection "allow?" prompt on the Host. Pausing **Allow
  remote control** is the gate when you don't expect a connection.

## Host hardening

- The screen is captured only while an authenticated Controller is connected.
- Unauthenticated local-network connections are limited per address and time out after 10 s;
  when the limit is reached, the oldest pending connection is dropped.
- Keys and mouse buttons held by a Controller are released when its session ends.
