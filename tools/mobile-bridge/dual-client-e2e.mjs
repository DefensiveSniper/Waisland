#!/usr/bin/env node
// 双客户端端到端联调验收：真实中转服务 + 真实 Waisland 二进制 + 模拟 iPhone 与 Watch。
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import * as mb from './crypto.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, '../..');
const requireFromRelay = createRequire(path.join(repoRoot, 'relay/package.json'));
const { WebSocket } = requireFromRelay('ws');

const waislandBin = process.argv[2] || path.join(repoRoot, '.build/debug/Waisland');
const PAIRING_CODE = 'K7M2P9Q4R8T3V6W5X2Y9';

function assert(cond, msg) {
  if (!cond) throw new Error(`Assertion failed: ${msg}`);
}

class FakeMobileClient {
  constructor({ relayURL, deviceId, deviceName, deviceKind, transport = 'ws' }) {
    this.relayURL = relayURL;
    this.deviceId = deviceId;
    this.deviceName = deviceName;
    this.deviceKind = deviceKind;
    this.transport = transport;
    this.identity = mb.generateKeyPair();
    this.staticKey = null;
    this.liveKey = null;
    this.pendingEphemeralPrivateKey = null;
    this.sendCounter = 0;
    this.nextExpectedCounter = 0;
    this.events = [];
    this.rawEvents = [];
    this.waiters = [];
    this.rawWaiters = [];
    this.ws = null;
    this.httpConnId = null;
    this.httpAbort = null;
    this.httpClosed = false;
    this.httpSendChain = Promise.resolve();
    this.lastCounter0Ciphertext = null;
  }

  _httpBase() {
    return this.relayURL.replace(/^ws:/, 'http:').replace(/^wss:/, 'https:').replace(/\/+$/, '');
  }

  async connect() {
    if (this.transport === 'http') {
      this.httpConnId = `h-e2e-${this.deviceId}`;
      this.httpClosed = false;
      this.httpAbort = new AbortController();
      this._httpPollLoop();
      return;
    }
    const url = `${this.relayURL}?role=client&deviceId=${encodeURIComponent(this.deviceId)}`;
    this.ws = new WebSocket(url);
    this.ws.on('message', (raw) => this._onRaw(raw.toString()));
    await new Promise((resolve, reject) => {
      this.ws.once('open', resolve);
      this.ws.once('error', reject);
    });
  }

  async _httpPollLoop() {
    const base = this._httpBase();
    while (!this.httpClosed) {
      const url = `${base}/http/poll?deviceId=${encodeURIComponent(this.deviceId)}&connId=${encodeURIComponent(this.httpConnId)}&waitMs=5000`;
      try {
        const res = await fetch(url, { signal: this.httpAbort.signal });
        if (!res.ok) throw new Error(`HTTP poll ${res.status}`);
        const json = await res.json();
        for (const text of json.envelopes || []) {
          this._onRaw(text);
        }
      } catch {
        if (this.httpClosed) return;
        await new Promise((r) => setTimeout(r, 100));
      }
    }
  }

