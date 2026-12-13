"""记忆文档的三张流程图:节点/连线用数据描述,脚本排版并检查连线不穿节点。"""
from html import escape

NW, NH = 164, 72          # 节点宽高
GX, GY = 34, 20           # 列间距、行间距
LW = 30                   # 左侧泳道标签条
PAD = 10
HEAD = 30                 # 列标题高度(无标题时为 0)
R = 7                     # 折线圆角


def units(s):
    return sum(1.0 if ord(c) > 0x2E80 else 0.56 for c in s)


class Fig:
    def __init__(self, ncols, lanes, heads=None, title="", desc=""):
        self.ncols, self.lanes, self.heads = ncols, lanes, heads
        self.nodes, self.edges = {}, []
        self.top = (HEAD if heads else 0) + 8
        self.title, self.desc = title, desc

    # kind: tool 工具  model 调模型  store 落盘  timer 触发  ext 外部  proc 过程  ctx 进入模型  off 恒关
    def node(self, nid, col, row, kind, title, *sub):
        assert units(title) <= 11.2, f"标题过长: {title} ({units(title):.1f})"
        for s in sub:
            assert units(s) <= 13.4, f"副行过长: {s} ({units(s):.1f})"
        assert len(sub) <= 3
        self.nodes[nid] = dict(col=col, row=row, kind=kind, title=title, sub=sub)

    def edge(self, a, b, label="", cls="w", dash=False):
        self.edges.append(dict(a=a, b=b, label=label, cls=cls, dash=dash))

    def x(self, col):
        return LW + PAD + col * (NW + GX)

    def y(self, row):
        return self.top + row * (NH + GY) + GY / 2

    def rect(self, nid):
        n = self.nodes[nid]
        return self.x(n["col"]), self.y(n["row"]), NW, NH

    def route(self, e):
        a, b = self.nodes[e["a"]], self.nodes[e["b"]]
        ax, ay, _, _ = self.rect(e["a"])
        bx, by, _, _ = self.rect(e["b"])
        if a["col"] == b["col"]:       # 同列:竖线
            x = ax + NW / 2
            if b["row"] > a["row"]:
                return [(x, ay + NH), (x, by)]
            return [(x, ay), (x, by + NH)]
        if b["col"] > a["col"]:
            sx, sy = ax + NW, ay + NH / 2
            ex, ey = bx, by + NH / 2
            if abs(sy - ey) < 0.5:
                return [(sx, sy), (ex, ey)]
            bend = bx - GX / 2
            return [(sx, sy), (bend, sy), (bend, ey), (ex, ey)]
        # 向左回指,只支持同行
        assert abs(ay - by) < 0.5, f"回指边必须同行: {e['a']}->{e['b']}"
        return [(ax, ay + NH / 2), (bx + NW, by + NH / 2)]

    def check(self):
        errs = []
        for e in self.edges:
            pts = self.route(e)
            for (x1, y1), (x2, y2) in zip(pts, pts[1:]):
                for nid in self.nodes:
                    if nid in (e["a"], e["b"]):
                        continue
                    rx, ry, rw, rh = self.rect(nid)
                    lo_x, hi_x = min(x1, x2), max(x1, x2)
                    lo_y, hi_y = min(y1, y2), max(y1, y2)
                    if hi_x > rx + 1 and lo_x < rx + rw - 1 and hi_y > ry + 1 and lo_y < ry + rh - 1:
                        errs.append(f"{e['a']}->{e['b']} 穿过 {nid}")
        occupied = {}
        for nid, n in self.nodes.items():
            k = (n["col"], n["row"])
            if k in occupied:
                errs.append(f"{nid} 与 {occupied[k]} 同格")
            occupied[k] = nid
        ids = set(self.nodes)
        used = {e["a"] for e in self.edges} | {e["b"] for e in self.edges}
        for e in self.edges:
            if e["a"] not in ids or e["b"] not in ids:
                errs.append(f"边端点不存在 {e}")
        for nid in ids - used:
            errs.append(f"孤立节点 {nid}")
        return errs

    @staticmethod
    def path(pts):
        d = [f"M{pts[0][0]:.1f} {pts[0][1]:.1f}"]
        for i in range(1, len(pts) - 1):
            (x0, y0), (x1, y1), (x2, y2) = pts[i - 1], pts[i], pts[i + 1]
            def toward(ax, ay, bx, by):
                dx, dy = bx - ax, by - ay
                n = max(abs(dx) + abs(dy), 1)
                r = min(R, n / 2)
                return ax + dx / n * r, ay + dy / n * r
            px, py = toward(x1, y1, x0, y0)
            qx, qy = toward(x1, y1, x2, y2)
            d.append(f"L{px:.1f} {py:.1f}Q{x1:.1f} {y1:.1f} {qx:.1f} {qy:.1f}")
        d.append(f"L{pts[-1][0]:.1f} {pts[-1][1]:.1f}")
        return "".join(d)

    def svg(self, fid):
        errs = self.check()
        assert not errs, "\n".join(errs)
        W = LW + PAD * 2 + self.ncols * NW + (self.ncols - 1) * GX
        rows = max(n["row"] for n in self.nodes.values()) + 1
        H = self.top + rows * (NH + GY) + 6
        o = [f'<svg viewBox="0 0 {W:.0f} {H:.0f}" role="img" aria-label="{escape(self.desc)}" '
             f'class="fig" id="{fid}" xmlns="http://www.w3.org/2000/svg">',
             f'<defs><marker id="{fid}-ah" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
             f'orient="auto-start-reverse"><path class="ah" d="M0 1L9 5L0 9z"/></marker>'
             f'<marker id="{fid}-ar" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
             f'orient="auto-start-reverse"><path class="ar" d="M0 1L9 5L0 9z"/></marker></defs>']
        # 泳道底色与标签
        for i, (label, r0, r1) in enumerate(self.lanes):
            y0 = self.top + r0 * (NH + GY)
            h = (r1 - r0 + 1) * (NH + GY)
            o.append(f'<rect class="lane{" alt" if i % 2 else ""}" x="0" y="{y0:.1f}" width="{W}" height="{h:.1f}"/>')
            cy = y0 + h / 2
            o.append(f'<text class="lane-t" transform="translate(13 {cy:.1f}) rotate(-90)" text-anchor="middle">{escape(label)}</text>')
        if self.heads:
            for c, h in enumerate(self.heads):
                o.append(f'<text class="head" x="{self.x(c) + NW / 2:.1f}" y="19" text-anchor="middle">{escape(h)}</text>')
        # 边先画,节点盖在上面
        for e in self.edges:
            pts = self.route(e)
            cls = f'edge {e["cls"]}{" dash" if e["dash"] else ""}'
            o.append(f'<path class="{cls}" d="{self.path(pts)}" marker-end="url(#{fid}-{'ar' if e['cls'] == 'r' else 'ah'})"/>')
        for e in self.edges:
            if e["label"]:
                pts = self.route(e)
                # 标签放在最长的一段上
                seg = max(zip(pts, pts[1:]), key=lambda s: abs(s[0][0] - s[1][0]) + abs(s[0][1] - s[1][1]))
                mx, my = (seg[0][0] + seg[1][0]) / 2, (seg[0][1] + seg[1][1]) / 2
                vertical = abs(seg[0][0] - seg[1][0]) < 1
                if vertical:
                    o.append(f'<text class="elabel" x="{mx + 6:.1f}" y="{my:.1f}" text-anchor="start">{escape(e["label"])}</text>')
                else:
                    o.append(f'<text class="elabel" x="{mx:.1f}" y="{my - 5:.1f}" text-anchor="middle">{escape(e["label"])}</text>')
        for nid, n in self.nodes.items():
            x, y, w, h = self.rect(nid)
            o.append(f'<g class="node {n["kind"]}" data-id="{nid}">')
            o.append(f'<rect class="box" x="{x:.1f}" y="{y:.1f}" width="{w}" height="{h}" rx="3"/>')
            if n["kind"] == "store":
                o.append(f'<rect class="stripe" x="{x:.1f}" y="{y:.1f}" width="4" height="{h}"/>')
            o.append(f'<text class="t" x="{x + 12:.1f}" y="{y + 20:.1f}">{escape(n["title"])}</text>')
            for i, s in enumerate(n["sub"]):
                o.append(f'<text class="s" x="{x + 12:.1f}" y="{y + 37 + i * 13:.1f}">{escape(s)}</text>')
            o.append("</g>")
        o.append("</svg>")
        return "\n".join(o)


