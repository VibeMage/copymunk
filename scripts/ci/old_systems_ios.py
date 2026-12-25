#!/usr/bin/env python3
"""在一台模拟器上检查 iOS 版：逐页截图、已有的界面测试、关键流程、粘贴授权、从旧版升级。

    old_systems_ios.py --products <Products> --source <源码> --out <目录> --device "iPhone 16 Pro" --os 18.6

由 .github/workflows/old-systems.yml 调用。会建一台模拟器、改它的设置，只该在一次性的机器上跑。
没过不会停下来，全部跑完再用退出码说有没有问题。结果在 <目录>/results.jsonl，每行一项。
"""
import argparse
import copy
import glob
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from old_systems_common import Crashes, Report, diff, is_blank, only_on_github, sh, shrink, shrink_all, store_rows, thumb

BUNDLE = "dev.vibemage.Copyo"
GROUP = "group.dev.vibemage.Copyo"
TESTS = "CopyoIOSUITests"
PORT = 8779
EN = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]

only_on_github()

ap = argparse.ArgumentParser()
for name in ("products", "source", "out", "device", "os"):
    ap.add_argument("--" + name, required=True)
a = ap.parse_args()
PRODUCTS, SOURCE, OUT = (os.path.abspath(p) for p in (a.products, a.source, a.out))
NEW = os.path.join(PRODUCTS, "Debug-iphonesimulator", "Copymunk.app")
OLD = os.path.join(PRODUCTS, "old", "Copymunk.app")
PAD = a.device.startswith("iPad")
report = Report(OUT, f"iOS {a.os}", a.device)
crashes = Crashes(OUT)
udid = None


# ---- 模拟器

def simctl(*args, timeout=90, check=False):
    return sh("xcrun", "simctl", *args, timeout=timeout, check=check)


def create():
    _, listing = simctl("list", "runtimes", "devicetypes", timeout=180)
    open(os.path.join(OUT, "logs", "simulators.txt"), "w").write(listing)
    _, raw = simctl("list", "-j", "runtimes", timeout=180)
    runtimes = [r for r in json.JSONDecoder().raw_decode(raw[raw.index("{"):])[0]["runtimes"]
                if r.get("isAvailable") and r["platform"] == "iOS" and (r["version"] == a.os or r["version"].startswith(a.os + "."))]
    if not runtimes:
        raise RuntimeError(f"这台机器上没有 iOS {a.os} 的模拟器")
    _, out = simctl("create", "old-systems", a.device, runtimes[-1]["identifier"], check=True)
    return re.search(r"[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}", out).group(0)


def boot():
    simctl("boot", udid, timeout=300)
    code, out = simctl("bootstatus", udid, "-b", timeout=900)
    if code:
        raise RuntimeError("模拟器没有开起来：" + out[-400:])


def group_folder():
    _, out = simctl("get_app_container", udid, BUNDLE, "groups")
    for line in out.splitlines():
        if line.startswith(GROUP):
            return line.split(None, 1)[1].strip()
    return None


def fresh(app=NEW):
    """当成第一次安装：删掉再装，设置和历史都没了"""
    simctl("terminate", udid, BUNDLE)
    simctl("uninstall", udid, BUNDLE, timeout=180)
    simctl("install", udid, app, timeout=300, check=True)


def launch(*args):
    """返回进程号，打不开就是 None。模拟器里的进程就是宿主机上的进程，直接看得到"""
    code, out = simctl("launch", "--terminate-running-process", udid, BUNDLE, *args, timeout=180)
    found = re.search(re.escape(BUNDLE) + r": (\d+)", out)
    if code or not found:
        print("launch:", out[-400:])
        return None
    return int(found.group(1))


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def app_log(name):
    """没过的时候留下 App 最近的系统日志"""
    code, out = simctl("spawn", udid, "log", "show", "--last", "3m", "--style", "compact",
                       "--predicate", 'process == "Copymunk"', timeout=120)
    open(os.path.join(OUT, "logs", f"app-{name}.log"), "w").write(out[-400_000:])


# ---- 逐页截图

def settled(name):
    """等画面不动了再拍，最多等十来秒：刚开机的机器第一次画得很慢。返回 (原图, 小图)"""
    png = os.path.join(OUT, "shots", name + ".png")
    last = b""
    for _ in range(8):
        time.sleep(1.5)
        code, out = simctl("io", udid, "screenshot", png, timeout=60)
        if code:
            print("截图失败", out[-200:])
            continue
        now = thumb(png)
        if last and diff(last, now) < 0.15 and not is_blank(now):
            break
        last = now
    return png, last


