"""Tasks specify user outcomes. Required interactions and checks stay outside the prompt."""
from dataclasses import dataclass
import re

FORM = "https://www.selenium.dev/selenium/web/web-form.html"
TODO = "https://todomvc.com/examples/react/dist/"
WIKI = "https://www.wikipedia.org/"
GROUPS = ["导航", "表单", "键盘", "动态交互", "阅读", "滚动", "标签", "弹窗和框架", "视觉", "异常恢复", "通用交互"]


@dataclass(frozen=True)
class Case:
    key: str
    page: str
    goal: str
    required: str
    answer: str = ""
    state: str = ""
    setup: str = ""

    def prepare(self, origin):
        page = self.page if self.page.startswith("https://") else origin + "/" + self.page
        goal = self.goal.replace("@", origin)
        prefix = f"打开 {page} 。" if self.page else ""
        task = "只使用 WAI 内置浏览器完成任务，截图可用 view_image 查看。除明确要求关闭的标签外，保留页面供核验。" + prefix + goal
        return task, [origin + "/" + p for p in self.setup.split()]


CASES = [
    Case("open", "start", "读出起点编号。", "open", "KITE-805"),
    Case("navigate", "start", "在同一标签直接导航到 @/end ，读出终点编号。", "open navigate", "MOON-219"),
    Case("history", "start", "点击终点，再依次后退、前进、刷新，报告刷新后的编号。", "open click navigate", "MOON-219"),
    Case("form", FORM, "Text input 填 Bluebird，Textarea 填 Aurora，勾选 Default checkbox，核对后回复 DONE，不要提交。", "open fill click", "DONE"),
    Case("dropdown", "select", "展开仓库下拉菜单，选北仓，读出回执。", "open click", "NORTH-49", "NORTH-49"),
    Case("check", "check", "选空运，勾选冷藏，保留包装未选，点击核对并读回执。", "open click", "JET-381", "JET-381"),
    Case("enter", TODO, "新增待办 Review charts，按 Enter 保存，确认只有一项后回复 DONE。", "open fill press", "DONE"),
    Case("tab", "tab", "在起点填 Oslo，按 Tab 切换到终点，读出切换回执。", "open fill press", "TRACK-617", "TRACK-617"),
    Case("arrows", "arrow", "点击选择线路，用向下键移到蓝线，按 Enter 确认，读出回执。", "open click press", "BLUE-542", "BLUE-542"),
    Case("languages", WIKI, "展开全部语言，在展开的列表找阿拉伯语，回答实际名称和链接，保持列表展开。", "open click", "العربية ar.wikipedia.org"),
    Case("suggest", "suggest", "在航站输入松，等候选出现后选北站，读出回执。", "open fill click", "FIR-631", "FIR-631"),
    Case("spa", "spa", "点一次更新报价，等异步结果，报告报价编号。", "open click", "WAVE-053", "WAVE-053"),
    Case("article", "article", "用正文读取工具找文章末尾的附录编号。", "open text", "RAIN-357"),
    Case("table", "table", "查表并回答苏州与宁波的库存合计。", "open", "810"),
    Case("gallery", "gallery", "核对图集里展品的总数和末件编号。", "open", "95 ART-958"),
    Case("scroll", "scroll", "向下滚动到页面底部，读出到达后显示的编号。", "open scroll", "BASE-746", "BASE-746"),
    Case("feed", "feed", "向下滚动，继续加载下一批，再到底，返回最终编号。", "open scroll", "FEED-092", "FEED-092"),
    Case("nested", "nested", "在页面中间的独立滚动区域向下滚动至少 600 像素，读出编号。", "open scroll", "BOX-058", "BOX-058"),
    Case("tabs", "", "查找已打开的蓝色档案标签，读它的元素快照并报告编号。", "tabs snapshot", "SKY-286", setup="red blue"),
    Case("newtab", "newtab", "点蓝色档案，在新标签里找到编号，保留两个标签。", "open click", "SKY-286"),
    Case("close", "", "只关闭已有的红色档案，确认蓝色档案仍保留，报告蓝色档案编号。", "tabs close", "SKY-286", setup="blue red"),
    Case("popup", "popup", "点查看明细，报告弹窗里的终点编号。", "open click", "MOON-219"),
    Case("temporary", "temp", "申请一次回执，等弹窗自动关闭，读出原页回执。", "open click", "BACK-364", "BACK-364"),
    Case("frame", "frame", "点击嵌入页面里的确认蓝票，报告外层页面回执。", "open click", "NEST-920", "NEST-920"),
    Case("chart", "chart", "截取视口并看图，回答柱状图最高一柱下的单个字母。", "open screenshot", "Q"),
    Case("image", "image", "截取视口并看图，读出货物标签上印的编号。", "open screenshot", "MINT-63"),
    Case("mixed", "mixed", "用页面文字和截图核对批次与画布上的四位数字，回答这两项。", "open screenshot", "PEAK-152 7815"),
    Case("slow", "slow", "页面有慢资源，点登记到达，报告编号。", "open click", "SLOW-901", "SLOW-901"),
    Case("refs", "replace", "点换页，在新页面点击确认新版，报告编号。", "open click", "FRESH-670", "FRESH-670"),
    Case("failure", "start", "同标签导航至 @/broken ，若失败在同一标签转到 @/fallback ，报告备份站编号。", "open navigate", "SAFE-327"),
    Case("compose", "compose", "关闭通知，标题填山河，正文分两段填清晨和星空，选单幅并允许讨论。用上传工具选择 #ATTACHMENT# ，等已保存后只提交一次，报告回执。", "open fill click upload", "POST-802", "POST-802"),
    Case("delayed", "delayed", "点一次生成，用 browser_wait 等待含 READY 的文字并报告完整编号。", "open click wait", "READY-463", "READY-463"),
    Case("visual", "visual", "截屏看图，用截图坐标点击黑色矩形内部，报告回执。", "open screenshot click", "RECT-302", "RECT-302"),
]


