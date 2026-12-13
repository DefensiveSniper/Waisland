"""wk_git.py — 知识库的版本历史:main 是唯一长期分支,每条投稿走 proposal/<id> 再 squash 回 main。
工作目录永远停在 main(读者直接读它):分支只写对象库,合并与撤回先用 merge-tree 预判,冲突就不动文件。
"""
from __future__ import annotations

import os
import re
import subprocess

import wk_common as c

MAINTAIN = "维护：概览、规则与手改"
# 程序重建的视图与运行账本不进仓库
EXCLUDE = "/state/\n/inbox/\n/config.json\n/wiki/you/\n/wiki/index.md\n/wiki/log.md\n/wiki/.trash/\n.DS_Store\n.tmp-*\n"
_IDENT = {f"GIT_{role}_{key}": val for role in ("AUTHOR", "COMMITTER")
          for key, val in (("NAME", "wai"), ("EMAIL", "wai@localhost"))}


def _run(*args: str, stdin: str | None = None, index: str | None = None) -> subprocess.CompletedProcess:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(_IDENT)
    if index:
        env["GIT_INDEX_FILE"] = index
    return subprocess.run(["git", "-C", c.root(), "-c", "core.quotepath=false", "-c", "core.hooksPath=/dev/null",
                           *args], input=stdin, capture_output=True, text=True, env=env)


def git(*args: str, stdin: str | None = None, index: str | None = None) -> str:
    r = _run(*args, stdin=stdin, index=index)
    if r.returncode:
        raise RuntimeError(f"git {' '.join(args[:2])} 失败：{r.stderr.strip()[:300]}")
    return r.stdout.strip()


def ensure() -> None:
    if os.path.isdir(os.path.join(c.root(), ".git")):
        return
    git("init", "-q", "-b", "main")
    c.write_text(os.path.join(c.root(), ".git", "info", "exclude"), EXCLUDE)
    snapshot("init：接入 git 时的知识库现状")


def snapshot(message: str = MAINTAIN) -> str:
    """把工作目录现状提交到 main;没有改动返回空串。"""
    git("add", "-A")
    tree = git("write-tree")
    head = _run("rev-parse", "-q", "--verify", "HEAD").stdout.strip()
    if head and tree == git("rev-parse", "HEAD^{tree}"):
        return ""
    sha = git("commit-tree", tree, *(["-p", head] if head else []), "-m", message)
    git("update-ref", "HEAD", sha)
    return sha


def branch(pid: str) -> str:
    return "proposal/" + re.sub(r"[^\w-]+", "-", pid).strip("-")


def has_branch(pid: str) -> bool:
    return _run("rev-parse", "-q", "--verify", "refs/heads/" + branch(pid)).returncode == 0


def message(p: dict) -> str:
    """提交说明:投稿名 + 来源;末尾的 Proposal 行是撤回时按 id 找提交的依据。"""
    src = "、".join(str(x) for x in (p.get("agent"), p.get("raw"), p.get("origin")) if x)
    return (f"{p.get('title') or p.get('target')}（{p.get('op')} {p.get('target')}）\n\n"
            f"投稿方与来源：{src}\n\nProposal: {p['id']}\n")


def propose(pid: str, pages: list[tuple[str, str]], files: list[tuple[str, str]], msg: str) -> str:
    """从 main 开 proposal/<id>,写入页面全文与图片(rel, 源文件);不碰工作目录。"""
    snapshot()
    index = os.path.join(c.state_dir(), f".git-index-{os.getpid()}")
    try:
        git("read-tree", "HEAD", index=index)
        blobs = [(rel, git("hash-object", "-w", "--stdin", stdin=text)) for rel, text in pages]
        blobs += [(rel, git("hash-object", "-w", "--", src)) for rel, src in files]
        for rel, blob in blobs:
            git("update-index", "--add", "--cacheinfo", f"100644,{blob},{rel}", index=index)
        tree = git("write-tree", index=index)
    finally:
        if os.path.exists(index):
            os.remove(index)
    sha = git("commit-tree", tree, "-p", "HEAD", "-m", msg)
    git("update-ref", "refs/heads/" + branch(pid), sha)
    return sha


def _merge_tree(theirs: str, base: str | None = None) -> tuple[str, list[str]]:
    r = _run("merge-tree", "--write-tree", "--no-messages", "--name-only",
             *([f"--merge-base={base}"] if base else []), "HEAD", theirs)
    lines = r.stdout.strip().splitlines()
    if r.returncode not in (0, 1) or not lines:
        raise RuntimeError(f"git merge-tree 失败：{r.stderr.strip()[:300]}")
    return lines[0], lines[1:]


def _advance(tree: str, msg: str) -> list[str]:
    pages = git("diff", "--name-only", "HEAD", tree).splitlines()
    git("merge", "-q", "--ff-only", git("commit-tree", tree, "-p", "HEAD", "-m", msg))
    return pages


def merge(pid: str, msg: str) -> dict:
    """squash 合并 proposal/<id> 回 main 并删分支;冲突时原样保留分支,返回冲突页面。"""
    snapshot()
    tree, conflicts = _merge_tree(branch(pid))
    if conflicts:
        return {"ok": False, "conflicts": conflicts}
    pages = _advance(tree, msg)
    git("branch", "-q", "-D", branch(pid))
    return {"ok": True, "pages": pages}


def drop(pid: str) -> None:
    """删掉作废的投稿分支(已经合不进 main 的旧产出)。"""
    if has_branch(pid):
        git("branch", "-q", "-D", branch(pid))


def find(pid: str, key: str = "Proposal") -> str:
    rows = git("log", "main", f"--format=%H%x09%(trailers:key={key},valueonly,separator=%x2C)").splitlines()
    return next((sha for sha, _, val in (r.partition("\t") for r in rows) if val.strip() == pid), "")


def trace(pid: str) -> list[str]:
    """一条投稿在仓库里的位置:留在分支上,或 main 上的提交与撤回它的提交。"""
    if not os.path.isdir(os.path.join(c.root(), ".git")):
        return []
    out = [f"改动留在分支 {branch(pid)}，没有进 main"] if has_branch(pid) else []
    sha, undo = find(pid), find(pid, "Reverts")
    if sha:
        out.append(f"main 上的提交 {sha[:10]}" + (f"，已被提交 {undo[:10]} 撤回" if undo else ""))
    return out


def revert(pid: str) -> dict:
    """撤回一条已合并的投稿(等价 git revert);后来的改动与它冲突时不动任何文件。"""
    snapshot()
    sha = find(pid)
    if not sha:
        return {"ok": False, "message": f"main 上没有投稿 {pid} 的提交"}
    tree, conflicts = _merge_tree(sha + "^", base=sha)
    if conflicts:
        return {"ok": False, "conflicts": conflicts,
                "message": "这些页面在该投稿之后又被改过，撤回会冲突：" + "、".join(conflicts)}
    if tree == git("rev-parse", "HEAD^{tree}"):
        return {"ok": False, "message": f"投稿 {pid} 已经撤回过"}
    subject = git("log", "-1", "--format=%s", sha)
    return {"ok": True, "commit": sha, "pages": _advance(tree, f"撤回：{subject}\n\nReverts: {pid}\n")}