def page(name, args, compare=None):
    pid = launch(*args, *EN)
    png, pixels = settled(name)
    problems, status = [], "fail"
    if pid is None:
        problems.append("打不开（simctl launch 失败）")
    elif not alive(pid):
        problems.append("打开后进程没了")
    fresh_crashes = crashes.new()
    if fresh_crashes:
        problems.append("有崩溃日志：" + "、".join(fresh_crashes))
    if not problems and is_blank(pixels):
        problems.append("画面几乎是空白的")
    if not problems and compare:
        other, base = compare
        if diff(base, pixels) < 0.3:
            # 参数没生效时会静静地停在历史页，截图看着也正常
            problems.append(f"和「{other}」几乎一样，可能没有打开这一页")
            status = "blocked"
    shot = shrink(png) if os.path.exists(png) else ""
    report.add("页面 " + name, status if problems else "pass", "；".join(problems), f"shots/{shot}")
    if problems:
        app_log(name)
    return pixels


def routes():
    """页面清单从源码里取：写错的取值会静静地落到历史页，抄一份迟早对不上"""
    text = open(os.path.join(SOURCE, "CopyoIOS/App/LaunchOptions.swift")).read()
    body = re.search(r"enum DemoRoute: String[^{]*\{(.*?)\n\s*///[^\n]*标签", text, re.S).group(1)
    found = [m.group(2) or m.group(1) for m in re.finditer(r'^\s*case (\w+)(?: = "([^"]+)")?\s*$', body, re.M)]
    if "history" not in found or len(found) < 20:
        raise RuntimeError(f"从 LaunchOptions.swift 只认出 {found}")
    return found


def pages():
    for theme in ("light", "dark"):
        simctl("ui", udid, "appearance", theme)
        fresh()
        page(f"first-launch-{theme}", [])
    simctl("ui", udid, "appearance", "light")
    # App 里 history-menu 没有对应的动作，就停在历史页，菜单要真的长按才有，由 testCardMenu 去按
    names = [n for n in routes() if n != "history-menu"]
    print(f"{len(names)} 个页面：{names}")
    seen = {}
    for theme in ("light", "dark"):
        base = None
        for name in names:
            compare = ("history", base) if base and name != "history" else None
            if theme == "dark":
                compare = compare or ("浅色", seen[name])
            pixels = page(f"{name}-{theme}", ["-demoData", "-skipOnboarding", "-localOnly",
                                              "-demoScreen", name, "-demoTheme", theme], compare)
            seen.setdefault(name, pixels)
            if name == "history":
                base = pixels
    simctl("terminate", udid, BUNDLE)


# ---- 界面测试

def xctestrun(label, app=NEW):
    """照编出来的那份改一份：指定要测的 App，把环境变量写进去，不录屏"""
    source = [f for f in glob.glob(os.path.join(PRODUCTS, "*.xctestrun")) if not os.path.basename(f).startswith("run-")][0]
    plist = plistlib.load(open(source, "rb"))
    env = {"OLDSYS_DIR": OUT, "OLDSYS_PAD": "1" if PAD else "0", "REVIEW_PAGE_URL": f"http://127.0.0.1:{PORT}/"}
    relative = os.path.relpath(app, PRODUCTS)

    def walk(node):
        if isinstance(node, dict):
            if "TestBundlePath" in node:
                for key in ("EnvironmentVariables", "TestingEnvironmentVariables"):
                    node[key] = {**node.get(key, {}), **env}
                node["SystemAttachmentLifetime"] = "deleteOnSuccess"
                node["PreferredScreenCaptureFormat"] = "screenshots"
            return {k: walk(v) for k, v in node.items()}
        if isinstance(node, list):
            return [walk(v) for v in node]
        if isinstance(node, str):
            return node.replace("Debug-iphonesimulator/Copymunk.app", relative)
        return node

    path = os.path.join(PRODUCTS, f"run-{label}.xctestrun")
    plistlib.dump(walk(copy.deepcopy(plist)), open(path, "wb"))
    return path