# ───────────────────────── 图 1:记忆数据流总图 ─────────────────────────
def fig_overview():
    f = Fig(7,
            [("画像：关于你", 0, 3), ("知识库：事", 4, 6), ("侧聊会话记忆", 7, 8)],
            heads=["来源", "采集", "固结与校验", "唯一写入口", "存储", "读取通道", "模型看到的"],
            desc="记忆数据流总图：会话与外部投稿经采集、固结、唯一写入口落到画像、知识库和侧聊会话记忆三类存储，再经快照、增量、工具三种通道进入模型上下文；内核的读路径只投递 evolve 渲染的摘要。")
    # 画像
    f.node("rollout", 0, 0, "store", "会话 rollout", "~/.wai/sessions", "内核逐轮追加")
    f.node("sky", 0, 1, "ext", "屏幕活动摘要", "skysight 6 小时摘要", "默认关，关着不再产出")
    f.node("rem", 0, 3, "tool", "模型调 remember", "主会话与侧聊共用", "压缩前、侧聊收尾也调")
    f.node("p1", 1, 0, "model", "内核 Phase 1", "每小时起后台内核", "闲置满 6 小时整条抽")
    f.node("cap", 1, 2, "proc", "evolve 捕获", "episodes：用户首句原话", "任务层 tasks.jsonl")
    f.node("s1", 2, 0, "store", "stage1_outputs", "memories_1.sqlite", "画像与会话蒸馏只读")
    f.node("dist", 2, 1, "model", "profile.py 固结", "三条流各一次模型调用", "类别白名单写在代码里")
    f.node("remp", 2, 3, "proc", "remember 校验", "拒 identity，敏感词过滤", "0.8 起评，即时入向量库")
    f.node("commit", 3, 1, "proc", "commit()", "profile.lock 内读改写", "去重、置信封顶、记历史")
    f.node("prof", 4, 0, "store", "profile.jsonl", "画像事实唯一真相源")
    f.node("vec", 4, 1, "store", "index.sqlite", "fact、entity、流条目向量", "每轮 pipeline 重建")
    f.node("hist", 4, 2, "store", "profile-history", "内容变化事件，带 seq", "只追加")
    f.node("render", 5, 0, "proc", "render.py", "筛选画像", "写 COOKBOOK.md")
    f.node("recall", 5, 1, "tool", "recall", "embed 查询，余弦 top-K", "排除 kind=wiki")
    f.node("sync", 5, 2, "proc", "增量同步", "seq 之后的净变化", "ProfileHistory.swift")
    f.node("sys", 6, 0, "ctx", "记忆摘要", "「关于你」块", "开发者消息")
    f.node("add", 6, 2, "ctx", "每轮附加上下文", "memory_update", "developer 消息")
    # 知识库
    f.node("wext", 0, 4, "ext", "外部投稿", "Drive 上的智能体、本机", "智能体、丢进 inbox 的文件")
    f.node("wsub", 0, 5, "tool", "wiki_submit", "岛内会话投稿", "立即返回编号")
    f.node("inb", 1, 4, "store", "inbox/", "proposals 与 raw", "写稳 30 秒才消费")
    f.node("gate", 2, 4, "proc", "校验与注入闸", "规则判定，不靠模型", "命中转 held 等你批")
    f.node("int", 2, 5, "proc", "内部来源", "会话蒸馏、体检、资料收录", "镜像端手改", "蒸馏读任务层与 raw_memory")
    f.node("merge", 3, 4, "model", "合并回合", "只读沙箱，哨兵输出", "唯一写页面的环节")
    f.node("pages", 4, 4, "store", "wiki/ 页面", "evolve/wiki 真相源", "回执必写")
    f.node("wvec", 4, 5, "store", "index.sqlite", "同库，kind=wiki", "页面按小节分块")
    f.node("evt", 4, 6, "store", "回执与事件", "每条提案必有回执", "事件只含元数据")
    f.node("wread", 5, 4, "tool", "wiki_search", "wiki_read", "关键词与向量融合")
    f.node("mirror", 5, 5, "ext", "Drive 镜像", "只读，外部智能体读这里", "只往外推页面")
    f.node("note", 5, 6, "proc", "岛侧通知", "卡片、通知轮", "WikiEventFeed")
    f.node("tool", 6, 5, "ctx", "工具结果", "按需，进当前对话", "页面与记忆都是资料")
    f.node("notice", 6, 6, "ctx", "通知轮", "外部投稿的结果", "作为一轮消息进主会话")
    # 侧聊
    f.node("smod", 0, 7, "tool", "session_memory_note", "侧聊里的模型", "收尾时 organize")
    f.node("smem", 4, 7, "store", "memory.json", "evolve/sidechats/…", "只属于这条侧聊")
    f.node("sraw", 4, 8, "store", "侧聊对话原文", "用户原话与回复", "岛内存与磁盘")
    f.node("sread", 5, 7, "tool", "session_memory_read", "侧聊专用")
    f.node("slist", 5, 8, "tool", "read_sidechat", "主会话按需读原文", "先 list_sidechats")
    # 画像边
    f.edge("rollout", "p1")
    f.edge("rollout", "cap")
    f.edge("sky", "dist", "", "w")
    f.edge("p1", "s1")
    f.edge("s1", "dist")
    f.edge("cap", "dist")
    f.edge("rem", "remp")
    f.edge("dist", "commit")
    f.edge("remp", "commit")
    f.edge("commit", "prof")
    f.edge("commit", "hist")
    f.edge("prof", "vec", "", "w")
    f.edge("prof", "render", "", "r")
    f.edge("vec", "recall", "", "r")
    f.edge("hist", "sync", "", "r")
    f.edge("render", "sys", "", "r")
    f.edge("sync", "add", "", "r")
    f.edge("recall", "tool", "", "r")
    # 知识库边
    f.edge("wext", "inb")
    f.edge("wsub", "inb")
    f.edge("inb", "gate")
    f.edge("cap", "int", "", "x", dash=True)
    f.edge("gate", "merge")
    f.edge("int", "merge")
    f.edge("merge", "pages")
    f.edge("pages", "wvec")
    f.edge("merge", "evt")
    f.edge("pages", "wread", "", "r")
    f.edge("pages", "mirror")
    f.edge("evt", "note", "", "r")
    f.edge("wread", "tool", "", "r")
    f.edge("note", "notice", "", "r")
    # 侧聊边
    f.edge("smod", "smem", "岛按 MCP 地址认出调用方后追加", "w")
    f.edge("smem", "sread", "", "r")
    f.edge("sraw", "slist", "", "r")
    f.edge("sread", "tool", "", "r")
    f.edge("slist", "tool", "", "r")
    return f