  _sendRaw(obj, { waitMs = 0 } = {}) {
    const body = JSON.stringify(obj);
    if (this.transport === 'http') {
      const waitQuery = waitMs > 0 ? `&waitMs=${waitMs}` : '';
      const url = `${this._httpBase()}/http/send?deviceId=${encodeURIComponent(this.deviceId)}&connId=${encodeURIComponent(this.httpConnId)}${waitQuery}`;
      this.httpSendChain = this.httpSendChain.then(() =>
        fetch(url, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body,
        }).then(async (res) => {
          if (!res.ok) throw new Error(`HTTP send ${res.status}`);
          const json = await res.json().catch(() => null);
          for (const text of json?.envelopes || []) {
            this._onRaw(text);
          }
        })
      );
      return;
    }
    this.ws.send(body);
  }

  _onRaw(text) {
    const env = JSON.parse(text);
    this.rawEvents.push(env);
    // 收到 sessionAck 时同步派生 liveKey，保证同批次紧随其后的主动 snapshot 密文可直接解密。
    if (env.type === 'sessionAck' && this.staticKey && this.pendingEphemeralPrivateKey) {
      const opened = mb.openCombined(Buffer.from(env.payload, 'base64'), this.staticKey);
      const ack = JSON.parse(opened.plaintext.toString('utf8'));
      const islandEph = Buffer.from(ack.ephemeralPublicKey, 'base64');
      this.liveKey = mb.liveSessionKey(this.staticKey, this.pendingEphemeralPrivateKey, islandEph, this.deviceId);
      this.pendingEphemeralPrivateKey = null;
      this.sendCounter = 0;
      this.nextExpectedCounter = 0;
    }
    for (let i = this.rawWaiters.length - 1; i >= 0; i -= 1) {
      if (this.rawWaiters[i].pred(env)) {
        const { resolve } = this.rawWaiters.splice(i, 1)[0];
        resolve(env);
      }
    }
    if (env.type === 'enc' && this.liveKey) {
      const opened = mb.openCombined(Buffer.from(env.payload, 'base64'), this.liveKey);
      assert(opened.direction === mb.Direction.island, `${this.deviceId}: bad direction`);
      assert(opened.counter >= this.nextExpectedCounter, `${this.deviceId}: replay/out-of-order`);
      this.nextExpectedCounter = opened.counter + 1;
      const event = JSON.parse(opened.plaintext.toString('utf8'));
      this.events.push(event);
      for (let i = this.waiters.length - 1; i >= 0; i -= 1) {
        if (this.waiters[i].pred(event)) {
          const { resolve } = this.waiters.splice(i, 1)[0];
          resolve(event);
        }
      }
    }
  }

  waitRaw(pred, timeoutMs = 10000) {
    const existing = this.rawEvents.find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`${this.deviceId}: waitRaw timeout`)), timeoutMs);
      this.rawWaiters.push({
        pred,
        resolve: (v) => { clearTimeout(timer); resolve(v); },
      });
    });
  }

  waitEvent(pred, timeoutMs = 10000) {
    const existing = this.events.find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`${this.deviceId}: waitEvent timeout`)), timeoutMs);
      this.waiters.push({
        pred,
        resolve: (v) => { clearTimeout(timer); resolve(v); },
      });
    });
  }

  async pair(code, expectedFingerprint) {
    const pKey = mb.pairingKey(code);
    const body = {
      deviceId: this.deviceId,
      deviceName: this.deviceName,
      deviceKind: this.deviceKind,
      publicKey: this.identity.rawPublic.toString('base64'),
    };
    const sealed = mb.sealRandom(Buffer.from(JSON.stringify(body), 'utf8'), pKey);
    const ackPromise = this.waitRaw((e) => e.type === 'pairAck');
    this._sendRaw({
      type: 'pairHello',
      deviceId: this.deviceId,
      payload: sealed.toString('base64'),
    });
    const ackEnv = await ackPromise;
    const opened = mb.openCombined(Buffer.from(ackEnv.payload, 'base64'), pKey);
    const ack = JSON.parse(opened.plaintext.toString('utf8'));
    const islandPub = Buffer.from(ack.publicKey, 'base64');
    const fp = mb.fingerprint(islandPub);
    assert(fp === expectedFingerprint, `${this.deviceId}: fingerprint mismatch ${fp} != ${expectedFingerprint}`);
    this.staticKey = mb.staticSessionKey(this.identity.privateKey, islandPub, this.deviceId, code);
  }

  async startSession() {
    const eph = mb.generateKeyPair();
    this.pendingEphemeralPrivateKey = eph.privateKey;
    const body = { ephemeralPublicKey: eph.rawPublic.toString('base64') };
    const sealed = mb.sealRandom(Buffer.from(JSON.stringify(body), 'utf8'), this.staticKey);
    const ackPromise = this.waitRaw((e) => e.type === 'sessionAck');
    this._sendRaw({
      type: 'sessionHello',
      deviceId: this.deviceId,
      payload: sealed.toString('base64'),
    }, { waitMs: this.transport === 'http' ? 4500 : 0 });
    await ackPromise;
    assert(this.liveKey, `${this.deviceId}: liveKey not derived on sessionAck`);
  }

  sendCommand(cmd) {
    const counter = this.sendCounter++;
    const sealed = mb.sealCounted(
      Buffer.from(JSON.stringify(cmd), 'utf8'),
      this.liveKey,
      mb.Direction.client,
      counter
    );
    const payload = sealed.toString('base64');
    if (counter === 0) this.lastCounter0Ciphertext = payload;
    this._sendRaw({ type: 'enc', deviceId: this.deviceId, payload });
  }

  replayCounter0() {
    assert(this.lastCounter0Ciphertext, 'no counter-0 packet captured');
    this._sendRaw({
      type: 'enc',
      deviceId: this.deviceId,
      payload: this.lastCounter0Ciphertext,
    });
  }

  close() {
    if (this.transport === 'http') {
      this.httpClosed = true;
      this.httpAbort?.abort();
      if (this.httpConnId) {
        const url = `${this._httpBase()}/http/close?deviceId=${encodeURIComponent(this.deviceId)}&connId=${encodeURIComponent(this.httpConnId)}`;
        fetch(url, { method: 'POST' }).catch(() => {});
      }
      return;
    }
    this.ws?.close();
  }
}

