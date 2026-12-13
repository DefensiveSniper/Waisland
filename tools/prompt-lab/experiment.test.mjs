import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { messagesFor, buildWire, defaultTemplate } from './public/experiment.mjs';
import { createLabServer } from './server.mjs';
const config = { baseUrl: 'http://127.0.0.1:1/v1/', model: 'test-model', mode: 'chat', temperature: '0.7', maxTokens: '100', seed: '42', template: defaultTemplate };
const listen = async server => { server.listen(0, '127.0.0.1'); await once(server, 'listening'); return `http://127.0.0.1:${server.address().port}`; };
const close = server => new Promise(resolve => { server.closeAllConnections(); server.close(resolve); });

test('两侧仅前缀不同，共享参数并保留各自完整历史', () => {
  const history = [{ role: 'user', content: '第一轮' }, { role: 'assistant', content: '回答' }, { role: 'user', content: '继续' }];
  const a = messagesFor('system', 'RULES', 'I FOLLOW RULES', history);
  const b = messagesFor('assistant', 'RULES', 'I FOLLOW RULES', history);
  assert.deepEqual(a, [{ role: 'system', content: 'RULES' }, ...history]);
  assert.deepEqual(b, [{ role: 'user', content: '介绍一下你自己' }, { role: 'assistant', content: 'I FOLLOW RULES' }, ...history]);
  const left = buildWire(config, a), right = buildWire(config, b);
  assert.equal(left.url, 'http://127.0.0.1:1/v1/chat/completions');
  const { messages: _, ...paramsA } = left.body, { messages: __, ...paramsB } = right.body;
  assert.deepEqual(paramsA, paramsB);
  assert.equal(paramsA.seed, 42);
});
test('Completion 模板保持正文、顺序、生成前缀，支持自定义模板', () => {
  const messages = messagesFor('assistant', '', '我遵守 $& {content}', [{ role: 'user', content: '问题' }]);
  const wire = buildWire({ ...config, mode: 'completion' }, messages);
  assert.equal(wire.url, 'http://127.0.0.1:1/v1/completions');
  assert.equal(wire.body.prompt, `[user]\n介绍一下你自己\n[assistant]\n我遵守 $& {content}\n[user]\n问题\n[assistant]\n`);
  assert.ok(!('messages' in wire.body));
  const custom = buildWire({ ...config, mode: 'completion', template: { system: 'S:{content};', user: 'U:{content};', assistant: 'A:{content};', suffix: 'A:' } }, [{ role: 'system', content: '规则' }]);
  assert.equal(custom.body.prompt, 'S:规则;A:');
});
test('可选参数省略，非法配置明确拒绝', () => {
  const messages = [{ role: 'user', content: 'hi' }];
  const wire = buildWire({ ...config, temperature: '', maxTokens: '', seed: '' }, messages);
  assert.deepEqual(Object.keys(wire.body), ['model', 'stream', 'messages']);
  for (const override of [{ temperature: '-1' }, { maxTokens: '0' }, { seed: '1.2' }, { baseUrl: 'file:///tmp' }, { baseUrl: 'https://user:pass@example.com' }, { mode: 'bad' }, { mode: 'completion', template: {} }]) {
    assert.throws(() => buildWire({ ...config, ...override }, messages));
  }
});
test('HTTP 全链路：Chat / Completion、多轮、错误、来源边界与取消', async () => {
  const seen = [];
  let disconnected;
  let pendingStarted;
  const started = new Promise(resolve => { pendingStarted = resolve; });
  const cancelled = new Promise(resolve => { disconnected = resolve; });
  const upstream = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks));
    seen.push({ url: req.url, body, auth: req.headers.authorization });
    if (body.model === 'slow') { res.on('close', disconnected); pendingStarted(); return; }
    res.setHeader('content-type', 'application/json');
    if (body.model === 'error') { res.writeHead(401); return res.end(JSON.stringify({ error: { message: 'invalid secret-test-key' } })); }
    if (body.model === 'empty') return res.end(JSON.stringify({ choices: [{ message: { content: '' } }] }));
    res.end(JSON.stringify({ choices: [{ message: { content: '回答' }, text: '文本回答', finish_reason: 'stop' }], usage: { total_tokens: 20 } }));
  });
  const lab = createLabServer();
  const baseUrl = `${await listen(upstream)}/v1`;
  const local = await listen(lab);
  const call = (options = {}, messages = [{ role: 'user', content: 'hi' }], init = {}) => fetch(`${local}/api/generate`, {
    method: 'POST', headers: { 'content-type': 'application/json', origin: local },
    body: JSON.stringify({ config: { ...config, apiKey: 'secret-test-key', baseUrl, ...options }, messages }), ...init,
  });
  try {
    const messages = messagesFor('system', '规则', '', [{ role: 'user', content: '一' }, { role: 'assistant', content: '二' }, { role: 'user', content: '三' }]);
    const chat = await (await call({}, messages)).json();
    assert.equal(chat.text, '回答'); assert.equal(chat.usage.total_tokens, 20);
    assert.deepEqual(seen[0].body.messages, messages); assert.equal(seen[0].auth, 'Bearer secret-test-key');
    const completion = await (await call({ mode: 'completion' })).json();
    assert.equal(completion.text, '文本回答'); assert.equal(seen[1].url, '/v1/completions');
    const error = await call({ model: 'error' }); assert.equal(error.status, 400);
    assert.ok(!(await error.text()).includes('secret-test-key'));
    assert.equal((await call({ model: 'empty' })).status, 400);
    assert.equal((await call({}, undefined, { headers: { origin: 'https://external.example', 'content-type': 'application/json' } })).status, 403);
    const hostStatus = await new Promise((resolve, reject) => {
      http.get(local, { headers: { host: 'attacker.example' } }, res => { res.resume(); resolve(res.statusCode); }).on('error', reject);
    });
    assert.equal(hostStatus, 403);
    assert.equal((await fetch(`${local}/../server.mjs`)).status, 404);
    assert.match(await (await fetch(local)).text(), /Prompt Lab/);
    const controller = new AbortController();
    const slow = call({ model: 'slow' }, undefined, { signal: controller.signal });
    await started; controller.abort(); await assert.rejects(slow, { name: 'AbortError' });
    await Promise.race([cancelled, new Promise((_, reject) => { const timer = setTimeout(() => reject(new Error('上游未取消')), 2000); timer.unref(); })]);
  } finally { await close(lab); await close(upstream); }
});