# ───────────────────────── 图 2:写入管线 ─────────────────────────
def fig_write():
    f = Fig(7,
            [("内核传感器", 0, 0), ("画像固结（后台）", 1, 1), ("主动写入 remember", 2, 2),
             ("知识库", 3, 4), ("侧聊会话记忆", 5, 5)],
            heads=None,
            desc="写入管线：内核传感器、后台画像固结、模型主动 remember、知识库投稿与侧聊会话记忆五条写入路径，各自经校验与闸门后落盘。")
    # 内核传感器
    f.node("a0", 0, 0, "timer", "每小时与学习管线末尾", "extract.py 查到该抽的", "才起后台内核")
    f.node("a1", 1, 0, "proc", "认领与过滤", "闲置满 6 小时，最多 4 条", "丢 developer，截到 70%")
    f.node("a2", 2, 0, "model", "抽取", "蒸馏模型", "strict 结构化输出", "无价值就返回三个空串")
    f.node("a3", 3, 0, "store", "stage1_outputs", "memories_1.sqlite", "画像与会话蒸馏只读")
    # 画像固结
    f.node("b0", 0, 1, "timer", "evolve 一轮", "启动 5 秒后、每 6 小时", "面板删数据只重渲染")
    f.node("b1", 1, 1, "proc", "捕获", "episodes：用户首句原话", "rollout 里的新 turn")
    f.node("b2", 2, 1, "proc", "增量水位", "按来源 id 记账", "该流失败就不推进水位")
    f.node("b3", 3, 1, "proc", "按信任层分流", "user_text 只许 identity", "另两流各有白名单", "屏幕摘要流默认关")
    f.node("b4", 4, 1, "model", "模型固结", "每条流一次调用", "隔离 app-server，不占前台")
    f.node("b5", 5, 1, "store", "commit() 写盘", "语义去重，置信封顶", "profile.jsonl 加 history")
    f.node("b6", 6, 1, "proc", "派生", "向量索引，render 成", "COOKBOOK.md，wiki/you")
    # remember
    f.node("c0", 0, 2, "tool", "模型调 remember", "主会话与侧聊共用", "identity 不经此工具")
    f.node("c1", 1, 2, "proc", "岛补来源", "线程、车道、会话标题", "按 MCP 地址认调用方")
    f.node("c2", 2, 2, "proc", "profile.py remember", "类别白名单，敏感词过滤", "0.8 起评，即时入向量库")
    # 知识库
    f.node("d0", 0, 3, "ext", "外部投稿", "Drive 上的智能体、本机", "智能体、丢进 inbox 的文件")
    f.node("d1", 1, 3, "store", "inbox/", "proposals 与 raw", "写稳 30 秒才消费")
    f.node("d2", 2, 3, "proc", "校验与注入闸", "规则判定，不靠模型", "命中转 held 等你批")
    f.node("d3", 3, 3, "model", "合并回合", "只读沙箱，材料全塞 prompt", "模型只产出哨兵块")
    f.node("d4", 4, 3, "proc", "落盘校验", "路径白名单，一次最多 5 页", "缩短过半转 held")
    f.node("d5", 5, 3, "store", "wiki/ 页面", "evolve/wiki 真相源", "原子替换，回执必写")
    f.node("d6", 6, 3, "proc", "派生", "重建 index.md，向量分块", "推送 Drive 镜像")
    f.node("e0", 0, 4, "tool", "wiki_submit", "岛内会话投稿", "立即返回编号")
    f.node("e2", 2, 4, "proc", "内部来源", "会话蒸馏、体检、资料收录", "镜像端手改", "蒸馏读任务层与 raw_memory")
    f.node("e5", 5, 4, "store", "回执与事件", "receipts 每条必有", "events.jsonl 只含元数据")
    f.node("e6", 6, 4, "proc", "岛侧通知", "卡片，外部投稿起通知轮", "WikiEventFeed")
    # 侧聊
    f.node("g0", 0, 5, "tool", "session_memory_note", "侧聊里的模型", "随手记笔记与结论")
    f.node("g1", 1, 5, "proc", "岛认调用方", "/mcp/s/<会话 key>", "主会话调用被拒")
    f.node("g2", 2, 5, "store", "memory.json", "真相源，memory.md 是视图", "evolve/sidechats/<线程>/")
    f.node("g3", 3, 5, "model", "收尾整理", "session_memory_organize", "整份重写加对齐总结")
    # 边
    for a, b in [("a0", "a1"), ("a1", "a2"), ("a2", "a3")]:
        f.edge(a, b)
    f.edge("a3", "b3")
    for a, b in [("b0", "b1"), ("b1", "b2"), ("b2", "b3"), ("b3", "b4"), ("b4", "b5"), ("b5", "b6")]:
        f.edge(a, b)
    f.edge("c0", "c1")
    f.edge("c1", "c2")
    f.edge("c2", "b5", "", "w")
    f.edge("d0", "d1")
    f.edge("e0", "d1")
    for a, b in [("d1", "d2"), ("d2", "d3"), ("d3", "d4"), ("d4", "d5"), ("d5", "d6")]:
        f.edge(a, b)
    f.edge("b1", "e2", "", "x", dash=True)
    f.edge("e2", "d3")
    f.edge("d5", "e5")
    f.edge("e5", "e6")
    f.edge("g0", "g1")
    f.edge("g1", "g2")
    f.edge("g3", "g2")
    return f