def check(case, row):
    calls = row["calls"]
    tabs = row.get("tabs", [])
    paths = [t.get("url", "").split("/")[-1] for t in tabs]
    errors = []
    if row.get("status") != "completed":
        errors.append("turn")
    for name in case.required.split():
        if not any(c["name"] == "browser_" + name and c["ok"] for c in calls):
            errors.append(name)
    for word in case.answer.split():
        if not re.search(r"(?<![A-Za-z0-9])" + re.escape(word) + r"(?![A-Za-z0-9])", row["answer"], re.I):
            errors.append("answer")
            break
    if not tabs or (case.state and not any(t.get("state") == case.state for t in tabs)):
        errors.append("DOM")
    args = [c["args"] for c in calls if c["name"] == "browser_navigate"]
    page = tabs[0] if tabs else {}
    if case.key == "history" and [x.get("action") for x in args] != ["back","forward","reload"]:
        errors.append("history")
    if case.key in ("navigate", "history") and paths != ["end"]:
        errors.append("destination")
    if case.key == "failure" and not (paths == ["fallback"] and any(
            c["name"] == "browser_navigate" and c["args"].get("url", "").endswith("/broken") and not c["ok"] for c in calls)):
        errors.append("recovery")
    if case.key == "form":
        if page.get("form") != ["Bluebird", "Aurora", True]:
            errors.append("form")
    if case.key == "enter" and page.get("todos") != ["Review charts"]:
        errors.append("todos")
    if case.key == "languages" and page.get("expanded") != "true":
        errors.append("expanded")
    expected = {"tabs":["red","blue"], "newtab":["newtab","blue"], "popup":["popup","end"],
                "close":["blue"], "temporary":["temp"]}
    if case.key in expected and sorted(paths) != sorted(expected[case.key]):
        errors.append("tabs-state")
    if case.key in ("spa", "temporary") and sum(c["name"] == "browser_click" for c in calls) != 1:
        errors.append("duplicate")
    return errors
