#!/usr/bin/env python3
"""画像唯一写入口与更新历史的回归测试。

不变量:
  - 每次内容变化(新增 / key 或 value 改动 / 删除)在 profile-history.jsonl 追加一行,seq 全局递增;
  - 置信度、确认次数、last_confirmed 的变动不记事件;
  - 事实的 rev 指向自己最后一次事件,事件的 prev_seq 指向同一条的上一次事件;
  - remember 把调用方会话记进 provenance 与事件(thread / lane / title);
  - 新类别 decision / person 能 remember,identity 仍被拒;
  - forget 记一条 delete 事件,不留墓碑(再 remember 同 key 照常写回);
  - 固结在锁外跑完、落盘时重放到最新画像上:期间 remember 写入的条目不会被覆盖掉。

无三方依赖(模型/embedding 全用桩),直接跑:
    python3 app-desktop/tools/evolve/test_profile_history.py
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest


class ProfileHistoryTests(unittest.TestCase):
    def test_profile_history(self):
        # 其他套件可能已缓存生产路径，画像夹具必须在独立解释器中加载。
        subprocess.run([sys.executable, "-B", __file__], check=True)


def run_fixture(root):
    os.environ.update(HOME=root, WAI_HOME=root, WAI_EVOLVE_ROOT=root,
                      WAI_SKYSIGHT_ROOT=root, WAI_STATE_DB=os.path.join(root, "state.sqlite"))
    import profile as pfl
    if any(os.path.dirname(path) != root for path in (pfl.PROFILE, pfl.HISTORY, pfl.LOCK)):
        raise RuntimeError("画像测试目录未隔离")

    pfl.eb.embed = lambda texts, model=None: None     # embedding 离线:不碰网络
    pfl.vx.delete = lambda ids: None
    pfl.vx.upsert = lambda rows: None

    _c = []

    def ok(cond, name):
        _c.append((bool(cond), name))

    def events():
        try:
            with open(pfl.HISTORY, encoding="utf-8") as f:
                return [json.loads(x) for x in f if x.strip()]
        except OSError:
            return []


    # ── remember:新增、改动、来源 ───────────────────────────────────────────────
    fid = pfl.remember("decision", "侧聊归档", "侧聊归档时给主会话一条摘要",
                       thread="01a00000-0000-7000-8000-000000000001", lane="side", title="会话管理")
    ok(fid, "decision 类可以 remember")
    ev = events()
    ok(len(ev) == 1 and ev[0]["op"] == "add" and ev[0]["seq"] == 1, "新增记一条 add,seq 从 1 起")
    ok(ev[0]["thread"].startswith("01a0") and ev[0]["lane"] == "side" and ev[0]["title"] == "会话管理",
       "事件带来源会话、车道与标题")
    fact = next(f for f in pfl.load() if f["id"] == fid)
    ok(fact["rev"] == 1 and "T" in fact["updated_at"], "事实带 rev 与精确到秒的 updated_at")
    ok(fact["provenance"] == ["01a00000-0000-7000-8000-000000000001"], "provenance 记线程 id 而不是字面量")

    pfl.remember("decision", "侧聊归档", "不要侧聊归档功能", thread="main-thread", lane="main")
    ev = events()
    ok(ev[-1]["op"] == "update" and ev[-1]["prev"]["value"] == "侧聊归档时给主会话一条摘要"
       and ev[-1]["prev_seq"] == 1 and ev[-1]["seq"] == 2, "改值记 update,带旧值与 prev_seq")
    pfl.remember("decision", "侧聊归档", "不要侧聊归档功能", thread="main-thread", lane="main")
    ok(len(events()) == 2, "同值再写只刷新确认,不记事件")

    ok(pfl.remember("identity", "角色", "管理员") is None, "identity 仍被 remember 拒绝")
    pid = pfl.remember("person", "小王", "用户的同事,负责后端")
    ok(pid and next(f for f in pfl.load() if f["id"] == pid)["provenance"] == ["remember"],
       "没有调用方时 provenance 仍是 remember")

    # ── history 查询 ───────────────────────────────────────────────────────────
    chain = pfl.history("侧聊归档")
    ok([e["seq"] for e in chain] == [1, 2], "按 key 能查到完整改动链")
    ok(pfl.history(fid) == chain, "按 id 查到同一条链")

    # ── forget:delete 事件、不留墓碑 ───────────────────────────────────────────
    pfl.forget(pid)
    ev = events()
    ok(ev[-1]["op"] == "delete" and ev[-1]["source"] == "panel" and ev[-1]["key"] == "小王",
       "删除记 delete,来源 panel")
    ok(all(f["id"] != pid for f in pfl.load()), "删除后画像里没有这条")
    ok(pfl.remember("person", "小王", "用户的同事,负责后端") == pid, "不留墓碑:同 key 能再写回")

    # ── 固结在锁外跑,落盘重放到最新画像 ──────────────────────────────────────────
    pfl.sn.load_new = lambda seen: [{"key": "01a00000-0000-7000-8000-0000000000aa@1",
                                     "thread_id": "01a00000-0000-7000-8000-0000000000aa",
                                     "raw_memory": "用户常用 Edge"}]
    pfl._gather_skysight = lambda state: ([], [])


    def fake_turn(prompt, app_server_bin):
        # 模拟模型调用期间,另一个会话 remember 了一条
        pfl.remember("tool", "常用编辑器", "VS Code", thread="side-x", lane="side")
        return json.dumps([{"category": "tool", "key": "常用浏览器", "value": "用户常用 Edge", "evidence": [1]}])


    pfl.rf.run_profile_turn = fake_turn
    state = {}
    res = pfl.distill(state, [], "/bin/true")
    keys = {f["key"] for f in pfl.load()}
    ok({"常用编辑器", "常用浏览器"} <= keys, "固结期间 remember 的条目没被覆盖")
    add = [e for e in events() if e["key"] == "常用浏览器"]
    ok(add and add[-1]["source"] == "distill" and add[-1]["lane"] == "background"
       and add[-1]["thread"] == "01a00000-0000-7000-8000-0000000000aa", "固结新增记来源会话")
    seqs = [e["seq"] for e in events()]
    ok(seqs == list(range(1, len(seqs) + 1)), "seq 连续递增")
    ok(pfl.last_seq() == seqs[-1], "last_seq 从文件尾读到最后一个 seq")

    bad = [name for passed, name in _c if not passed]
    for passed, name in _c:
        print(("✅" if passed else "❌"), name)
    print(f"\n{len(_c) - len(bad)}/{len(_c)} 通过")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="evolve-history-") as isolated:
        run_fixture(isolated)
