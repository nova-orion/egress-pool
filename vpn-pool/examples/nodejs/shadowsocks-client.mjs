// Encrypted (Shadowsocks) proxy via a local ss-local shim.
//
// Node has NO native Shadowsocks client: `fetch`/`axios` speak HTTP/SOCKS5
// only, and the Node Shadowsocks packages (`shadowsocks`, `ss-local`) are
// stream-cipher only (aes-256-cfb ...) while Gluetun's Shadowsocks is
// AEAD-only (chacha20-ietf-poly1305 / aes-256-gcm). So run an AEAD-capable
// ss-local (shadowsocks-rust / shadowsocks-libev) that decrypts and
// forwards to a local HTTP/SOCKS5 port, then point Node at that port:
//
//   ss-local -s 127.0.0.1:8388 -k '$SHADOWSOCKS_PASSWORD' \
//     -m chacha20-ietf-poly1305 -l 10809
//   node shadowsocks-client.mjs
//
// The client->Gluetun leg is now AEAD-encrypted; inside the envelope,
// undici speaks plain SOCKS5 (then HTTP). Set SS_LOCAL to the shim port.

import { ProxyAgent, fetch } from "undici";

const SS_LOCAL = process.env.SS_LOCAL ?? "127.0.0.1:10809";

const exitIp = await fetch("https://api.ipify.org", {
  dispatcher: new ProxyAgent(`socks5://${SS_LOCAL}`),
}).then((r) => r.text());

console.log(`exit IP via Shadowsocks (AEAD) leg: ${exitIp}`);