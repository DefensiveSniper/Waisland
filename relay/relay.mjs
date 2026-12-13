#!/usr/bin/env node
// WAI 移动端桥接多设备中转（v2）：同时支持 WebSocket 与 watchOS HTTPS 长轮询，全程仅见密文与路由头。
// 用法：WAISLAND_RELAY_TOKEN=<随机串> node relay.mjs [端口]（无 token 时仅允许本机回环）。

import http from 'node:http';
import { WebSocketServer } from 'ws';

const PORT = Number(process.argv[2] || process.env.PORT || 8787);
const HOST = process.env.HOST || '127.0.0.1';
const TOKEN = process.env.WAISLAND_RELAY_TOKEN || '';
const MAX_ISLANDS = Number(process.env.WAISLAND_RELAY_MAX_ISLANDS || 4);
const MAX_CLIENTS = Number(process.env.WAISLAND_RELAY_MAX_CLIENTS || 16);
const HTTP_CLIENT_TTL_MS = 65_000;
const HTTP_MAX_WAIT_MS = 25_000;
const HTTP_MAX_QUEUE = 128;
const HTTP_POLL_COALESCE_MS = 15;
const HTTP_HANDSHAKE_COALESCE_MS = 45;
const MAX_PAYLOAD_BYTES = 4 * 1024 * 1024;
const MAX_HISTORY_CACHE_BYTES = 256 * 1024;
const MAX_HISTORY_CACHE_DEVICES = 64;

const isLoopbackAddr = (ip = '') =>
  ip === '127.0.0.1' || ip === '::1' || ip === '::ffff:127.0.0.1';

const stamp = () => new Date().toISOString().slice(11, 23);
const log = (...args) => console.log(`[${stamp()}]`, ...args);

const islands = new Set();
// 统一客户端表：ws 客户端（kind='ws'）与 watchOS 长轮询会话（kind='http'）共享同一套路由与在线状态。
const clientsByConnId = new Map();
const clientsByDeviceId = new Map();
let connSeq = 0;
// 每台设备一份历史首页密文（只存内存）；设备上线即下发，密钥在端侧，本服务无法解读
const historyCacheByDevice = new Map();

function storeHistoryCache(obj) {
  const deviceId = typeof obj.targetDeviceId === 'string' ? obj.targetDeviceId : '';
  if (!deviceId) return;
  const payload = typeof obj.payload === 'string' ? obj.payload : '';
  if (!payload) {
    historyCacheByDevice.delete(deviceId);
    log(`  island 清除 ${deviceId} 的历史缓存`);
    return;
  }
  if (payload.length > MAX_HISTORY_CACHE_BYTES) return;
  historyCacheByDevice.delete(deviceId);
  if (historyCacheByDevice.size >= MAX_HISTORY_CACHE_DEVICES) {
    historyCacheByDevice.delete(historyCacheByDevice.keys().next().value);
  }
  const frame = JSON.stringify({ type: 'historyCache', targetDeviceId: deviceId, payload });
  historyCacheByDevice.set(deviceId, frame);
  log(`  island 更新 ${deviceId} 的历史缓存（${payload.length}B）`);
}

function authorizeRequest(req, url) {
  const remote = req.socket.remoteAddress ?? '';
  if (req.headers.origin) {
    return { ok: false, status: 403, message: 'Forbidden' };
  }
  if (TOKEN) {
    if (url.searchParams.get('token') !== TOKEN) {
      log(`✗ 拒绝 ${remote}：token 不符`);
      return { ok: false, status: 401, message: 'Unauthorized' };
    }
  } else if (!isLoopbackAddr(remote)) {
    log(`✗ 拒绝 ${remote}：未配置 WAISLAND_RELAY_TOKEN，仅允许本机`);
    return { ok: false, status: 403, message: 'Token required' };
  }
  return { ok: true, status: 200, message: 'OK' };
}

function onlineDeviceList() {
  const ids = [];
  for (const [deviceId, set] of clientsByDeviceId.entries()) {
    for (const client of set) {
      if (client.isOpen()) {
        ids.push(deviceId);
        break;
      }
    }
  }
  return ids;
}

function peerStatusFrame() {
  return JSON.stringify({
    type: 'peerStatus',
    islandOnline: islands.size > 0,
    onlineDevices: onlineDeviceList(),
  });
}

function announcePeers({ skipClientConnId = null } = {}) {
  const frame = peerStatusFrame();
  for (const ws of islands) {
    if (ws.readyState === ws.OPEN) ws.send(frame);
  }
  for (const client of clientsByConnId.values()) {
    if (skipClientConnId && client.connId === skipClientConnId) continue;
    if (client.isOpen()) client.sendFrame(frame);
  }
}