def run_tests(label, only, app=NEW, timeout=1500):
    """跑几条界面测试，返回 ({测试名: (结果, 报错)}, xcodebuild 的退出码)。一条都没开始，前一个就是空的"""
    log = os.path.join(OUT, "logs", f"test-{label}.log")
    bundle = os.path.join(OUT, "logs", f"{label}.xcresult")
    code, out = sh("xcodebuild", "test-without-building", "-xctestrun", xctestrun(label, app),
                   "-destination", f"id={udid}", "-resultBundlePath", bundle, "-collect-test-diagnostics", "never",
                   "-parallel-testing-enabled", "NO", *[f"-only-testing:{TESTS}/{t}" for t in only], timeout=timeout)
    open(log, "w").write(out)
    results = {}
    for m in re.finditer(r"Test Case '-\[\w+\.(\w+) (\w+)\]' (started|passed|failed|skipped)", out):
        name = f"{m.group(1)}/{m.group(2)}"
        results[name] = ("没有跑完" if m.group(3) == "started" else m.group(3), "")
    for m in re.finditer(r"error: -\[\w+\.(\w+) (\w+)\] : (.*)", out):
        name = f"{m.group(1)}/{m.group(2)}"
        if name in results and not results[name][1]:
            results[name] = (results[name][0], m.group(3)[:300])
    if any(r[0] != "passed" for r in results.values()):
        shots = os.path.join(OUT, "logs", f"{label}-attachments")
        sh("xcrun", "xcresulttool", "export", "attachments", "--path", bundle, "--output-path", shots, timeout=180)
        shrink_all(shots)
    sh("rm", "-rf", bundle)
    if not results:
        print(f"{label}：一条测试都没开始，xcodebuild 退出码 {code}\n{out[-1500:]}")
    return results, code


def unexplained(results, code):
    """xcodebuild 说没成，测试却条条都过：多半是中途断了，后面的没有跑"""
    return code != 0 and all(r[0] == "passed" for r in results.values())


def listed_tests():
    """源码里写着的界面测试，用来核对有没有少跑"""
    text = "\n".join(open(f).read() for f in sorted(glob.glob(os.path.join(SOURCE, "CopyoIOSUITests", "*.swift"))))
    parts = re.split(r"\bclass (\w+): XCTestCase", text)[1:]
    return [f"{name}/{test}" for name, body in zip(parts[::2], parts[1::2]) if name not in ("OldSystemChecks", "ReviewWalkthrough")
            for test in re.findall(r"^\s*func (test\w*)\(\)", body, re.M)]


def existing():
    """工程里已有的界面测试。没过的再跑一次，分清是偶然还是每次都不过"""
    fresh()
    names = listed_tests()
    if not names:
        return report.add("已有的界面测试", "blocked", "源码里一条测试都没认出来")
    first, code = run_tests("existing", sorted({n.split("/")[0] for n in names}))
    if not first:
        return report.add("已有的界面测试", "blocked", "一条都没开始，见 logs/test-existing.log")
    failed = [n for n, r in first.items() if r[0] != "passed"]
    again, code_again = run_tests("existing-again", failed) if failed else ({}, 0)
    dead = crashes.new()
    for name, (result, error) in first.items():
        if result == "passed":
            report.add("界面测试 " + name, "pass")
        elif again.get(name, ("",))[0] == "passed":
            note = f"第 1 次没过（{error or result}），第 2 次过了"
            report.add("界面测试 " + name, "pass", note)
            report.retried.append(("界面测试 " + name, note))
        else:
            report.add("界面测试 " + name, "fail", error or result)
    missing = [n for n in names if n not in first]
    for name in missing:
        report.add("界面测试 " + name, "blocked", f"没有跑到，xcodebuild 退出码 {code}")
    if not missing and unexplained(first, code):
        report.add("已有的界面测试 / 跑完", "blocked", f"测试都过了，xcodebuild 却以 {code} 退出，见 logs/test-existing.log")
    if again and unexplained(again, code_again):
        report.add("已有的界面测试 / 重跑", "blocked", f"测试都过了，xcodebuild 却以 {code_again} 退出，见 logs/test-existing-again.log")
    if dead:
        report.add("界面测试期间的崩溃", "fail", "、".join(dead))


def shot_file(name):
    """结果里写的截图：换成 jpg 以后的文件名。文件不在或者是空的就返回空字符串"""
    for f in (os.path.splitext(name)[0] + ".jpg", name):
        path = os.path.join(OUT, "shots", f)
        if os.path.exists(path) and os.path.getsize(path) > 0:
            return "shots/" + f
    return ""


