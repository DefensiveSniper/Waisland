import http from 'node:http';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { buildWire } from './public/experiment.mjs';

const assets = new Map([
  ['/', ['index.html', 'text/html']], ['/app.mjs', ['app.mjs', 'text/javascript']],
  ['/experiment.mjs', ['experiment.mjs', 'text/javascript']], ['/style.css', ['style.css', 'text/css']],
]);
const json = (res, status, data) => { res.writeHead(status, { 'content-type': 'application/json; charset=utf-8' }); res.end(JSON.stringify(data)); };
export function createLabServer() {
  return http.createServer(async (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Content-Security-Policy', "default-src 'self'; style-src 'self'; script-src 'self'; connect-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'");
    let apiKey = '';
    try {
      // 限制本机来源，防止外部网页借本机代理发起请求。
      if (!/^127\.0\.0\.1:\d+$/.test(req.headers.host || '')) return json(res, 403, { error: '请通过 127.0.0.1 访问' });
      if (req.headers.origin && req.headers.origin !== `http://${req.headers.host}`) return json(res, 403, { error: '来源不匹配' });
      if (req.method === 'GET' && assets.has(req.url)) {
        const [file, type] = assets.get(req.url);
        res.writeHead(200, { 'content-type': `${type}; charset=utf-8` });
        return res.end(await readFile(new URL(`./public/${file}`, import.meta.url)));
      }
      if (req.method !== 'POST' || req.url !== '/api/generate') return json(res, 404, { error: '不存在的接口' });
      if (!req.headers['content-type']?.startsWith('application/json')) return json(res, 415, { error: '需要 JSON 请求体' });
      const chunks = [];
      let size = 0;
      for await (const chunk of req) {
        size += chunk.length;
        if (size > 2 * 1024 * 1024) return json(res, 413, { error: '请求超过 2 MB' });
        chunks.push(chunk);
      }
      const { config, messages } = JSON.parse(Buffer.concat(chunks).toString());
      apiKey = typeof config?.apiKey === 'string' ? config.apiKey : '';
      const wire = buildWire(config, messages);
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(new Error('请求超时（120 秒）')), 120_000);
      const disconnect = () => { if (!res.writableEnded) controller.abort(); };
      res.on('close', disconnect);
      const started = performance.now();
      try {
        const upstream = await fetch(wire.url, {
          method: 'POST', redirect: 'error', signal: controller.signal,
          headers: { 'content-type': 'application/json', ...(apiKey ? { authorization: `Bearer ${apiKey}` } : {}) },
          body: JSON.stringify(wire.body),
        });
        const raw = await upstream.text();
        let data;
        try { data = JSON.parse(raw); } catch { throw new Error(`上游返回非 JSON 内容（HTTP ${upstream.status}）`); }
        if (!upstream.ok || data.error) throw new Error(`上游 HTTP ${upstream.status}：${data.error?.message || '请求失败'}`);
        const text = config.mode === 'chat' ? data.choices?.[0]?.message?.content : data.choices?.[0]?.text;
        if (typeof text !== 'string' || !text.trim()) throw new Error('上游没有返回文本，请检查模型、输出上限和接口类型');
        if (!res.destroyed) json(res, 200, { text, usage: data.usage || null, finishReason: data.choices[0].finish_reason, elapsedMs: Math.round(performance.now() - started) });
      } finally { clearTimeout(timeout); res.off('close', disconnect); }
    } catch (error) {
      const message = String(error.message || error).slice(0, 2000);
      if (!res.destroyed) json(res, 400, { error: apiKey ? message.split(apiKey).join('[REDACTED]') : message });
    }
  });
}
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const port = Number(process.env.PROMPT_LAB_PORT || 8787);
  createLabServer().listen(port, '127.0.0.1', () => console.log(`Prompt Lab: http://127.0.0.1:${port}`));
}
