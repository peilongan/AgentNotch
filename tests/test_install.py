"""AgentNotch install / uninstall 的端到端测试。

在临时 HOME 里运行，不会碰到真实的 Claude Code / Codex 配置。
用法: python3 tests/test_install.py <编译出的 AgentNotch 可执行文件>
"""
import json, os, shutil, subprocess, sys, tomllib

if len(sys.argv) < 2:
    sys.exit("用法: python3 tests/test_install.py <AgentNotch 可执行文件>")
BIN = os.path.abspath(sys.argv[1])
H = "/tmp/agentnotch-test-home"
shutil.rmtree(H, ignore_errors=True)
os.makedirs(H + "/.claude"); os.makedirs(H + "/.codex")
ENV = dict(os.environ, CFFIXED_USER_HOME=H, HOME=H)
CP, HP, CFG = H + "/.codex/hooks.json", H + "/.claude/settings.json", H + "/.codex/config.toml"
ORCA = {"hooks": [{"type": "command", "command": "~/.orca/agent-hooks/codex-hook.sh"}]}
snake = lambda s: "".join("_" + c.lower() if c.isupper() else c for c in s).lstrip("_")
run = lambda *a: subprocess.run([BIN, *a], env=ENV, capture_output=True, text=True).stdout
who = lambda gs: ["orca" if "orca" in h["command"] else "AN" for g in gs for h in g["hooks"]]
trust = lambda: {k.replace(CP, ""): v["trusted_hash"] for k, v in tomllib.load(open(CFG, "rb"))["hooks"]["state"].items()}
ok = True
def check(name, cond, info=""):
    global ok
    ok &= bool(cond); print(("  ✓ " if cond else "  ✗ ") + name, info)
def broken_json_untouched():
    open(CP, "w").write("{broken")
    return "未改动" in run("install", "codex") and open(CP).read() == "{broken"

print("== 1. 全新安装（配置文件都不存在）")
shutil.rmtree(H); os.makedirs(H)
out = run("install")
check("两个文件都新建", os.path.exists(CP) and os.path.exists(HP), out.strip().splitlines()[2:])
c, x = json.load(open(HP)), json.load(open(CP))
check("Claude 11 个 hook", sum("AgentNotch" in h["command"] for gs in c["hooks"].values() for g in gs for h in g["hooks"]) == 11)
check("Codex 6 个 hook", sum("AgentNotch" in h["command"] for gs in x["hooks"].values() for g in gs for h in g["hooks"]) == 6)
check("命令指向 .app 内的程序", "AgentNotch.app/Contents/MacOS/AgentNotch" in x["hooks"]["Stop"][0]["hooks"][0]["command"])
check("SessionEnd/Interrupt 超时 3 秒", x["hooks"]["SessionEnd"][0]["hooks"][0]["timeout"] == 3 and x["hooks"]["Interrupt"][0]["hooks"][0]["timeout"] == 3)
check("重复安装不改动", "已是最新" in run("install") and len([f for f in os.listdir(H + "/.codex") if ".bak" in f]) == 0)

print("== 2. 已有 Orca 的 hook 时安装：保留原内容，追加在后面")
shutil.rmtree(H); os.makedirs(H + "/.claude"); os.makedirs(H + "/.codex")
json.dump({"env": {"A": "B"}, "hooks": {"Stop": [ORCA]}}, open(HP, "w"))
json.dump({"hooks": {"Stop": [ORCA], "UserPromptSubmit": [ORCA]}}, open(CP, "w"))
run("install")
c, x = json.load(open(HP)), json.load(open(CP))
check("Claude 其他键和原 hook 保留", c["env"] == {"A": "B"} and who(c["hooks"]["Stop"]) == ["orca", "AN"])
check("Codex 原 hook 保留", who(x["hooks"]["Stop"]) == ["orca", "AN"] and who(x["hooks"]["UserPromptSubmit"]) == ["orca", "AN"])
check("生成备份文件", os.path.exists(CP + ".bak-" + max(f.split(".bak-")[1] for f in os.listdir(H + "/.codex") if ".bak" in f)))
# 信任记录：按安装后的位置写，Orca 第 0 组，AgentNotch 第 1 组（或唯一组）
lines = ['model = "gpt"', "", "[hooks.state]"]
for ev, gs in x["hooks"].items():
    for i, g in enumerate(gs):
        tag = "orca" if "orca" in g["hooks"][0]["command"] else "an"
        lines += [f'[hooks.state."{CP}:{snake(ev)}:{i}:0"]', f'trusted_hash = "{tag}-{ev}"', ""]
lines += ["[features]", "codex_hooks = true", ""]
open(CFG, "w").write("\n".join(lines))

print("== 3. 卸载 Codex：删掉自己的 hook 和信任记录，Orca 原样保留")
before = {k: v for k, v in trust().items() if v.startswith("orca")}
run("uninstall", "codex")
x = json.load(open(CP))
check("Codex 的 AgentNotch hook 全部移除", "AN" not in sum((who(v) for v in x["hooks"].values()), []), {k: who(v) for k, v in x["hooks"].items()})
after = trust()
check("Orca 的信任记录不变", {k: v for k, v in after.items()} == before, after)
check("config.toml 仍是合法 TOML，其他段保留", tomllib.load(open(CFG, "rb"))["features"] == {"codex_hooks": True})
check("Claude 的 hook 未受影响", "AN" in sum((who(v) for v in json.load(open(HP))["hooks"].values()), []))

