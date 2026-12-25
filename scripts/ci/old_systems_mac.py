#!/usr/bin/env python3
"""检查 Mac 版：演示数据下的各页截图、首次启动、存、搜索、删除和撤销、固定、设置、删除所有数据、从旧版升级。

    old_systems_mac.py --new <Copymunk.app> --old <Copymunk.app> --tool <mactool> --out <目录>

会往 /Applications 装 App、清掉它的历史和设置、改剪贴板、抢前台，**只能在一次性的机器上跑**，
所以不在 GitHub 的机器上时直接退出。
"""
import argparse
import os
import platform
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from old_systems_common import Crashes, Report, is_blank, only_on_github, sh, shrink, store_has, store_rows, thumb, wait

only_on_github()

ap = argparse.ArgumentParser()
for name in ("new", "old", "tool", "out"):
    ap.add_argument("--" + name, required=True)
a = ap.parse_args()
NEW, OLD, TOOL, OUT = (os.path.abspath(p) for p in (a.new, a.old, a.tool, a.out))
BUNDLE = "dev.vibemage.Copyo"
APP = "/Applications/Copymunk.app"
DATA = os.path.expanduser("~/Library/Application Support/Copyo")
STORE = os.path.join(DATA, "Copyo.store")
V, Z, P, RETURN, ESC, BACKSPACE, RIGHT, DOWN = 9, 6, 35, 36, 53, 51, 124, 125
ALPHA, BETA, GAMMA = "Alpha note for the check", "Beta address for the check", "Gamma order for the check"
report = Report(OUT, f"macOS {platform.mac_ver()[0]}", "Mac")
crashes = Crashes(OUT)
number = 0


# ---- 动作

def tool(*args, timeout=30):
    return sh(TOOL, *args, timeout=timeout)


def pid():
    code, out = sh("pgrep", "-x", "Copymunk")
    return out.split()[0] if code == 0 and out.split() else None


def key(code, *mods):
    tool("key", code, *mods)
    time.sleep(0.8)


def texts():
    return tool("texts", pid() or 0)[1]


def press(name, closes=False):
    """closes：按下去框就关掉的按钮。按钮跟着框一起没了，系统会回一个错误码，其实已经按到，由后面的检查判断"""
    code, out = tool("press", pid() or 0, name)
    print(f"按「{name}」：退出码 {code}，{out.strip()}")
    if code == 1:
        raise AssertionError(f"没有「{name}」这个按钮")
    if code and not closes:
        raise RuntimeError(f"「{name}」找到了，但按不下去：{out.strip()}")
    time.sleep(1.2)


def rows():
    return store_rows(STORE)


def copy_and_wait(text, seconds=30):
    """复制一条，等到库里真有这一条再返回。返回等了几秒，一直没有就是 None"""
    began = time.time()
    code, out = sh("pbcopy", input=text.encode())
    if code or pbpaste() != text:
        raise RuntimeError(f"没能把「{text}」放进剪贴板：{out[-200:]}")
    found = wait(lambda: store_has(STORE, text), seconds, every=0.2)
    took = time.time() - began
    print(f"「{text}」：" + (f"{took:.1f} 秒后入库" if found else f"等了 {took:.0f} 秒，没有入库") + f"；库里 {rows()}", flush=True)
    time.sleep(0.5)
    return took if found else None


def copy_all(*items):
    """一条入库了再复制下一条，一条都不漏才算过。返回每条用了几秒"""
    took = [copy_and_wait(text) for text in items]
    missed = [text for text, seconds in zip(items, took) if seconds is None]
    assert not missed, f"复制了，30 秒都没有入库：{missed}（库里 {rows()}）"
    return "入库各用了 " + "、".join(f"{seconds:.1f}" for seconds in took) + " 秒"


def pbpaste():
    return sh("pbpaste")[1]


def quit_app():
    running = pid()
    if not running:
        return
    tool("quit", running)
    if not wait(lambda: pid() is None, 15):
        sh("pkill", "-9", "-x", "Copymunk")
        time.sleep(1)