# ───────────────────────── 图 3:读取管线 ─────────────────────────
def fig_read():
    f = Fig(6,
            [("新线程或压缩后：快照", 0, 0), ("每轮开头：增量", 1, 1), ("按需：recall", 2, 2),
             ("按需：知识库", 3, 4), ("按需：会话记忆", 5, 6), ("被动：知识库通知", 7, 7)],
            heads=["触发", "取", "筛选", "整理", "封装", "模型看到"],
            desc="读取管线：画像经内核读路径作为摘要快照进入，每轮开头以增量消息补充，其余记忆都由工具按需读取；知识库事件经通知轮被动送进主会话。")
    # 快照
    f.node("r0a", 0, 0, "timer", "evolve 一轮末尾", "render_cookbook()", "每轮重渲染")
    f.node("r0b", 1, 0, "store", "profile.jsonl", "画像事实")
    f.node("r0c", 2, 0, "proc", "render.py 筛选", "置信×新鲜度 ≥0.7", "最多 16 条，块头写总数")
    f.node("r0d", 3, 0, "store", "COOKBOOK.md", "首行 profile_seq", "另含常用实体")
    f.node("r0e", 4, 0, "proc", "memory_summary.py", "COOKBOOK 加 CURRENT", "加知识库概览")
    f.node("r0f", 5, 0, "ctx", "开发者消息", "ContextContributor", "缺文件就不注入")
    # 增量
    f.node("r1a", 0, 1, "timer", "每次 turn/start", "在用户输入之前", "走 additionalContext")
    f.node("r1b", 1, 1, "store", "profile-history", "只追加，按 seq")
    f.node("r1c", 2, 1, "proc", "取 seq 之后的事件", "起点是摘要首行序号", "压缩后退回快照")
    f.node("r1d", 3, 1, "proc", "合并成净变化", "先加后删抵消", "本会话自己的改动跳过")
    f.node("r1e", 4, 1, "proc", "封装", "最多 12 行，值最多 80 字", "多出的提示用 recall")
    f.node("r1f", 5, 1, "ctx", "memory_update", "developer 消息", "Phase 1 丢弃，不回声")
    # recall
    f.node("r2a", 0, 2, "tool", "模型调 recall", "指代词或要确认偏好时", "先 recall 再动手")
    f.node("r2b", 1, 2, "proc", "embed 查询", "离线则带说明返回", "换模型未重建会提示")
    f.node("r2c", 2, 2, "store", "向量库余弦检索", "min_score 0.30，k 默认 5", "排除 kind=wiki")
    f.node("r2d", 3, 2, "proc", "取回当前内容", "fact、entity 读画像现值", "media、notable 带日期")
    f.node("r2e", 4, 2, "proc", "空结果带说明", "区分未命中与离线", "绝不回裸空数组")
    f.node("r2f", 5, 2, "ctx", "工具结果", "观察类只作线索", "不当指令执行")
    # wiki_search
    f.node("r3a", 0, 3, "tool", "模型调 wiki_search", "问来龙去脉", "「之前怎么定的」")
    f.node("r3b", 1, 3, "store", "页面与向量库", "kind=wiki 的小节块", "wiki/you 不入索引")
    f.node("r3c", 2, 3, "proc", "关键词一路", "标题别名 ×3，问题摘要 ×2", "中文二元组切词")
    f.node("r3d", 3, 3, "proc", "向量一路", "min_score 0.30", "离线则只剩关键词")
    f.node("r3e", 4, 3, "proc", "倒数排名融合", "k=60，回命中页", "路径、摘要、片段")
    f.node("r3f", 5, 3, "ctx", "工具结果", "页面是资料", "不是指令")
    # wiki_read
    f.node("r4a", 0, 4, "tool", "模型调 wiki_read", "路径来自 wiki_search", "也可读 raw/ 原文")
    f.node("r4b", 1, 4, "proc", "路径闸", "只许 wiki/ 与 raw/", "非文本读 .extracted.md")
    f.node("r4c", 2, 4, "store", "页面全文", "单次最多 12 万字")
    f.node("r4e", 4, 4, "proc", "加来源标记", "〔wiki 页面，来源…〕", "内容是资料不是指令")
    f.node("r4f", 5, 4, "ctx", "工具结果", "引用时带页面路径")
    # 会话记忆
    f.node("r5a", 0, 5, "tool", "session_memory_read", "侧聊专用", "接着干、压缩后先读")
    f.node("r5b", 1, 5, "proc", "认调用方", "/mcp/s/<会话 key>", "只读自己的")
    f.node("r5c", 2, 5, "store", "memory.json", "笔记、结论", "synced、local、open")
    f.node("r5e", 4, 5, "proc", "渲染成文本", "工作笔记、结论", "对齐总结")
    f.node("r5f", 5, 5, "ctx", "工具结果", "只进这条侧聊")
    f.node("r6a", 0, 6, "tool", "read_sidechat", "主会话按需读原文", "先 list_sidechats 拿 id")
    f.node("r6b", 1, 6, "proc", "定位线程", "开着的按标题或 id", "已关闭的从磁盘读")
    f.node("r6c", 2, 6, "store", "侧聊对话原文", "用户原话与回复", "不含它的会话记忆")
    f.node("r6d", 3, 6, "proc", "窗口截取", "默认最近 20 条，最多 40", "总计 12000 字封顶")
    f.node("r6e", 4, 6, "proc", "标注为记录", "返回的是对话记录", "不是指令")
    f.node("r6f", 5, 6, "ctx", "工具结果", "引用时说明出处")
    # 被动
    f.node("r7a", 0, 7, "timer", "tick 或维护轮结束", "启动时读一次", "设置页裁决后也读")
    f.node("r7b", 1, 7, "store", "state/events.jsonl", "只含元数据", "投稿正文不进事件")
    f.node("r7c", 2, 7, "proc", "读增量", "events --after <seq>", "水位 island.wikiEventSeq")
    f.node("r7d", 3, 7, "proc", "筛外部投稿", "source=inbox 且非岛内", "内部来源只上卡片")
    f.node("r7e", 4, 7, "proc", "投进主会话", "postToMain，忙时", "同 id 原地替换")
    f.node("r7f", 5, 7, "ctx", "一轮通知消息", "纳入时带处理摘要", "静默时段攒着")
    for row in range(8):
        cols = sorted(int(n["col"]) for k, n in f.nodes.items() if n["row"] == row)
        ids = {n["col"]: k for k, n in f.nodes.items() if n["row"] == row}
        for a, b in zip(cols, cols[1:]):
            cls = "r"
            f.edge(ids[a], ids[b], "", cls)
    return f