print("== 4. Orca 排在后面时卸载：Orca 的信任记录序号前移")
x["hooks"]["Stop"] = [{"hooks": [{"type": "command", "command": "/x/AgentNotch.app/Contents/MacOS/AgentNotch hook codex"}]}, ORCA]
json.dump(x, open(CP, "w"))
open(CFG, "w").write("\n".join(['[hooks.state]', f'[hooks.state."{CP}:stop:0:0"]', 'trusted_hash = "an-stop"', "", f'[hooks.state."{CP}:stop:1:0"]', 'trusted_hash = "orca-stop"', ""]))
run("uninstall", "codex")
check("Orca 记录从 stop:1:0 改为 stop:0:0", trust() == {":stop:0:0": "orca-stop"}, trust())

print("== 5. 卸载全部 + 其他命令")
shutil.rmtree(H); os.makedirs(H + "/.codex")
open(CFG, "w").write("model = \"gpt\"\n")
check("没有任何 hook 时卸载不报错", "无需改动" in run("uninstall"))
check("help", "install" in run("help") and "doctor --ui" in run("--help"))
check("doctor 能输出诊断报告", "AgentNotch" in run("doctor") and "诊断" in run("doctor"))
ta = run("--test-actions")
check("操作页面覆盖全部命令且能捕获输出", "ACTIONS OK" in ta and "missing=[]" in ta, ta.strip().splitlines()[0])
tm = run("--test-menu")
check("左键菜单无设置项、右键菜单只有操作与诊断", "MENU OK" in tm and "操作与诊断…" in tm, tm.strip().splitlines()[0])
check("未知命令返回码 2 并打印帮助", subprocess.run([BIN, "bogus"], env=ENV, capture_output=True, text=True).returncode == 2)
check("install 遇到损坏的 JSON 不改动", broken_json_untouched())

print("== 6. 刘海检测与屏幕选择")
# display 命令：单刘海屏时列出并提示无需设置
d = run("display")
check("display 列出带刘海的屏", "[1]" in d and "当前显示" in d, d.strip().splitlines()[:2])
# 多块屏（测试开关）：列表显示假屏、设置后当前显示标记切换
FAKE = dict(ENV, AGENTNOTCH_FAKE_SCREENS="内屏,外屏", AGENTNOTCH_SCREEN_ALIAS="内屏=Built-in Retina Display,外屏=Built-in Retina Display")
fr = lambda *a: subprocess.run([BIN, *a], env=FAKE, capture_output=True, text=True)
d = fr("display").stdout
check("多屏时列出两块", "[1] 内屏" in d and "[2] 外屏" in d, d.strip().splitlines()[:3])
r = fr("display", "2")
check("display 2 选中外屏", r.returncode == 0 and "外屏" in r.stdout and open(H + "/.local/state/agentnotch/screen.txt").read().strip() == "Built-in Retina Display", r.stdout.strip())
d = fr("display").stdout
check("外屏标为当前显示", "[2] 外屏" in d and "当前显示" in d.split("[2] 外屏")[1].splitlines()[0], d.strip().splitlines()[2])
st2 = subprocess.run([BIN, "--selftest"], env=FAKE, capture_output=True, text=True).stdout
check("界面目标跟随选择（外屏 → 真实屏名）", "target=Built-in Retina Display" in st2)
r = fr("display", "auto")
check("display auto 删除偏好", r.returncode == 0 and not os.path.exists(H + "/.local/state/agentnotch/screen.txt"))
r = fr("display", "9")
check("越界编号返回 2", r.returncode == 2 and "超出范围" in r.stdout)
r = fr("display", "不存在")
check("未知名称返回 2", r.returncode == 2 and "找不到" in r.stdout)
r = fr("display", "main")
check("display main 选主屏（内屏）", r.returncode == 0 and "内屏" in r.stdout)
r = fr("display", "--json")
check("display --json 输出结构", '"screens"' in r.stdout and '"selected"' in r.stdout)
# --test-click：模拟点击屏幕行展开子菜单并选择外屏
tc = subprocess.run([BIN, "--test-click"], env=ENV, capture_output=True, text=True)
check("屏幕行点击展开子菜单并选中外屏", tc.returncode == 0 and "picked=外屏" in tc.stdout, tc.stdout.strip()[:120])

# --selftest 输出每块屏的刘海几何与最终选择
st = subprocess.run([BIN, "--selftest"], env=ENV, capture_output=True, text=True).stdout
check("selftest 输出屏幕信息", "screen name=" in st and "target=" in st, st.strip().splitlines()[:2])
notched_line = next((l for l in st.splitlines() if "notch=" in l and "notch=none" not in l), "")
check("识别到带刘海的屏", bool(notched_line), notched_line)
if notched_line:
    check("首选带刘海的主屏", "target=Built-in Retina Display" in st or ("main=true" in notched_line and "target=" in st), st.strip().splitlines()[-1])

print("\nALL PASS" if ok else "\nFAILED")
sys.exit(0 if ok else 1)