function registerClient(client, { deferAnnounce = false } = {}) {
  clientsByConnId.set(client.connId, client);
  if (!clientsByDeviceId.has(client.deviceId)) clientsByDeviceId.set(client.deviceId, new Set());
  clientsByDeviceId.get(client.deviceId).add(client);
  log(`+ client(${client.deviceId}/${client.connId}/${client.kind}) 上线（islands=${islands.size} clients=${clientsByConnId.size}）`);
  const cached = historyCacheByDevice.get(client.deviceId);
  if (cached) client.sendFrame(cached);
  if (!deferAnnounce) announcePeers();
}

function unregisterClient(client) {
  if (!clientsByConnId.delete(client.connId)) return;
  const group = clientsByDeviceId.get(client.deviceId);
  if (group) {
    group.delete(client);
    if (group.size === 0) clientsByDeviceId.delete(client.deviceId);
  }
  if (client.kind === 'http') {
    client.flushWaiter([]);
  }
  log(`- client(${client.deviceId}/${client.connId}/${client.kind}) 下线（islands=${islands.size} clients=${clientsByConnId.size}）`);
  announcePeers();
}

function forwardToIslands(client, obj) {
  obj.connId = client.connId;
  if (!obj.deviceId) obj.deviceId = client.deviceId;
  const text = JSON.stringify(obj);
  let delivered = 0;
  for (const island of islands) {
    if (island.readyState === island.OPEN) {
      island.send(text);
      delivered += 1;
    }
  }
  log(`  client(${client.deviceId}/${client.kind}) → island×${delivered}: ${obj.type ?? '?'}`);
  return delivered;
}

function forwardFromIsland(obj) {
  const text = JSON.stringify(obj);
  let delivered = 0;
  if (obj.connId && clientsByConnId.has(obj.connId)) {
    const target = clientsByConnId.get(obj.connId);
    if (target.isOpen()) {
      target.sendFrame(text);
      delivered = 1;
    }
  } else if (obj.targetDeviceId && clientsByDeviceId.has(obj.targetDeviceId)) {
    for (const target of clientsByDeviceId.get(obj.targetDeviceId)) {
      if (target.isOpen()) {
        target.sendFrame(text);
        delivered += 1;
      }
    }
  }
  log(`  island → ${obj.targetDeviceId ?? obj.connId ?? '?'}×${delivered}: ${obj.type ?? '?'}`);
}

function createHTTPClient(deviceId, requestedConnId, { deferAnnounce = false } = {}) {
  if (requestedConnId && clientsByConnId.has(requestedConnId)) {
    const existing = clientsByConnId.get(requestedConnId);
    if (existing.kind === 'http' && existing.deviceId === deviceId) {
      existing.lastSeen = Date.now();
      return { client: existing, isNew: false };
    }
  }

  // 同设备建立新长轮询会话时回收其旧 HTTP 会话，避免异常断网后堆积占用配额。
  const previous = clientsByDeviceId.get(deviceId);
  if (previous) {
    for (const old of [...previous]) {
      if (old.kind === 'http') unregisterClient(old);
    }
  }
  if (clientsByConnId.size >= MAX_CLIENTS) return null;

  const validRequested = requestedConnId
    && /^h-[A-Za-z0-9_-]{1,36}$/.test(requestedConnId)
    && !clientsByConnId.has(requestedConnId);
  const connId = validRequested ? requestedConnId : `h-${++connSeq}`;
  const client = {
    kind: 'http',
    connId,
    deviceId,
    lastSeen: Date.now(),
    queue: [],
    waiter: null,
    waiterTimer: null,
    coalesceTimer: null,
    waiterCoalesceMs: 0,
    waiterExtra: null,
    isOpen: () => true,
    sendFrame(text) {
      this.queue.push(text);
      if (this.queue.length > HTTP_MAX_QUEUE) this.queue.shift();
      if (this.waiter) {
        if (this.waiterCoalesceMs > 0) {
          if (!this.coalesceTimer) {
            this.coalesceTimer = setTimeout(() => {
              this.coalesceTimer = null;
              const batch = this.queue.splice(0, this.queue.length);
              this.flushWaiter(batch);
            }, this.waiterCoalesceMs);
          }
        } else {
          const batch = this.queue.splice(0, this.queue.length);
          this.flushWaiter(batch);
        }
      }
    },
    attachWaiter(res, waitMs, { extraFields = null, coalesceMs = HTTP_POLL_COALESCE_MS } = {}) {
      if (this.waiter) this.flushWaiter([]);
      if (this.queue.length > 0) {
        const batch = this.queue.splice(0, this.queue.length);
        writeJSON(res, 200, { ...(extraFields || {}), connId: this.connId, envelopes: batch });
        return;
      }
      this.waiter = res;
      this.waiterExtra = extraFields;
      this.waiterCoalesceMs = coalesceMs;
      this.waiterTimer = setTimeout(() => this.flushWaiter([]), waitMs);
      res.on('close', () => {
        if (this.waiter === res) {
          if (this.waiterTimer) { clearTimeout(this.waiterTimer); this.waiterTimer = null; }
          if (this.coalesceTimer) { clearTimeout(this.coalesceTimer); this.coalesceTimer = null; }
          this.waiter = null;
          this.waiterExtra = null;
          this.waiterCoalesceMs = 0;
        }
      });
    },
    flushWaiter(envelopes) {
      if (this.waiterTimer) {
        clearTimeout(this.waiterTimer);
        this.waiterTimer = null;
      }
      if (this.coalesceTimer) {
        clearTimeout(this.coalesceTimer);
        this.coalesceTimer = null;
      }
      const res = this.waiter;
      const extra = this.waiterExtra;
      this.waiter = null;
      this.waiterExtra = null;
      this.waiterCoalesceMs = 0;
      if (res && !res.writableEnded) {
        writeJSON(res, 200, { ...(extra || {}), connId: this.connId, envelopes });
      }
    },
  };
  registerClient(client, { deferAnnounce });
  return { client, isNew: true };
}