function waitLine(proc, regex, label, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    let buffer = '';
    const timer = setTimeout(() => reject(new Error(`${label} timeout; output:\n${buffer}`)), timeoutMs);
    const onData = (chunk) => {
      const text = chunk.toString();
      buffer += text;
      const match = buffer.match(regex);
      if (match) {
        clearTimeout(timer);
        proc.stdout.off('data', onData);
        resolve(match);
      }
    };
    proc.stdout.on('data', onData);
  });
}

async function main() {
  const relayProc = spawn('node', [path.join(repoRoot, 'relay/relay.mjs'), '0'], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const relayLogs = [];
  relayProc.stdout.on('data', (d) => relayLogs.push(d.toString()));
  relayProc.stderr.on('data', (d) => relayLogs.push(d.toString()));
  let islandProc = null;
  let iphone = null;
  let watch = null;

  try {
    const relayMatch = await waitLine(relayProc, /RELAY_READY port=(\d+)/, 'relay');
    const port = Number(relayMatch[1]);
    const relayURL = `ws://127.0.0.1:${port}`;
    console.log(`[e2e] relay ready on ${relayURL}`);

    islandProc = spawn(waislandBin, [], {
      env: {
        ...process.env,
        WAI_MOBILE_BRIDGE_E2E: relayURL,
        WAI_MOBILE_BRIDGE_CODE: PAIRING_CODE,
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    const islandStderr = [];
    islandProc.stderr.on('data', (d) => islandStderr.push(d.toString()));

    const readyMatch = await waitLine(islandProc, /E2E_READY code=(\S+) fp=([0-9A-F ]+)/, 'island');
    const islandFP = readyMatch[2].trim();
    console.log(`[e2e] island ready fp=${islandFP}`);

    // 1. iPhone 扫码配对并握手
    iphone = new FakeMobileClient({
      relayURL,
      deviceId: 'e2e-iphone',
      deviceName: 'iPhone 13 Pro',
      deviceKind: 'iphone',
    });
    await iphone.connect();
    await iphone.waitRaw((e) => e.type === 'peerStatus' && e.islandOnline === true);
    await iphone.pair(PAIRING_CODE, islandFP);
    await iphone.startSession();
    iphone.sendCommand({ type: 'hello', clientVersion: '2.0', deviceKind: 'iphone', capabilities: ['needsYou'] });
    await iphone.waitEvent((e) => e.type === 'snapshot');
    console.log('[e2e] iPhone paired, live session & snapshot OK');

    // 验证 counter == 0 重放攻击被静默丢弃且不破坏后续通道
    iphone.replayCounter0();

    // 2. 方案 A：iPhone 经加密通道向 Mac 申请 Watch 引导码
    iphone.sendCommand({ type: 'requestWatchBootstrap' });
    const bootstrap = await iphone.waitEvent((e) => e.type === 'watchBootstrapIssued');
    assert(bootstrap.code && bootstrap.code.length === 20, 'invalid watch bootstrap code');
    assert(bootstrap.islandFingerprint === islandFP, 'bootstrap fingerprint mismatch');
    console.log('[e2e] Scheme A Watch bootstrap issued OK');

    // 3. Apple Watch 使用引导码经 HTTPS 长轮询（watchOS TN3135 传输层）独立配对并握手
    watch = new FakeMobileClient({
      relayURL,
      deviceId: 'e2e-watch',
      deviceName: 'Apple Watch S12',
      deviceKind: 'watch',
      transport: 'http',
    });
    await watch.connect();
    await watch.pair(bootstrap.code, bootstrap.islandFingerprint);
    await watch.startSession();
    watch.sendCommand({ type: 'hello', clientVersion: '2.0', deviceKind: 'watch', capabilities: ['needsYou'] });
    await watch.waitEvent((e) => e.type === 'snapshot');
    console.log('[e2e] Watch paired via Scheme A over HTTP long-poll & live session OK');

    // 4. 双端同时收到审批卡与脱敏凭证卡
    const [phoneApproval, watchApproval] = await Promise.all([
      iphone.waitEvent((e) => e.type === 'approvalRequested'),
      watch.waitEvent((e) => e.type === 'approvalRequested'),
    ]);
    assert(phoneApproval.id === watchApproval.id, 'approval id mismatch');
    assert(phoneApproval.targetId === 'ticket:t-e2e001', `unexpected targetId ${phoneApproval.targetId}`);

    const [phoneCred, watchCred] = await Promise.all([
      iphone.waitEvent((e) => e.type === 'userInputRequested'),
      watch.waitEvent((e) => e.type === 'userInputRequested'),
    ]);
    assert(phoneCred.restrictedOnMobile === true, 'credential must be restrictedOnMobile');
    assert(watchCred.restrictedOnMobile === true, 'watch credential must be restrictedOnMobile');
    console.log('[e2e] Both clients received approval + redacted credential card');

    // 5. Watch 点击批准 → iPhone 与 Watch 同步收到 approvalSettled
    watch.sendCommand({
      type: 'approvalDecision',
      id: watchApproval.id,
      approve: true,
      attemptId: 'watch-att-1',
    });
    const [phoneSettled, watchSettled] = await Promise.all([
      iphone.waitEvent((e) => e.type === 'approvalSettled' && e.id === phoneApproval.id),
      watch.waitEvent((e) => e.type === 'approvalSettled' && e.id === watchApproval.id),
    ]);
    assert(phoneSettled.approved === true, 'iPhone settled approved != true');
    assert(phoneSettled.settledBy === 'Apple Watch S12', `unexpected settledBy ${phoneSettled.settledBy}`);
    assert(watchSettled.approved === true, 'Watch settled approved != true');
    console.log('[e2e] Cross-device approval settlement broadcast OK');

    // 6. 凭证卡安全红线：非 decline 回答被拦截，显式 decline 后双端消解
    iphone.sendCommand({
      type: 'userInputAnswer',
      id: phoneCred.id,
      answers: { 'credential.action': ['provide'] },
      decline: false,
    });
    await new Promise((r) => setTimeout(r, 250));
    assert(
      !iphone.events.some((e) => e.type === 'userInputSettled' && e.id === phoneCred.id),
      'non-decline credential answer must not settle'
    );

    iphone.sendCommand({
      type: 'userInputAnswer',
      id: phoneCred.id,
      answers: {},
      decline: true,
    });
    await Promise.all([
      iphone.waitEvent((e) => e.type === 'userInputSettled' && e.id === phoneCred.id),
      watch.waitEvent((e) => e.type === 'userInputSettled' && e.id === watchCred.id),
    ]);
    console.log('[e2e] Credential redaction & explicit decline settlement OK');

    const exitCode = await new Promise((resolve) => {
      if (islandProc.exitCode !== null) return resolve(islandProc.exitCode);
      islandProc.once('exit', resolve);
    });
    assert(exitCode === 0, `island exited with ${exitCode}; stderr:\n${islandStderr.join('')}`);
    console.log('[e2e] ALL CHECKS PASSED');
  } finally {
    iphone?.close();
    watch?.close();
    islandProc?.kill('SIGTERM');
    relayProc.kill('SIGTERM');
  }
}

main().catch((err) => {
  console.error('[e2e] FAILED:', err);
  process.exit(1);
});