def flows(label, test, app=NEW):
    """跑 OldSystemChecks 里的一条，把它记下的每一步抄进结果。每一步都过、整条也走完了才算过"""
    steps = os.path.join(OUT, "steps.jsonl")
    if os.path.exists(steps):
        os.remove(steps)
    results, code = run_tests(label, [f"OldSystemChecks/{test}"], app)
    shrink_all(os.path.join(OUT, "shots"))
    lines = open(steps).read().splitlines() if os.path.exists(steps) else []
    if not lines:
        log = open(os.path.join(OUT, "logs", f"test-{label}.log")).read()
        lines = re.findall(r"OLDSYS (\{.*\})", log)
    if not lines:
        return report.add(f"流程 {label}", "blocked", f"没有任何一步的结果，见 logs/test-{label}.log")
    steps_done = [json.loads(line) for line in lines]
    finished = any(s["step"] == "走完了" for s in steps_done)
    steps_done = [s for s in steps_done if s["step"] != "走完了"]
    all_passed = True
    for s in steps_done:
        status, note, shot = s["status"], s["note"], shot_file(s["shot"]) if s["shot"] else ""
        if s["shot"] and not shot:
            note = (note + "；" if note else "") + f"截图 {s['shot']} 没有拍下来"
            status = "blocked" if status == "pass" else status
        all_passed = all_passed and status == "pass"
        report.add(f"流程 {label} / {s['step']}", status, note, shot)
    result, error = next(iter(results.values()), ("没有测试记录", ""))
    if not finished:
        report.add(f"流程 {label} / 跑完", "blocked", f"测试中途断了，后面的步骤没有结果（{error or result}，xcodebuild 退出码 {code}）")
    elif all_passed and (result != "passed" or code):
        report.add(f"流程 {label} / 跑完", "blocked", f"每一步都过，整条测试却没过（{error or result}，xcodebuild 退出码 {code}）")
    dead = crashes.new()
    if dead:
        report.add(f"流程 {label} / 崩溃", "fail", "、".join(dead))


def answer_requests():
    """测试里要动剪贴板时在 cmd/ 里留个文件，这里照做再回话"""
    folder = os.path.join(OUT, "cmd")
    while True:
        for path in glob.glob(os.path.join(folder, "*.req")):
            command, _, argument = open(path).read().partition("\n")
            os.remove(path)
            reply = ""
            if command == "pbcopy":
                sh("xcrun", "simctl", "pbcopy", udid, timeout=20, input=argument.encode())
            elif command == "pbpaste":
                reply = simctl("pbpaste", udid, timeout=20)[1]
            base = path[:-4]
            open(base + ".tmp", "w").write(reply)
            os.rename(base + ".tmp", base + ".res")
        time.sleep(0.1)


# ---- 升级

def fingerprint(app):
    """包里所有可执行文件的指纹。两个版本的构建号可能一样（都是 16），只看版本号分不出装的是哪个"""
    h = hashlib.sha256()
    for f in sorted(glob.glob(os.path.join(app, "Copymunk*"))):
        if os.path.isfile(f):
            h.update(open(f, "rb").read())
    return h.hexdigest()[:12]


def installed():
    _, out = simctl("get_app_container", udid, BUNDLE, "app")
    return fingerprint(out.strip().splitlines()[-1])


def rows():
    folder = group_folder()
    return store_rows(folder and os.path.join(folder, "Copyo", "Copyo.store"))