def install(app):
    quit_app()
    shutil.rmtree(APP, ignore_errors=True)
    sh("ditto", app, APP, timeout=120, check=True)


def reset():
    quit_app()
    sh("defaults", "delete", BUNDLE)
    shutil.rmtree(DATA, ignore_errors=True)


def launch(*args):
    quit_app()
    sh("open", APP, *(["--args", *args] if args else []), check=True)
    if not wait(pid, 20):
        raise AssertionError("打不开：20 秒内没有进程")
    time.sleep(3)


def panel():
    """面板在不在屏幕上：状态栏那一层、高 332 的窗口"""
    for line in tool("windows", pid() or 0)[1].splitlines():
        parts = line.split()
        if len(parts) == 6 and parts[1] == "25" and int(parts[5]) > 250:
            return True
    return False


def open_panel():
    """用真的全局快捷键 ⇧⌘V 打开"""
    if panel():
        key(ESC)
        wait(lambda: not panel(), 3)
        if panel():
            key(ESC)
    key(V, "cmd", "shift")
    need(panel, "按 ⇧⌘V 之后面板出来")
    time.sleep(0.6)


def need(ok, what, seconds=8):
    if not wait(ok, seconds):
        raise AssertionError("没等到：" + (what() if callable(what) else what))


def shoot(name):
    global number
    number += 1
    png = os.path.join(OUT, "shots", f"{number:02d}-{name}.png")
    code, out = sh("screencapture", "-x", png)
    if code or not os.path.exists(png):
        print("截图失败", out)
        return "", b""
    pixels = thumb(png)
    return "shots/" + shrink(png, 2000), pixels


def step(name, body):
    problem, status = "", "pass"
    try:
        note = body() or ""
    except AssertionError as e:
        problem, status = str(e), "fail"
    except Exception as e:                                       # noqa: BLE001
        problem, status = f"{type(e).__name__}：{e}", "blocked"
    shot, pixels = shoot(name)
    dead = crashes.new()
    if dead:
        problem, status = (problem + "；" if problem else "") + "有崩溃日志：" + "、".join(dead), "fail"
    elif not pid():
        problem, status = (problem + "；" if problem else "") + "App 不在运行了", "fail"
    if not shot or is_blank(pixels):
        # 桌面是纯黑的，但有菜单栏和程序坞，只剩桌面时最多的一种颜色也只占 87%，不会当成空白
        problem = (problem + "；" if problem else "") + ("截图几乎是一种颜色" if shot else "截图没有拍下来")
        status = "blocked" if status == "pass" else status
    if status != "pass":
        with open(os.path.join(OUT, "trees", name + ".txt"), "w") as f:
            f.write(texts() + "\n---- 窗口\n" + tool("windows", pid() or 0)[1])
    report.add(name, status, problem or note, shot)


# ---- 演示数据下的各页

def demo_pages():
    looks = {}
    shows = [("panel", ["-showPanel"]), ("panel-search", ["-showPanel", "-demoSearch", "Q4"]),
             ("panel-preview", ["-showPanel", "-demoPreview"])]
    shows += [(f"settings-{tab}", ["-showSettings", "-settingsTab", str(i)])
              for i, tab in enumerate(("general", "sync", "shortcuts", "history", "about"))]
    for theme in ("-forceLight", "-forceDark"):
        for name, args in shows:
            full = f"demo-{name}-{theme[6:].lower()}"

            def body():
                launch("-demoData", theme, *args)
                need(lambda: len(texts().splitlines()) > 5, "界面上有字")
                now = texts()
                same = [other for other, seen in looks.items() if other.endswith(theme) and seen == now]
                looks[name + theme] = now
                if same:
                    raise RuntimeError(f"和 {same[0]} 的字一模一样，可能没有切到这一页")
            step(full, body)


# ---- 真实的库

def first_launch():
    launch()
    need(lambda: "Welcome to Copymunk" in texts(), "欢迎框")
    shoot("welcome")
    press("Try It Now")
    need(panel, "点了 Try It Now 之后的面板")
    need(lambda: "Nothing here yet" in texts(), "空历史的说明")