function writeJSON(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(payload);
}

function readRequestBody(req, limitBytes) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > limitBytes) {
        reject(new Error('payload too large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

async function handleHTTP(req, res) {
  const url = new URL(req.url || '/', 'http://x');
  const auth = authorizeRequest(req, url);
  if (!auth.ok) {
    writeJSON(res, auth.status, { error: auth.message });
    return;
  }

  const pathname = url.pathname.replace(/\/+$/, '');
  const deviceId = (url.searchParams.get('deviceId') || '').trim();
  const connId = (url.searchParams.get('connId') || '').trim();

  if (req.method === 'POST' && pathname.endsWith('/http/send')) {
    if (!deviceId) {
      writeJSON(res, 400, { error: 'deviceId required' });
      return;
    }
    let bodyText = '';
    try {
      bodyText = await readRequestBody(req, MAX_PAYLOAD_BYTES);
    } catch {
      writeJSON(res, 413, { error: 'payload too large' });
      return;
    }
    let obj;
    try {
      obj = JSON.parse(bodyText);
    } catch {
      writeJSON(res, 400, { error: 'invalid json' });
      return;
    }
    const requestedWait = Number(url.searchParams.get('waitMs') || 0);
    const waitMs = Math.max(0, Math.min(Number.isFinite(requestedWait) ? requestedWait : 0, HTTP_MAX_WAIT_MS));
    const isHandshake = obj.type === 'sessionHello' || obj.type === 'pairHello';

    const created = createHTTPClient(deviceId, connId, { deferAnnounce: isHandshake });
    if (!created) {
      writeJSON(res, 503, { error: 'too many client connections' });
      return;
    }
    const { client, isNew } = created;
    client.lastSeen = Date.now();
    // 握手包先转发给 Mac 再广播在线态，避免 Mac 先收到 peerStatus 误发 sessionReset。
    const delivered = forwardToIslands(client, obj);
    if (isNew && isHandshake) {
      announcePeers({ skipClientConnId: client.connId });
    }
    if (waitMs > 0) {
      if (delivered === 0) {
        writeJSON(res, 200, { ok: true, connId: client.connId, delivered: 0, envelopes: [peerStatusFrame()] });
        return;
      }
      client.attachWaiter(res, waitMs, {
        extraFields: { ok: true, delivered },
        coalesceMs: isHandshake ? HTTP_HANDSHAKE_COALESCE_MS : HTTP_POLL_COALESCE_MS,
      });
      return;
    }
    writeJSON(res, 200, { ok: true, connId: client.connId, delivered });
    return;
  }

  if (req.method === 'GET' && pathname.endsWith('/http/poll')) {
    if (!deviceId) {
      writeJSON(res, 400, { error: 'deviceId required' });
      return;
    }
    const created = createHTTPClient(deviceId, connId);
    if (!created) {
      writeJSON(res, 503, { error: 'too many client connections' });
      return;
    }
    const { client } = created;
    client.lastSeen = Date.now();
    const requestedWait = Number(url.searchParams.get('waitMs') || 20000);
    const waitMs = Math.max(0, Math.min(Number.isFinite(requestedWait) ? requestedWait : 20000, HTTP_MAX_WAIT_MS));
    client.attachWaiter(res, waitMs, { coalesceMs: HTTP_POLL_COALESCE_MS });
    return;
  }

  if (req.method === 'POST' && pathname.endsWith('/http/close')) {
    if (connId && clientsByConnId.has(connId)) {
      const existing = clientsByConnId.get(connId);
      if (existing.kind === 'http' && (!deviceId || existing.deviceId === deviceId)) {
        unregisterClient(existing);
      }
    }
    writeJSON(res, 200, { ok: true });
    return;
  }

  writeJSON(res, 404, { error: 'Not Found' });
}

const server = http.createServer((req, res) => {
  handleHTTP(req, res).catch(() => {
    if (!res.headersSent) writeJSON(res, 500, { error: 'internal error' });
  });
});

const wss = new WebSocketServer({
  noServer: true,
  maxPayload: MAX_PAYLOAD_BYTES,
});

// 握手阶段拒掉浏览器 Origin 与非法 token，避免未授权方进入重连循环。
server.on('upgrade', (req, socket, head) => {
  const url = new URL(req.url || '/', 'http://x');
  const auth = authorizeRequest(req, url);
  if (!auth.ok) {
    socket.write(`HTTP/1.1 ${auth.status} ${auth.message}\r\nConnection: close\r\n\r\n`);
    socket.destroy();
    return;
  }
  wss.handleUpgrade(req, socket, head, (ws) => {
    wss.emit('connection', ws, req);
  });
});

wss.on('connection', (ws, req) => {
  const url = new URL(req.url || '/', 'http://x');
  const remote = req.socket.remoteAddress ?? '';
  const role = url.searchParams.get('role') === 'island' ? 'island' : 'client';

  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });

  if (role === 'island') {
    if (islands.size >= MAX_ISLANDS) {
      log(`✗ 拒绝 ${remote}：island 连接数已达上限 ${MAX_ISLANDS}`);
      ws.close(4002, 'too many island connections');
      return;
    }
    islands.add(ws);
    log(`+ island 上线（islands=${islands.size} clients=${clientsByConnId.size}）`);
    announcePeers();

    ws.on('message', (raw) => {
      let obj;
      try { obj = JSON.parse(raw.toString()); } catch { return; }
      // 缓存只接受岛侧写入；同时照常转发，让在线设备立刻拿到新首页
      if (obj.type === 'historyCache') {
        storeHistoryCache(obj);
        if (!obj.payload) return;
      }
      forwardFromIsland(obj);
    });

    ws.on('close', () => {
      islands.delete(ws);
      log(`- island 下线（islands=${islands.size} clients=${clientsByConnId.size}）`);
      announcePeers();
    });
    ws.on('error', () => {});
    return;
  }

  if (clientsByConnId.size >= MAX_CLIENTS) {
    log(`✗ 拒绝 ${remote}：client 连接数已达上限 ${MAX_CLIENTS}`);
    ws.close(4002, 'too many client connections');
    return;
  }
  const connId = `c-${++connSeq}`;
  const deviceId = (url.searchParams.get('deviceId') || '').trim() || connId;
  const client = {
    kind: 'ws',
    connId,
    deviceId,
    ws,
    isOpen: () => ws.readyState === ws.OPEN,
    sendFrame(text) {
      if (ws.readyState === ws.OPEN) ws.send(text);
    },
  };
  registerClient(client);

  ws.on('message', (raw) => {
    let obj;
    try { obj = JSON.parse(raw.toString()); } catch { return; }
    forwardToIslands(client, obj);
  });

  ws.on('close', () => unregisterClient(client));
  ws.on('error', () => {});
});

const heartbeat = setInterval(() => {
  for (const ws of [...islands]) {
    if (!ws.isAlive) {
      ws.terminate();
      continue;
    }
    ws.isAlive = false;
    ws.ping();
  }
  const now = Date.now();
  for (const client of [...clientsByConnId.values()]) {
    if (client.kind === 'ws') {
      if (!client.ws.isAlive) {
        client.ws.terminate();
        continue;
      }
      client.ws.isAlive = false;
      client.ws.ping();
    } else if (now - client.lastSeen > HTTP_CLIENT_TTL_MS && !client.waiter) {
      unregisterClient(client);
    }
  }
}, 15000);

server.on('close', () => clearInterval(heartbeat));

server.listen(PORT, HOST, () => {
  const address = server.address();
  const actualPort = typeof address === 'object' && address ? address.port : PORT;
  log(`RELAY_READY port=${actualPort} token=${TOKEN ? 'enabled' : 'loopback-only'} maxClients=${MAX_CLIENTS} transports=ws+http`);
});
