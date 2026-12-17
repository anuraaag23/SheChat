# SheChat

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)
[![Website](https://img.shields.io/badge/GitHub%20Pages-Live-007AFF)](https://anuraaag23.github.io/SheChat/)
[![Buy Me a Chai](https://img.shields.io/badge/Buy%20Me%20a%20Chai-Support-FF9500)](https://www.buymeachai.in/ryper)

A cross-platform (`Android`, `iOS`, `macOS`, `Windows`, `Linux`) peer-to-peer encrypted messenger featuring **offline Bluetooth Low Energy (BLE) mesh + Noise E2EE**, **Tor onion routing**, **346-relay Nostr + Geohash + NIP-13 Proof-of-Work**, **Blossom AES-256-GCM encrypted media (`<= 10 MB`)**, and **Cashu eCash (`cashuA`/`cashuB`)** wrapped in an adaptive **Liquid Glass** UI.

**Website:** https://anuraaag23.github.io/SheChat/  
**Support:** [Buy Me a Chai ☕](https://www.buymeachai.in/ryper)

## Architecture

- **Native Per-OS BLE Mesh & Platform Bridges:**
  - Android Kotlin (`BleMeshManager.kt`, `TorServiceManager.kt`, `MediaQrManager.kt`), iOS/macOS Swift (`BleMeshManager.swift`, `MediaQrManager.swift`), Windows WinRT C++20/DPAPI (`win_ble_bridge.cpp`, `shechat_platform_plugin.cpp`), and Linux GTK/D-Bus (`shechat_linux_plugin.cc`).
  - Dual-role GATT Central + Peripheral transport using wire-compatible mesh UUIDs (`F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C` / `A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D`) and MTU-safe chunked framing.
- **Binary Packet Codec & Padding (`lib/core/protocol/packet_codec.dart`):**
  - Bounds-checked `MeshPacket` (`version = 1 / 2`) with `TTL` excluded from `Ed25519` signatures so relays can decrement `TTL` cleanly.
  - PKCS#7 256-byte stride bucket padding (`256..2048` bytes) for Noise handshake and encrypted frames.
- **Mesh Router & Couriers (`lib/core/mesh/`):**
  - Controlled flood (`TTL = 7`, dense-graph clamp at `5` when `>= 6` links), randomized relay jitter, and 1,000-entry / 5-minute LRU SHA-256 deduplication.
  - Store-and-forward offline courier outbox/transit (`Noise_X` sealed envelopes with one-time prekeys) + public gossip sync.
- **Cryptography & Local Vault (`lib/core/crypto/`):**
  - Local identities (`Ed25519`, `X25519` static + one-time prekey, `secp256k1` Nostr keypair).
  - `Noise_XX_25519_ChaChaPoly_SHA256` live sessions with 1024-bit sliding anti-replay window.
  - `LocalVault`: **Everyday Mode** (`ChaCha20-Poly1305` sealed state protected by `AndroidKeyStore`, Apple Keychain, Windows DPAPI, or XDG keyring) and **Stealth Mode** (RAM-only), plus triple-tap **Panic Wipe**.
- **Nostr, Tor, Blossom, NIP-13 PoW & Cashu (`lib/core/nostr/`, `lib/core/cashu/`):**
  - **Tor:** ON by default on Android (`TorService`) and auto-detected on desktop SOCKS5 (`9050/9060/9150`), tunneling Nostr WebSockets, Blossom HTTP uploads/downloads, and Cashu Mint calls.
  - **Nostr & PoW:** `NIP-44 v2`, `BIP-340`, `NIP-17`/`NIP-59` gift-wrapped DMs (`kind: 1059`), ephemeral Geohash rooms (`kind: 20000`) across 346 geographic relays, and `NIP-13` Proof-of-Work mining & anti-spam filtering.
  - **Blossom Media:** `BUD-01/02` `kind: 24242` Nostr-authenticated `AES-256-GCM` uploads up to `10 MB` with strict HTTPS/anti-SSRF guards and SHA-256 integrity checks.
  - **Cashu eCash:** `NUT-00` (`cashuA`/`cashuB` CBOR), `secp256k1` BDHKE swaps (`NUT-03`), inline claim cards, and `/pay`.

## IRC Commands

- `/join #channel` — Join or switch to a mesh channel
- `/leave` — Leave the current channel
- `/msg <nick|id> <text>` — Send an E2EE direct message
- `/who` — List discovered BLE/mesh/Nostr peers
- `/nick <name>` — Change display nickname
- `/geo <geohash|lat,lon>` — Join a Nostr Geohash room
- `/pow <0..16>` — Set NIP-13 Proof-of-Work difficulty for Geohash rooms
- `/pay <sats|token>` — Send or claim Cashu eCash tokens
- `/mode <everyday|stealth>` — Switch persistence mode
- `/perf` — Show display Hz and frame timings
- `/clear` — Clear current room log
- `/wipe` — Trigger immediate Panic Wipe (or triple-tap tab/chat headers)

## Building & Testing

```bash
flutter analyze --no-pub
flutter test -r expanded --no-pub
flutter build apk --release --split-per-abi
flutter build windows --release
```

## Support the Project

If SheChat is useful to you, you can support ongoing open-source development:

👉 **[Buy Me a Chai](https://www.buymeachai.in/ryper)**

## License

SheChat is open-source software licensed under the [MIT License](./LICENSE).