def hotkey():
    if panel():
        key(ESC)
        need(lambda: not panel(), "按 Esc 之后面板收起")
    key(V, "cmd", "shift")
    need(panel, "按 ⇧⌘V 之后面板出来")
    key(V, "cmd", "shift")
    need(lambda: not panel(), "再按一次之后面板收起")


def save():
    note = copy_all(ALPHA, BETA, GAMMA)
    need(lambda: rows() == (3, 0), lambda: f"库里有 3 条（现在是 {rows()}）")
    open_panel()
    seen = texts()
    missing = [t for t in (ALPHA, BETA, GAMMA) if t not in seen]
    assert not missing, f"面板上没有 {missing}"
    return note


def search():
    open_panel()
    tool("text", "Beta")
    need(lambda: BETA in texts() and ALPHA not in texts(), "只剩搜到的那张")


def copy_back():
    open_panel()
    key(RIGHT)
    key(RETURN)
    need(lambda: pbpaste() == BETA, lambda: f"剪贴板里是第二张（现在是「{pbpaste()[:40]}」）")
    need(lambda: not panel(), "复制之后面板收起")


def delete():
    open_panel()
    key(BACKSPACE, "cmd")
    need(lambda: rows() == (2, 0), lambda: f"⌘⌫ 之后库里剩 2 条（现在是 {rows()}）")
    need(lambda: GAMMA not in texts(), "面板上那张没了")


def undo():
    assert panel(), "删除之后面板不见了，撤销无从谈起"
    key(Z, "cmd")
    need(lambda: rows() == (3, 0), lambda: f"⌘Z 之后库里又有 3 条（现在是 {rows()}）")
    need(lambda: GAMMA in texts(), "面板上那张回来了")


def pin(board="Checks"):
    open_panel()
    key(P, "cmd")                                                # 弹出 Pinboard 菜单，还没有 Pinboard 时只有「New Pinboard…」
    shoot("pin-menu")
    key(DOWN)
    key(RETURN)
    need(lambda: "New Pinboard Name" in texts(), "给新 Pinboard 起名的输入框")
    tool("text", board)
    time.sleep(0.5)
    shoot("new-pinboard")
    key(RETURN)
    need(lambda: isinstance(rows(), tuple) and rows()[1] == 1, lambda: f"库里有 1 条固定的（现在是 {rows()}）")


def open_settings():
    open_panel()
    press("Settings")
    need(lambda: "Shortcuts" in texts(), "设置窗口")


def settings_tab(tab, looks={}):                                 # noqa: B006 故意在几次调用之间共用
    press(tab)
    now = texts()
    assert now not in looks.values(), f"点了 {tab}，内容没有变"
    looks[tab] = now


def clear_history():
    open_settings()
    press("History")
    press("Clear History…")
    need(lambda: "Clear History?" in texts(), "确认框")
    shoot("clear-confirm")
    press("Clear", closes=True)
    need(lambda: rows() == (1, 1), lambda: f"只剩固定的那 1 条（现在是 {rows()}）")


def delete_everything():
    before = pid()
    open_settings()
    press("History")
    press("Delete All Data…")
    need(lambda: "Delete All Data?" in texts(), "确认框")
    shoot("delete-all-confirm")
    press("Delete All", closes=True)
    need(lambda: pid() not in (None, before), "自己重新打开", 30)
    need(lambda: "Everything on this Mac was deleted." in texts(), "删完之后的说明", 15)
    assert rows() in ((0, 0), "没有库文件"), f"库里还有东西：{rows()}"
    shoot("delete-all-done")
    press("OK")


def works_after_erase():
    note = copy_all("Zeta after deleting everything")
    need(lambda: rows() == (1, 0), lambda: f"删完之后还能接着存（现在是 {rows()}）")
    return note


# ---- 升级

