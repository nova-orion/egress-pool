// proxy-client.mjs — how to route Node.js requests through the ovpn-pool
// endpoint (HTTP proxy :8888 / SOCKS5 :1080). Per-request agents only —
// nothing global is changed, so other traffic is untouched.
//
// Deps: npm i undici axios socks-proxy-agent
//   (undici is bundled inside Node's fetch but not importable by name;
//    install it to get ProxyAgent. Works on Node >= 18.)
//
// Run against a live pool:
//   node examples/nodejs/proxy-client.mjs http://127.0.0.1:8888 "https://api.ipify.org?format=text"
//   node examples/nodejs/proxy-client.mjs socks5://127.0.0.1:1080 "https://api.ipify.org?format=text"

import { ProxyAgent } from 'undici'
import axios from 'axios'
import { SocksProxyAgent } from 'socks-proxy-agent'

const [endpoint, url] = process.argv.slice(2)
if (!endpoint || !url) {
    console.error('usage: proxy-client.mjs <http://proxy:8888|socks5://proxy:1080> <url>')
    process.exit(2)
}

// ---- fetch: per-request dispatcher (HTTP or SOCKS5 proxy) --------------
const res = await fetch(url, { dispatcher: new ProxyAgent(endpoint) })
console.log('fetch        :', res.status, (await res.text()).trim())

// ---- axios + HTTP proxy (built-in `proxy` option, CONNECT tunneling) ---
const r2 = await axios.get(url, { proxy: parseProxy(endpoint) })
console.log('axios http   :', r2.status, String(r2.data).trim())

// ---- axios + SOCKS5 (agent) ---------------------------------------------
const r3 = await axios.get(url, { httpsAgent: new SocksProxyAgent(endpoint) })
console.log('axios socks  :', r3.status, String(r3.data).trim())

function parseProxy(ep) {
    const u = new URL(ep)
    return { host: u.hostname, port: Number(u.port), protocol: u.protocol.replace(':', '') }
}