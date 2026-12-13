// 自检 docs/Architecture 下用 flowkit 的页面:图布局告警、每页至少一张带步进的流程图、无 .md 链接、无「A · B」拼词。
// 用法:node check.mjs [页面名.html ...]
import fs from "node:fs"; import path from "node:path"; import vm from "node:vm"; import { fileURLToPath } from "node:url";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..", "..");
const want = process.argv.slice(2);
const pages = fs.readdirSync(ROOT).filter(f => f.endsWith(".html") && (!want.length || want.includes(f)));
let bad = 0;
for (const f of pages) {
  const src = fs.readFileSync(path.join(ROOT, f), "utf8");
  if (!src.includes("flowkit:js:begin")) continue;
  const problems = [];
  const fk = src.match(/\/\* flowkit:js:begin[\s\S]*?flowkit:js:end \*\//)[0];
  const gm = src.match(/<script>\s*(var GRAPHS[\s\S]*?)<\/script>/);
  if (!gm) { console.log(`✗ ${f}: 找不到 var GRAPHS 脚本`); bad++; continue; }
  const ctx = { console: { warn() {}, error() {}, log() {} } };
  vm.createContext(ctx);
  vm.runInContext(fk + "\nthis.FlowKit = FlowKit;", ctx);
  const realMount = ctx.FlowKit.mount;
  ctx.FlowKit.mount = () => {};
  try { vm.runInContext(gm[1] + "\nthis.GRAPHS = GRAPHS;", ctx); } catch (e) { console.log(`✗ ${f}: GRAPHS 脚本报错 ${e.message}`); bad++; continue; }
  const G = ctx.GRAPHS;
  const figs = [...src.matchAll(/<figure[^>]*data-graph="([^"]+)"/g)].map(m => m[1]);
  if (!figs.length) problems.push("页面没有任何 figure[data-graph]");
  for (const id of figs) if (!G[id]) problems.push(`figure ${id} 在 GRAPHS 里没有定义`);
  for (const id of Object.keys(G)) if (!figs.includes(id)) problems.push(`GRAPHS.${id} 没有对应 figure`);
  let process = 0;
  for (const [id, spec] of Object.entries(G)) {
    let L;
    try { L = ctx.FlowKit.layout(spec); } catch (e) { problems.push(`${id}: layout 报错 ${e.message}`); continue; }
    for (const w of L.warns) problems.push(`${id}: ${w}`);
    if (spec.type === "seq" || (spec.steps && spec.steps.length)) process++;
    const ids = new Set((spec.nodes || spec.actors).map(n => n.id));
    for (const s of spec.steps || []) for (const n of s.nodes) if (!ids.has(n)) problems.push(`${id}: 步骤引用了不存在的节点 ${n}`);
    for (const n of spec.nodes || spec.actors) if (n.kind !== "user" && !(n.what && n.what.length)) problems.push(`${id}: 节点 ${n.id} 没有 what`);
  }
  if (!process) problems.push("没有任何带步进(steps)的流程图或时序图");
  const body = src.replace(/<style>[\s\S]*?<\/style>/g, "").replace(/<script>[\s\S]*?<\/script>/g, "");
  const mdLinks = [...body.matchAll(/href="([^"#]+\.md)(#[^"]*)?"/g)].map(m => m[1]);
  if (mdLinks.length) problems.push("还链着 .md:" + [...new Set(mdLinks)].join(", "));
  const dots = (src.match(/[^\s>] · [^\s<]/g) || []).length;
  if (dots) problems.push(`有 ${dots} 处「A · B」拼词`);
  if (/<!doctype/i.test(src)) problems.push("页面不要写 doctype(发布时外层包壳)");
  if (problems.length) { bad++; console.log(`✗ ${f}  (${figs.length} 张图)\n  - ` + problems.join("\n  - ")); }
  else console.log(`✓ ${f}  (${figs.length} 张图,${process} 张带步进)`);
}
process.exitCode = bad ? 1 : 0;