def seed_old():
    """旧版漏记和测试复制得太早要分得开：先等它启动完，再一条一条存。漏了的记下来再复制一次，好让升级能接着查"""
    began = time.time()
    launch()
    # 1.3.1 先建库，再记下剪贴板当时的样子开始盯，在那之前复制的本来就不会记
    need(lambda: isinstance(rows(), tuple), "旧版把库建好", 60)
    print(f"旧版启动到建好库：{time.time() - began:.1f} 秒")
    time.sleep(5)
    took, missed = [], []
    for text in (ALPHA, BETA, GAMMA):
        seconds = copy_and_wait(text)
        if seconds is None:
            missed.append(text)
            seconds = copy_and_wait(text)
        took.append("一直没有" if seconds is None else f"{seconds:.1f} 秒")
    timing = "入库各用了 " + "、".join(took)
    sh("defaults", "write", BUNDLE, "historyLimit", "-int", "300")
    pin("Keep")
    if rows() != (3, 1):
        raise RuntimeError(f"旧版里没有存好：{rows()}；{timing}" + (f"；第一次复制没记下的：{missed}" if missed else ""))
    assert not missed, f"旧版漏记：启动完之后复制，30 秒都没有入库，再复制一次才有：{missed}；{timing}"
    return timing


def upgraded():
    before = rows()
    install(NEW)
    launch()
    assert "Welcome to Copymunk" not in texts(), "升级后又出了欢迎框"
    assert rows() == before, f"库里 (条数, 固定的)：升级前 {before}，升级后 {rows()}"
    if before != (3, 1):
        raise RuntimeError(f"旧版里就没有存好（{before}），条数没丢，但没验证到固定的那条")
    open_panel()
    seen = texts()
    missing = [t for t in (ALPHA, BETA, GAMMA) if t not in seen]
    assert not missing, f"面板上没有 {missing}"
    return f"库里 (条数, 固定的)：{before} → {rows()}"


def limit_kept():
    open_settings()
    press("History")
    need(lambda: "300 items" in texts(), "历史上限还是 300 items")


def save_after_upgrade():
    before = rows()
    if not isinstance(before, tuple):
        raise RuntimeError(f"升级后读不到库：{before}")
    note = copy_all("Epsilon after the upgrade")
    need(lambda: rows() == (before[0] + 1, before[1]), lambda: f"升级后还能接着存（现在是 {rows()}）")
    return note


# ---- 顺序

def guarded(name, body):
    """步骤之外出错（装不上、清不掉）也要记下来，不影响后面一段，最后照样出结果表"""
    try:
        body()
    except Exception as e:                                       # noqa: BLE001
        report.add(name, "blocked", f"{type(e).__name__}：{e}；这一段后面的都没有跑")


def current_version():
    install(NEW)
    reset()
    shoot("desktop")
    demo_pages()
    quit_app()
    reset()
    step("first-launch", first_launch)
    step("hotkey", hotkey)
    step("save", save)
    step("search", search)
    step("copy-back", copy_back)
    step("delete", delete)
    step("undo", undo)
    step("pin", pin)
    step("settings-open", open_settings)
    for name in ("Sync", "Shortcuts", "History", "About", "General"):
        step("settings-" + name.lower(), lambda name=name: settings_tab(name))
    step("clear-history", clear_history)
    step("delete-all-data", delete_everything)
    step("save-after-delete-all", works_after_erase)


def upgrade():
    install(OLD)
    reset()
    sh("defaults", "write", BUNDLE, "hasCompletedOnboarding", "-bool", "YES")
    step("upgrade-seed-old", seed_old)
    step("upgrade-history-kept", upgraded)
    step("upgrade-setting-kept", limit_kept)
    step("upgrade-save-new", save_after_upgrade)


print("辅助功能授权：", tool("trusted")[1].strip(), "；屏幕：", sh("system_profiler", "SPDisplaysDataType", timeout=90)[1][-400:])
if "yes" not in tool("trusted")[1]:
    report.add("准备", "blocked", "小工具没有辅助功能授权，发不了按键、读不了界面")
guarded("现在的版本", current_version)
guarded("升级", upgrade)
guarded("最后退出", quit_app)
time.sleep(5)
late = crashes.new()
if late:
    report.add("最后才写出来的崩溃日志", "fail", "、".join(late))
sys.exit(report.finish())