def upgrade():
    fresh(OLD)
    if installed() != fingerprint(OLD) or fingerprint(OLD) == fingerprint(NEW):
        return report.add("升级", "blocked", "装上的不是旧版")
    flows("upgrade-seed", "testUpgradeSeed", OLD)
    if installed() != fingerprint(OLD):
        return report.add("升级", "blocked", "存数据的时候旧版已经被换掉了")
    before = rows()
    simctl("terminate", udid, BUNDLE)
    simctl("install", udid, NEW, timeout=300, check=True)
    after = rows()
    note = f"库里 (条数, 固定的)：装之前 {before}，装之后、还没打开时 {after}"
    if before != (3, 1) or installed() != fingerprint(NEW):
        report.add("升级 / 盖着装上新版", "blocked", note + "；旧版里没存好，或者新版没装上")
    else:
        report.add("升级 / 盖着装上新版", "pass" if after == before else "fail", note)
    seen = len(report.rows)
    flows("upgrade-verify", "testUpgradeVerify", NEW)
    # 上面那次对比时新版还没打开过，只说明安装没有清掉数据。打开过、又存了一条之后再对一次
    final, item = rows(), "升级 / 打开新版之后"
    note = f"库里 (条数, 固定的)：打开之前 {after}，打开过、又存了一条之后 {final}"
    if after != (3, 1) or any(r["status"] != "pass" for r in report.rows[seen:]):
        report.add(item, "blocked", note + "；前面有步骤没过，对不上数")
    else:
        report.add(item, "pass" if final == (4, 1) else "fail", note)


# ---- 顺序

def guarded(name, body):
    """一段出错不影响后面几段"""
    began = time.time()
    print(f"::group::{name}", flush=True)
    try:
        body()
    except Exception as e:                                       # noqa: BLE001
        report.add(name, "blocked", f"{type(e).__name__}：{e}")
    print("::endgroup::")
    print(f"{name}用了 {time.time() - began:.0f} 秒", flush=True)


def prepare():
    fresh()
    for key, domain in (("DidShowContinuousPathIntroduction", "com.apple.Preferences"),
                        ("CPTutorialShown", "com.apple.keyboard.ContinuousPath")):
        simctl("spawn", udid, "defaults", "write", domain, key, "-bool", "true")
    simctl("status_bar", udid, "override", "--time", "9:41", "--batteryState", "discharging",
           "--batteryLevel", "100", "--wifiBars", "3", "--dataNetwork", "wifi")
    # 没有 App Group 的话历史库打不开，看到的只会是错误页，那是包没签好，不是 App 的毛病
    if not group_folder():
        raise RuntimeError("装上的包没有 App Group，签名设置不对")


def walkthrough():
    fresh()
    results, code = run_tests("walkthrough", ["ReviewWalkthrough"])
    if not results:
        return report.add("审核演示流程 ReviewWalkthrough", "blocked", "没有开始")
    result, error = list(results.values())[0]
    # 它要经过 Safari 和系统的分享面板，断在那里不说明 App 有毛病，要看截图再定
    if unexplained(results, code):
        result, error = "没有跑完", f"测试过了，xcodebuild 却以 {code} 退出"
    report.add("审核演示流程 ReviewWalkthrough", "pass" if result == "passed" else "blocked", error)
    if result != "passed":
        # 断在哪、当时 Safari 里有哪些按钮，抄进作业日志，不用下载产物就能查
        text = open(os.path.join(OUT, "logs", "test-walkthrough.log")).read()
        kept = [line.strip()[:300] for line in text.splitlines()
                if re.search(r"^SAFARI |not found|tapping again|pasteboard changed", line)]
        print("\n".join(kept[:150]))
    dead = crashes.new()
    if dead:
        report.add("审核演示流程 / 崩溃", "fail", "、".join(dead))


try:
    udid = create()
    boot()
    prepare()
except Exception as e:                                           # noqa: BLE001
    report.add("准备模拟器", "blocked", str(e))
    sys.exit(report.finish())

threading.Thread(target=answer_requests, daemon=True).start()
server = subprocess.Popen([sys.executable, "-m", "http.server", str(PORT), "--bind", "127.0.0.1", "--directory",
                           os.path.join(SOURCE, "scripts/review-video")],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
guarded("逐页截图", pages)
guarded("已有的界面测试", existing)
guarded("长按菜单", lambda: flows("card-menu", "testCardMenu"))
guarded("关键流程", lambda: (fresh(), flows("core", "testCoreFlow")))
guarded("粘贴：允许", lambda: (fresh(), flows("paste-allow", "testPasteAllow")))
guarded("粘贴：不允许", lambda: (fresh(), flows("paste-deny", "testPasteDeny")))
guarded("升级", upgrade)
if not PAD:                                                      # 它点的是 iPhone 底部的标签栏
    guarded("审核演示流程", walkthrough)
server.terminate()
time.sleep(5)
late = crashes.new()
if late:
    report.add("最后才写出来的崩溃日志", "fail", "、".join(late))
simctl("shutdown", udid, timeout=120)
sys.exit(report.finish())
