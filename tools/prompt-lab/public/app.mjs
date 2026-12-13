import { defaultInstruction, defaultDeclaration, defaultTemplate, messagesFor, buildWire } from './experiment.mjs';
const $ = id => document.getElementById(id);
const sides = ['system', 'assistant'];
const lanes = Object.fromEntries(sides.map(side => [side, { history: [], records: [], error: '', pending: '', controller: null, lastRequest: null }]));
let active = null;
let rewriting = false;
let rewriteController = null;
let experimentId = crypto.randomUUID();
$('instruction').value = defaultInstruction;
$('declaration').value = defaultDeclaration;
$('template').value = JSON.stringify(defaultTemplate, null, 2);
const busy = () => rewriting || sides.some(side => lanes[side].controller);
function readSetup() {
  return { config: {
    baseUrl: $('base-url').value.trim(), apiKey: $('api-key').value.trim(), model: $('model').value.trim(),
    mode: $('mode').value, temperature: $('temperature').value, maxTokens: $('max-tokens').value,
    seed: $('seed').value, template: $('mode').value === 'completion' ? JSON.parse($('template').value) : null,
  }, instruction: $('instruction').value, declaration: $('declaration').value };
}
function snapshot() {
  const setup = readSetup();
  if (!setup.instruction.trim() || !setup.declaration.trim()) throw new Error('请填写两侧指令内容');
  buildWire(setup.config, messagesFor('system', setup.instruction, setup.declaration));
  return structuredClone(setup);
}
function update() {
  const working = busy();
  $('config-fields').disabled = !!active || working;
  $('reset').disabled = working;
  $('send-both').disabled = working;
  $('stop').hidden = !working;
  $('experiment-status').textContent = rewriting ? '正在改写声明' : working ? '正在生成回答' : active ? '实验进行中 · 配置已固定' : '准备实验';
  $('config-summary').textContent = active ? `${active.config.model} · ${active.config.mode} · 配置已固定` : '相同模型 · 相同采样参数';
  $('sync-status').textContent = JSON.stringify(lanes.system.history.filter(m=>m.role==='user')) === JSON.stringify(lanes.assistant.history.filter(m=>m.role==='user'))
    ? '两侧提问一致 · 会话历史各自维护' : '两侧提问已分叉 · 请结合上下文比较';
  for (const side of sides) {
    document.querySelector(`form[data-side="${side}"] button`).disabled = working;
    $(`input-${side}`).disabled = working;
    $(`error-${side}`).textContent = lanes[side].error;
  }
}
function render(side) {
  const lane = lanes[side];
  const container = $(`messages-${side}`);
  container.replaceChildren();
  if (!lane.history.length && !lane.pending) {
    const empty = document.createElement('div'); empty.className = 'empty';
    const symbol = document.createElement('span'); symbol.textContent = side === 'system' ? 'A' : 'B';
    const text = document.createElement('p'); text.textContent = side === 'system'
      ? '将强指导性规则放在 system 消息中，观察它如何影响后续回答。'
      : '将第一人称声明放在 assistant 历史中，观察模型如何延续这段自述。';
    empty.append(symbol, text); container.append(empty);
  }
  const display = [...lane.history];
  if (lane.pending) display.push({ role: 'user', content: lane.pending }, { role: 'assistant', content: '正在生成…', pending: true });
  for (const message of display) {
    const row = document.createElement('div'); row.className = `message ${message.role}${message.pending ? ' pending' : ''}`;
    const label = document.createElement('span'); label.className = 'message-label'; label.textContent = message.role === 'user' ? '你' : 'Assistant';
    const bubble = document.createElement('div'); bubble.className = 'bubble'; bubble.textContent = message.content;
    row.append(label, bubble); container.append(row);
  }
  const last = lane.records.at(-1);
  $(`meta-${side}`).textContent = lane.controller ? '请求处理中…' : last
    ? `${lane.records.length} 轮 · ${(last.elapsedMs / 1000).toFixed(2)} s${last.usage?.total_tokens != null ? ` · ${last.usage.total_tokens} tokens` : ''}${last.finishReason === 'length' ? ' · 输出已达到上限' : ''}`
    : '等待第一轮提问';
  container.scrollTop = container.scrollHeight;
}
async function generate(config, messages, signal) {
  const response = await fetch('/api/generate', { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ config, messages }), signal });
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || `HTTP ${response.status}`);
  return result;
}
async function send(side, text) {
  const lane = lanes[side];
  lane.error = ''; lane.pending = text; lane.controller = new AbortController();
  const messages = messagesFor(side, active.instruction, active.declaration, [...lane.history, { role: 'user', content: text }]);
  lane.lastRequest = buildWire(active.config, messages);
  render(side); update();
  try {
    const result = await generate(active.config, messages, lane.controller.signal);
    lane.history.push({ role: 'user', content: text }, { role: 'assistant', content: result.text });
    lane.records.push({ ...result, input: text, request: lane.lastRequest, timestamp: new Date().toISOString() });
    $(`input-${side}`).value = '';
    return true;
  } catch (error) {
    lane.error = `${error.name === 'AbortError' ? '已停止' : error.message}。本轮未写入历史，可在下方重试。`;
    $(`input-${side}`).value = text;
    return false;
  } finally { lane.pending = ''; lane.controller = null; render(side); update(); }
}
function prepare() {
  $('setup-error').textContent = '';
  try {
    if (!active) { active = snapshot(); $('settings').open = false; }
    return true;
  } catch (error) { $('setup-error').textContent = error.message; $('settings').open = true; return false; }
}
$('shared-form').addEventListener('submit', async event => {
  event.preventDefault();
  const text = $('shared-input').value.trim();
  if (busy() || !text || !prepare()) return;
  const results = await Promise.all(sides.map(side => send(side, text)));
  if (results.some(Boolean)) $('shared-input').value = '';
});
for (const side of sides) document.querySelector(`form[data-side="${side}"]`).addEventListener('submit', async event => {
  event.preventDefault();
  const text = $(`input-${side}`).value.trim();
  if (!busy() && text && prepare()) await send(side, text);
});
$('stop').addEventListener('click', () => { rewriteController?.abort(); sides.forEach(side => lanes[side].controller?.abort()); });
$('reset').addEventListener('click', () => {
  active = null; experimentId = crypto.randomUUID();
  for (const side of sides) { Object.assign(lanes[side], { history: [], records: [], error: '', pending: '', lastRequest: null }); $(`input-${side}`).value = ''; render(side); }
  $('shared-input').value = ''; $('setup-error').textContent = ''; $('settings').open = true; update();
});
$('mode').addEventListener('change', () => { $('completion-settings').hidden = $('mode').value !== 'completion'; });
$('rewrite').addEventListener('click', async () => {
  if (busy() || active) return;
  $('setup-error').textContent = '';
  try {
    const setup = readSetup();
    if (!setup.instruction.trim()) throw new Error('请先填写 System 指令');
    const messages = [{ role: 'user', content: `请将下面的系统提示词改写成助手回答用户「介绍一下你自己」时的第一人称自述，说明自身身份、能力和行为约束。逐条保留所有要求、限制、格式和细节，只改变人称及必要语法。仅输出自述正文，不加解释。\n\n<instruction>\n${setup.instruction}\n</instruction>` }];
    buildWire(setup.config, messages);
    rewriting = true; rewriteController = new AbortController(); update();
    const result = await generate(setup.config, messages, rewriteController.signal);
    if (result.finishReason === 'length') throw new Error('改写达到输出上限，请提高 Max tokens 后重试');
    $('declaration').value = result.text;
  } catch (error) { $('setup-error').textContent = error.name === 'AbortError' ? '已停止改写' : error.message; }
  finally { rewriting = false; rewriteController = null; update(); }
});
for (const button of document.querySelectorAll('.inspect')) button.addEventListener('click', () => {
  try {
    const side = button.dataset.side;
    const setup = active || snapshot();
    const input = $(`input-${side}`).value.trim() || $('shared-input').value.trim();
    const wire = lanes[side].lastRequest || buildWire(setup.config, messagesFor(side, setup.instruction, setup.declaration, [...lanes[side].history, ...(input ? [{ role: 'user', content: input }] : [])]));
    $('request-title').textContent = `${side === 'system' ? 'A' : 'B'} / ${lanes[side].lastRequest ? '最近一次请求' : '请求预览'}`;
    $('request-hint').textContent = '展示最近一次请求；尚未发送时展示当前输入构成的预览。Authorization 不包含在记录中。';
    $('request-content').textContent = JSON.stringify(wire, null, 2); $('request-dialog').showModal();
  } catch (error) { $('setup-error').textContent = error.message; $('settings').open = true; }
});
for (const button of document.querySelectorAll('.history')) button.addEventListener('click', () => {
  const side = button.dataset.side;
  const lane = lanes[side];
  const instruction = active?.instruction ?? $('instruction').value;
  const declaration = active?.declaration ?? $('declaration').value;
  const history = [...lane.history, ...(lane.pending ? [{ role: 'user', content: lane.pending }] : [])];
  const messages = messagesFor(side, instruction, declaration, history);
  $('request-title').textContent = `${side === 'system' ? 'A' : 'B'} / 当前上下文`;
  $('request-hint').textContent = '包含初始指令与已完成对话；生成中包含当前提问。这里展示客户端维护的完整消息上下文。';
  $('request-content').textContent = JSON.stringify(messages, null, 2);
  $('request-dialog').showModal();
});
$('close-dialog').addEventListener('click', () => $('request-dialog').close());
$('export').addEventListener('click', () => {
  try {
    const setup = active || snapshot();
    const { apiKey, ...config } = setup.config;
    const data = { version: 1, experimentId, exportedAt: new Date().toISOString(), config, instruction: setup.instruction, declaration: setup.declaration, lanes: Object.fromEntries(sides.map(side => [side, { history: lanes[side].history, records: lanes[side].records }])) };
    const url = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }));
    const link = document.createElement('a'); link.href = url; link.download = `prompt-lab-${experimentId}.json`; link.click(); setTimeout(() => URL.revokeObjectURL(url), 1000);
  } catch (error) { $('setup-error').textContent = error.message; $('settings').open = true; }
});
for (const textarea of [$('shared-input'), ...sides.map(s => $(`input-${s}`))]) textarea.addEventListener('keydown', event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) { event.preventDefault(); textarea.form.requestSubmit(); }
});
sides.forEach(render); update();
