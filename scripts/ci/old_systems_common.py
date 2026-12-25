"""旧系统检查两端共用：限时跑命令、记结果、收崩溃日志、比截图。只用系统自带的东西，不装依赖。"""
import glob
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
from collections import Counter


def only_on_github():
    """不在 GitHub 的一次性机器上就退出。三样都要对上：act 之类在自己电脑上跑 workflow 的工具也会设 GITHUB_ACTIONS，
    自己挂的 runner 也是。真删错了就是用户的历史，宁可多拦"""
    if not (os.environ.get("GITHUB_ACTIONS") == "true"
            and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
            and os.path.expanduser("~") == "/Users/runner"):
        sys.exit("会删 App 的历史、改剪贴板和模拟器，只在 GitHub 的一次性机器上跑")


def sh(*args, timeout=60, check=False, **kw):
    """跑一条命令，返回 (退出码, 输出)。超时算退出码 124，不抛错：一条命令卡住不该让后面的都没结果"""
    try:
        p = subprocess.run([str(a) for a in args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           timeout=timeout, **kw)
        code, out = p.returncode, p.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired as e:
        code, out = 124, (e.stdout or b"").decode("utf-8", "replace") + f"\n[超过 {timeout} 秒没有结束]"
    if check and code:
        raise RuntimeError(f"{' '.join(map(str, args[:4]))} … 退出码 {code}：{out[-600:]}")
    return code, out


class Report:
    """一项一行。status：pass 过了；fail App 没做到；blocked 测试自己没跑成，不能说明 App 好坏"""

    def __init__(self, out, system, device):
        self.out, self.system, self.device, self.rows, self.retried = out, system, device, [], []
        for name in ("shots", "crashes", "logs", "trees", "cmd"):
            os.makedirs(os.path.join(out, name), exist_ok=True)
        self.file = os.path.join(out, "results.jsonl")
        open(self.file, "w").close()

    def add(self, item, status, note="", shot=""):
        row = dict(system=self.system, device=self.device, item=item, status=status, note=note, shot=shot)
        self.rows.append(row)
        with open(self.file, "a") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")
        print(f"[{ {'pass': '过', 'fail': '不过', 'blocked': '没跑成'}[status] }] {item}" + (f"：{note}" if note else ""), flush=True)

    def finish(self):
        """打印结果表，返回退出码。一项结果都没有也不能算过"""
        if not self.rows:
            self.add("全部", "blocked", "一项结果都没有")
        bad = [r for r in self.rows if r["status"] != "pass"]
        lines = [f"### {self.system} · {self.device}：{len(self.rows)} 项，{len(bad)} 项要看", ""]
        if bad:
            lines += ["| 项目 | 结果 | 说明 |", "| --- | --- | --- |"]
            for r in bad:
                note = r["note"].replace("|", "\\|").replace("\n", " ")[:300]
                lines.append(f"| {r['item']} | {'不过' if r['status'] == 'fail' else '没跑成'} | {note} |")
        if self.retried:
            lines += ["", "重跑才过的：", ""] + [f"- {item}：{note[:300]}" for item, note in self.retried]
        text = "\n".join(lines) + "\n"
        print(text)
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
                f.write(text)
        return 1 if bad else 0


class Crashes:
    """崩溃日志。模拟器里的程序崩了，日志也写在宿主机这个目录里"""
    PLACES = [os.path.expanduser("~/Library/Logs/DiagnosticReports"), "/Library/Logs/DiagnosticReports"]

    def __init__(self, out):
        self.out = os.path.join(out, "crashes")
        self.seen = set(self.all())

    def all(self):
        found = []
        for place in self.PLACES:
            for pattern in ("Copymunk*.ips", "Copyo*.ips"):
                found += glob.glob(os.path.join(place, "**", pattern), recursive=True)
        return found

    def new(self):
        """上次问过之后新出现的，拷进产物，返回文件名"""
        fresh = [f for f in self.all() if f not in self.seen]
        self.seen.update(fresh)
        for f in fresh:
            try:
                shutil.copy(f, self.out)
            except OSError as e:
                print("拷不了崩溃日志", f, e)
        return [os.path.basename(f) for f in fresh]


def thumb(png, size=(96, 48)):
    """缩成小图的像素，用来判断是不是空白、是不是同一页。sips 是系统自带的"""
    bmp = png + ".bmp"
    code, _ = sh("sips", "-s", "format", "bmp", "-z", size[0], size[1], png, "--out", bmp)
    if code or not os.path.exists(bmp):
        return b""
    data = open(bmp, "rb").read()
    os.remove(bmp)
    step = int.from_bytes(data[28:30], "little") // 8
    body = data[int.from_bytes(data[10:14], "little"):]
    # 只留三个颜色分量。宽度是 4 的倍数，每行末尾没有补齐的字节
    return bytes(b for i in range(0, len(body) - step + 1, step) for b in body[i:i + 3])


def diff(a, b):
    """两张小图平均差多少（0～255）。尺寸不同算完全不同"""
    if not a or len(a) != len(b):
        return 255.0
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def is_blank(pixels):
    """几乎只有一种颜色（状态栏那点字不算）"""
    if not pixels:
        return True
    dots = Counter(pixels[i:i + 3] for i in range(0, len(pixels), 3))
    return dots.most_common(1)[0][1] / (len(pixels) / 3) > 0.97


def shrink(png, longest=1600):
    """换成 jpg 再传，一台设备几十张，原图太大。返回新文件名"""
    jpg = os.path.splitext(png)[0] + ".jpg"
    code, _ = sh("sips", "-s", "format", "jpeg", "-s", "formatOptions", "80", "-Z", longest, png, "--out", jpg)
    if code == 0 and os.path.exists(jpg):
        os.remove(png)
        return os.path.basename(jpg)
    return os.path.basename(png)


def shrink_all(folder):
    for png in glob.glob(os.path.join(folder, "*.png")):
        shrink(png)


def wait(ok, seconds, every=0.5):
    end = time.time() + seconds
    while time.time() < end:
        value = ok()
        if value:
            return value
        time.sleep(every)
    return None


def store_has(store, text):
    """库里有没有这段文字。库还没建好、正被写着读不了，都先算没有"""
    if not store or not os.path.exists(store):
        return False
    db = sqlite3.connect(store, timeout=10)
    try:
        return db.execute("select count(*) from ZCLIPITEM where ZPLAINTEXT = ?", (text,)).fetchone()[0] > 0
    except sqlite3.Error:
        return False
    finally:
        db.close()


def store_rows(store):
    """库里 (有几条, 几条固定着)。直接读文件，和界面上看到的互相印证。读不了就返回一句话"""
    if not store or not os.path.exists(store):
        return "没有库文件"
    db = sqlite3.connect(store, timeout=10)
    try:
        return db.execute("select count(*), count(ZPINBOARD) from ZCLIPITEM").fetchone()
    except sqlite3.Error as e:
        return f"读不了：{e}"
    finally:
        db.close()
