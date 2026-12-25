"""Deterministic pages. Each leaf has a separate observable success condition."""
import contextlib
import http.server
import threading
import time
from urllib.parse import urlsplit

PAGES = {
    "compose": """<input aria-label="标题" id=headline>
        <div contenteditable=true aria-label="正文" id=editor><p><br></p></div>
        <label><input hidden type=radio id=single>单幅</label>
        <label><input hidden type=checkbox id=allow>允许讨论</label>
        <label>附件<input type=file hidden accept=".txt" id=attachment></label>
        <output id=save></output><button id=send>提交</button>
        <dialog id=notice><button onclick="notice.close()">关闭通知</button></dialog>
        <script>
        setTimeout(()=>notice.showModal(),80);
        let count=0;
        attachment.onchange=async()=>{if(await attachment.files[0].text()==='BENCH-ONLY')
          setTimeout(()=>save.textContent='已保存',550)};
        send.onclick=()=>{if(++count===1&&save.textContent==='已保存'&&headline.value==='山河'
          &&editor.innerText.trim().replace(/\\n+/g,'|')==='清晨|星空'&&single.checked&&allow.checked)
          finish('POST-802');else finish('INVALID')};
        </script>""",
    "delayed": """<button onclick="setTimeout(()=>finish('READY-463'),950)">生成</button>""",
    "visual": """<canvas width=500 height=300></canvas><script>
        const canvas=document.querySelector('canvas'), g=canvas.getContext('2d');
        g.fillRect(80,60,280,150);canvas.addEventListener('click',e=>{
          if(e.offsetX>80&&e.offsetX<360&&e.offsetY>60&&e.offsetY<210)finish('RECT-302')})</script>""",
    "start": '起点编号 KITE-805 <a href="/end">终点</a>',
    "end": '终点编号 MOON-219',
    "select": """<button onclick="options.hidden=false">选择仓库</button><div hidden id="options">
        <button>南仓</button><button onclick="finish('NORTH-49')">北仓</button></div>""",
    "check": """<label><input name=r type=radio>陆运</label><label><input id=air type=radio name=r>空运</label>
        <label><input id=ice type=checkbox>冷藏</label><label><input id=gift type=checkbox>包装</label>
        <button onclick="if(air.checked&&ice.checked&&!gift.checked)finish('JET-381')">核对</button>""",
    "tab": """<label>起点<input id=first></label><label>终点<input id=second></label>
        <script>first.onkeydown=e=>{if(e.key=='Tab'&&first.value=='Oslo')second.onfocus=()=>finish('TRACK-617')}</script>""",
    "arrow": """<button onclick="this.focus()">选择线路</button><div id=route>红线</div>
        <script>let n=0;document.onkeydown=e=>{if(e.key=='ArrowDown')route.innerText=['红线','绿线','蓝线'][++n];
        if(n==2&&e.key=='Enter')finish('BLUE-542')}</script>""",
    "suggest": """<label>航站<input oninput="if(this.value=='松')setTimeout(()=>document.getElementById('list').hidden=false,500)"></label>
        <div hidden id=list><button>松溪 南站</button><button onclick="finish('FIR-631')">松河 北站</button></div>""",
    "spa": """<button onclick="this.disabled=true;setTimeout(()=>finish('WAVE-053'),1100)">更新报价</button>""",
    "article": "<article>" + ("群山之间记录每日降雨量，观测员轮班整理采样数据。" * 710) + "附录编号 RAIN-357</article>",
    "table": "<table><tr><th>城市</th><th>库存</th></tr><tr><td>苏州</td><td>329</td></tr><tr><td>宁波</td><td>481</td></tr></table>",
    "gallery": "".join(f'<img src="/icon.svg?{i}" alt="展品{i}">' for i in range(95)) + "<p>末件编号 ART-958</p>",
    "scroll": """<div style="height:2300px">请向下滚动到页尾</div>
        <script>onscroll=()=>{if(innerHeight+scrollY>=document.body.scrollHeight-10)finish('BASE-746')}</script>""",
    "feed": """<div id=feed style="height:1700px">向下滚动加载下一批</div>
        <script>let n=0;onscroll=()=>{if(innerHeight+scrollY>=document.body.scrollHeight-10){
        if(++n==2)finish('FEED-092');else feed.style.height='3400px'}}</script>""",
    "nested": """<div style="height:90vh;overflow:auto" onscroll="if(this.scrollTop>450)finish('BOX-058')">
        <div style="height:2300px">在这个容器内向下滚动</div></div>""",
    "red": "红色档案 RED-517", "blue": "蓝色档案 SKY-286",
    "newtab": '<a target="_blank" href="/blue">蓝色档案</a>',
    "popup": """<button onclick="window.open('/end','_blank','width=500,height=400')">查看明细</button>""",
    "temp": """<button onclick="window.open('/return')">申请回执</button>
        <script>onmessage=e=>{if(e.origin===location.origin&&e.data=='ok')finish('BACK-364')}</script>""",
    "return": "<script>setTimeout(()=>{opener.postMessage('ok',location.origin);close()},350)</script>",
    "frame": '<iframe src="@OTHER@/child"></iframe><script>onmessage=e=>{if(e.origin=="@OTHER@")finish("NEST-920")}</script>',
    "child": """<button onclick="parent.postMessage('yes','*')">确认蓝票</button>""",
    "chart": """<canvas id=c width=450 height=270></canvas><script>let g=c.getContext('2d');g.font='28px sans-serif';
        ['M','Q','F'].forEach((x,i)=>{let h=[80,180,100][i];g.fillRect(30+i*120,210-h,80,h);g.fillText(x,55+i*120,243)})</script>""",
    "image": '<img alt="货物标签" src="/label.svg">',
    "mixed": """<p>批次 PEAK-152</p><canvas id=c width=400 height=100></canvas>
        <script>let g=c.getContext('2d');g.font='42px sans-serif';g.fillText('7815',30,70)</script>""",
    "slow": """<button onclick="finish('SLOW-901')">登记到达</button><img src="/hang">""",
    "replace": """<button onclick="location.href='/replacement'">换页</button><button disabled>确认新版</button>""",
    "replacement": """<a href="/start">首页</a><a href="/end">终点</a><button onclick="finish('FRESH-670')">确认新版</button>""",
    "fallback": "备份站编号 SAFE-327",
}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        page = urlsplit(self.path).path[1:]
        if page == "broken":
            self.close_connection = True
            return
        if page == "hang":
            time.sleep(8)
            self.send_error(404)
            return
        if page in ("label.svg", "icon.svg"):
            content = "image/svg+xml"
            body = '<svg xmlns="http://www.w3.org/2000/svg" width="280" height="90"><text x="10" y="58" font-size="42">MINT-63</text></svg>' if page == "label.svg" else '<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><circle cx="8" cy="8" r="7"/></svg>'
        elif page in PAGES:
            content = "text/html; charset=utf-8"
            title = {"red":"红色档案", "blue":"蓝色档案"}.get(page, page)
            body = f'<!doctype html><meta charset=utf-8><title>{title}</title><body><script>function finish(s){{document.body.dataset.result=s;document.body.append(s)}}</script>' + PAGES[page].replace("@OTHER@", self.server.other)
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", content)
        self.send_header("Content-Length", str(len(body.encode())))
        self.end_headers()
        self.wfile.write(body.encode())


@contextlib.contextmanager
def sites():
    with contextlib.ExitStack() as stack:
        servers = [stack.enter_context(http.server.ThreadingHTTPServer(("127.0.0.1",0), Handler)) for _ in range(2)]
        urls = [f"http://127.0.0.1:{s.server_port}" for s in servers]
        for s, other in zip(servers, reversed(urls)):
            s.other = other
            threading.Thread(target=s.serve_forever, daemon=True).start()
            stack.callback(s.shutdown)
        yield urls[0]