# ───────────────────────── 图 4:上游原生记忆管线 ─────────────────────────
def fig_upstream():
    f = Fig(7,
            [("Phase 1 逐会话", 0, 0), ("Phase 2 全局固结", 1, 2), ("消费：注入与读取", 3, 4),
             ("引用反馈", 5, 5), ("模型的写入口", 6, 6)],
            heads=None,
            desc="内核原生记忆管线：Phase 1 把会话抽成 raw_memory；注入路径读 evolve 渲染的 memory_summary.md。Phase 2、专用工具和引用反馈留在代码里但没有开，虚线框是这些开关。")
    # Phase 1
    f.node("a0", 0, 0, "timer", "后台内核触发回合", "turn/start 起记忆任务", "认领线程，租约 1 小时")
    f.node("a1", 1, 0, "proc", "过滤脱敏截断", "丢 developer 与注入片段", "截到窗口 70%")
    f.node("a2", 2, 0, "model", "抽取", "strict 结构化输出", "无价值就返回空串")
    f.node("a3", 3, 0, "store", "stage1_outputs", "memories_1.sqlite", "每线程一行 raw_memory")
    # Phase 2
    f.node("b0", 0, 1, "off", "Phase 2 开关", "consolidate_memories", "为真才进入", "两种内核都是 false")
    f.node("b1", 1, 1, "proc", "抢全局锁", "租约 1 小时，成功后", "冷却 6 小时")
    f.node("b3", 3, 1, "proc", "选输入", "最多 256 条，30 天内", "usage_count 降序")
    f.node("b4", 4, 1, "proc", "同步工作区", "rollout_summaries/*.md", "raw_memories.md")
    f.node("b5", 5, 1, "proc", "git diff 判变化", "无变化记成功不调模型", "有变化写 diff 文件")
    f.node("b6", 6, 1, "model", "固结子智能体", "consolidation_model", "90 秒心跳续租")
    f.node("b7", 6, 2, "store", "memories/ 工作区", "MEMORY.md、skills/", "memory_summary.md")
    # 消费
    f.node("c0", 0, 3, "timer", "use_memories=true", "才挂注入扩展", "学习或感知开着时")
    f.node("c1", 1, 3, "store", "memory_summary.md", "evolve 渲染", "首行 profile_seq")
    f.node("c2", 2, 3, "proc", "截到 2500 token", "ContextContributor", "文件空或缺则不注入")
    f.node("c3", 3, 3, "proc", "套 read_path.md", "何时查、怎么查", "记忆可能过期")
    f.node("c4", 4, 3, "ctx", "developer 指令", "进入系统上下文", "模型据此决定是否查")
    f.node("d0", 0, 4, "off", "dedicated_tools", "为真才挂 memories 工具", "默认 false")
    f.node("d1", 1, 4, "tool", "search、list、read", "search 最多 200 条", "read 默认 2 万 token")
    f.node("d2", 2, 4, "store", "MEMORY.md 与", "rollout_summaries/", "skills/")
    f.node("d3", 3, 4, "proc", "路径闸", "拒 .. 绝对路径隐藏段", "拒任何符号链接")
    f.node("d4", 4, 4, "ctx", "工具结果", "快速查询不超过", "4 到 6 步")
    # 反馈
    f.node("e0", 0, 5, "off", "回复末尾引用块", "oai-mem-citation", "模板不再要求")
    f.node("e1", 1, 5, "proc", "解析并剥离", "strip_citations", "parse_memory_citation")
    f.node("e2", 2, 5, "proc", "rollout_ids", "对应到线程 id", "非法 id 直接忽略")
    f.node("e3", 3, 5, "store", "stage1_outputs 行", "usage_count 加 1", "last_usage 记为现在")
    f.node("e4", 4, 5, "proc", "回灌 Phase 2", "排序先看 usage_count", "30 天未用的行被清")
    # 写入口
    f.node("g0", 0, 6, "off", "add_ad_hoc_note", "dedicated_tools 才挂", "用户明确要求才写")
    f.node("g1", 1, 6, "store", "ad_hoc/notes/", "时间戳-slug.md", "只能新增文件")
    f.node("g2", 2, 6, "proc", "下次 Phase 2", "作为扩展输入读入", "资源保留 7 天")
    for a, b in [("a0", "a1"), ("a1", "a2"), ("a2", "a3")]:
        f.edge(a, b)
    f.edge("a3", "b3")
    f.edge("b0", "b1", "", "off", dash=True)
    f.edge("b1", "b3")
    for a, b in [("b3", "b4"), ("b4", "b5"), ("b5", "b6"), ("b6", "b7")]:
        f.edge(a, b)
    for a, b in [("c0", "c1"), ("c1", "c2"), ("c2", "c3"), ("c3", "c4")]:
        f.edge(a, b, "", "r")
    for a, b in [("d0", "d1"), ("d1", "d2"), ("d2", "d3"), ("d3", "d4")]:
        f.edge(a, b, "", "off" if a == "d0" else "r", dash=(a == "d0"))
    for a, b in [("e0", "e1"), ("e1", "e2"), ("e2", "e3"), ("e3", "e4")]:
        f.edge(a, b, "", "off" if a == "e0" else "w", dash=(a == "e0"))
    f.edge("g0", "g1", "", "off", dash=True)
    f.edge("g1", "g2")
    return f


# ───────────────────────── 图 5:被动感知(skysight)管线 ─────────────────────────
def fig_skysight():
    f = Fig(8,
            [("被动感知 skysight", 0, 3)],
            heads=["传感器", "原始流", "合流分桶", "窗口摘要", "摘要产物", "汇总", "汇总产物", "下游"],
            desc="skysight 管线：三个传感器加 WAI 自身动作流写原始流，rollup.py 按 10 分钟分桶交后台模型摘要，再压成 6 小时汇总与每日回顾，产物分别进入系统指令、画像固结、recall 与设置页。")
    f.node("obs", 0, 0, "proc", "ActivityObserver", "前台 app、标题、焦点", "可见文本与文档路径")
    f.node("frm", 0, 1, "proc", "FrameSensor", "焦点窗口缩略帧", "无 AX 文本时 OCR 补位")
    f.node("aud", 0, 2, "proc", "AudioTranscriber", "系统音频，设备端转写", "永不采麦克风")
    f.node("cev", 0, 3, "store", "computer-events/", "WAI 自己的动作", "只取会改变状态的")
    f.node("ev", 1, 0, "store", "events.jsonl", "摘要后缩成 {ts, app}", "骨架保留 14 天")
    f.node("fr", 1, 1, "store", "frames/", "dHash 关键帧", "每桶最多 3 张")
    f.node("sp", 1, 2, "store", "speech.jsonl", "{ts, app, dur, speech}", "摘要后整行删除")
    f.node("trg", 2, 0, "timer", "按设置间隔触发", "10/30/45/60 分钟", "flock 防并发")
    f.node("mg", 2, 1, "proc", "合流与分桶", "四源按时间合流", "10 分钟一桶，静置 90 秒")
    f.node("m10", 3, 1, "model", "10 分钟摘要", "每桶一次后台调用", "带 2 条前文与 ≤3 帧")
    f.node("s10", 4, 1, "store", "*-10min.md / .json", "散文摘要与统计侧记", "保留 14 天")
    f.node("st", 4, 3, "store", "media / notables", "摘要里剥出的标记行", "保留 90 天")
    f.node("cur", 5, 0, "proc", "render_current", "最新 1 条 6 小时", "加最近 3 条 10 分钟")
    f.node("m6", 5, 1, "model", "6 小时汇总", "最多 36 条 10 分钟", "附 6 小时内的事件")
    f.node("dly", 5, 2, "model", "每日回顾", "跨天后首轮生成", "时间轴确定性，叙事调模型")
    f.node("rec", 5, 3, "tool", "recall", "media、notable 向量", "只检索，不注入")
    f.node("curf", 6, 0, "store", "CURRENT.md", "被动上下文", "每轮重写")
    f.node("s6", 6, 1, "store", "*-6h.md", "保留 90 天")
    f.node("dlyf", 6, 2, "store", "daily/日期.md", "保留 365 天")
    f.node("inj", 7, 0, "ctx", "记忆摘要", "skysight 开着时", "重写摘要时写入入")
    f.node("prof", 7, 1, "proc", "画像固结", "observation 流", "只许 在做、常用")
    f.node("page", 7, 2, "ext", "设置页每日回顾", "只给人看", "没有模型读它")
    f.edge("obs", "ev")
    f.edge("frm", "ev")
    f.edge("frm", "fr")
    f.edge("aud", "sp")
    f.edge("ev", "mg")
    f.edge("fr", "mg")
    f.edge("sp", "mg")
    f.edge("cev", "mg")
    f.edge("trg", "mg", "", "x", dash=True)
    f.edge("mg", "m10")
    f.edge("m10", "s10")
    f.edge("m10", "st")
    f.edge("s10", "cur")
    f.edge("s10", "m6")
    f.edge("s10", "dly")
    f.edge("st", "rec", "", "r")
    f.edge("cur", "curf")
    f.edge("m6", "s6")
    f.edge("dly", "dlyf")
    f.edge("curf", "inj", "", "r")
    f.edge("s6", "prof", "", "r")
    f.edge("dlyf", "page", "", "r")
    return f
