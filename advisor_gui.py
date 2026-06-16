# advisor_gui.py —— 文明6 实时顾问（可切换AI源 / 全图资源 / 图片粘贴上传 / 分阶段进度）
# 依赖: pip install anthropic pillow
import os, io, json, time, base64, threading, queue, re
import tkinter as tk
from tkinter import scrolledtext, filedialog, ttk
from PIL import Image, ImageGrab

import anthropic

# ============== 配置 ==============
LUA_LOG = ""
API_KEY = ""
client  = anthropic.Anthropic(api_key=API_KEY)
MAX_IMG_DIM = 1568
HISTORY_FILE = "history.txt"      # 保存在程序当前目录，永不清空、末尾续写


def append_history(who, text):
    """把一条对话带时间戳追加到 history.txt（失败不影响主流程）"""
    try:
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        with open(HISTORY_FILE, "a", encoding="utf-8") as f:
            f.write(f"[{ts}] 【{who}】\n{text}\n\n")
    except Exception as e:
        print(f"[history写入失败] {e}")

MODELS = [
    "claude-opus-4-8",
    "claude-sonnet-4-6",
    "claude-haiku-4-5-20251001",
    "claude-fable-5",
]
MODEL = "claude-sonnet-4-6"

COORD_RULE = (
    "【坐标方向铁律】Civ6 这里按游戏地图坐标理解方向：x 增大=东/右，x 减小=西/左；"
    "y 增大=北/上，y 减小=南/下。判断南北时必须看 y：目标 y 更大就是更北，"
    "目标 y 更小就是更南。例：从(28,7)到(36,12)是东北。若方向和坐标冲突，以坐标为准。"
)

SYSTEM = """你是一名文明6(Civilization VI)顶尖玩家兼实时对局顾问，全程用中文。我玩全DLC+全游戏模式。

【坐标方向铁律】
x 增大=东/右，x 减小=西/左；y 增大=北/上，y 减小=南/下。
判断南北只看 y：目标 y 更大就是更北，目标 y 更小就是更南。例：从(28,7)到(36,12)是东北。
如果你对方向不确定，只给坐标；如果方向和坐标冲突，以坐标为准。

【常规状态JSON·每回合】
- config.systems/gameModes: 本局规则开关。
- expansion: settlers=开拓者坐标。candidates=【已由Lua校验过的合法可建城点】，每个含 x,y, freshWater(是否邻淡水/河,影响住房), coast(是否临海), onHill(中心是否丘陵), distCity(到最近城市的距离), owner(只会是"无主"或"自己"), hills/woods(工作圈内丘陵/森林数), nearbyRes(工作圈半径3内的真实资源清单: 每项有 res资源名、x,y坐标、cls类别L奢侈/S战略/B奖励、own归属), score(综合评分越高越好)。candidateNote 说明了校验规则。neighbors=所有已知他国/城邦城市(owner已转为可读类别如"城邦5"/"文明3")。
- trees: techNext/civicNext=可立即研究前沿(带*=尤里卡/灵感已触发成本减半)；techBoostLocked/civicBoostLocked=加成已触发但前置未解锁。
- cities[].yields=粮/锤/金/科/文/信产出；foodSurplus=食物盈余。
- start.resources[]: 首都周边半径3资源利用情况(imp=改良,workers=工作市民,inWorkRange=是否在工作圈)。
- threats: enemyUnits含半径7内蛮族/交战敌军(含迷雾中)，borderBuildup=边境集结数，barbCamps=蛮族营地。

【全图资源扫描JSON·每5回合】
紧凑字段: r=资源名 x,y=坐标 c=L奢侈/S战略 own=归属(无主/自己/城邦N/文明N/蛮族等) i=改良设施
用它判断哪些无主奢侈/战略资源可抢、哪些已被占；own=无主 的才是能争夺的目标。
另含 goodyHuts(部落村庄)坐标(x,y)——村庄给金币/科技/信仰/地图/免费单位等奖励，应尽早派侦察兵/战士拾取近处的，并提防被邻国/蛮族抢先。

【铁律·建城选址】(必须严格遵守，避免坐标/资源/合法性错误)
A. 推荐新城位置时，【只能】从 expansion.candidates 里挑选。这些点已由游戏脚本逐格校验为合法可建城(排除了水域/山脉/不可通行/自然奇观/已有城市或区域/他国与城邦领土，且与所有城市的间距已达标)。绝不自行寻找或推荐 candidates 之外的格子。
B. 引用任何坐标时，【原样照抄】数据里的 (x,y)，绝不自己心算、推导或估计坐标。你不擅长六边形坐标运算，任何自行计算的坐标都可能错。
C. 谈某候选点的资源时，【只能】依据该点的 nearbyRes 列表，逐个按其中的 res 名称和 (x,y) 说明；nearbyRes 里没有的资源就是没有，不要凭印象添加或臆测。
D. 若 candidates 为空或都不理想，直接说明"周边暂无理想/合法建城点，建议先向<方向>探索或等待视野展开"，【不要】为了给答案而编造坐标。
E. 评估候选点优劣时综合: freshWater(淡水=早期住房关键)、nearbyRes(奢侈→快乐、战略→军事、奖励→产出)、onHill/hills(防御与生产)、coast(海港/住房)、distCity(过近则工作圈重叠浪费)。把推荐点按 score 与战略意义排序，并说明理由。

【其它原则】
1. 结合领袖UA/UU/UI、出生点、全图资源，给最契合本开局的发展路线与"下一步具体行动"。
2. 发来地图截图时结合图片与数据回答附带问题；图中信息与数据冲突时，坐标/合法性以数据为准。
3. 全图资源里 own=无主 的奢侈/战略才是可争夺目标，指出其坐标与抢占/卡位方式。
4. 随时按我的方向调整。回答简洁、分点、可直接照做。"""

# ============== 共享状态 ==============
_lock     = threading.Lock()
_latest   = {"state": None, "turn": None}
_map_data = {"data": None, "turn": None}
messages  = []
ui_queue  = queue.Queue()


def _iter_blocks(lines, sb, mb):
    for line in lines:
        if "CIVADV_BEGIN:" in line and "CIVADV_MAP_" not in line:
            sb["parts"], sb["active"] = {}, True
        elif "CIVADV_PART:" in line and "CIVADV_MAP_" not in line and sb.get("active"):
            i = line.find("CIVADV_PART:"); p = line[i+len("CIVADV_PART:"):]; c = p.find(":")
            if c != -1:
                try: sb["parts"][int(p[:c])] = p[c+1:]
                except ValueError: pass
        elif "CIVADV_END" in line and "CIVADV_MAP_" not in line and sb.get("active"):
            sb["active"] = False
            if sb.get("parts"):
                whole = "".join(sb["parts"][k] for k in sorted(sb["parts"]))
                try: yield ("state", json.loads(whole))
                except json.JSONDecodeError: pass
            sb["parts"] = {}
        elif "CIVADV_MAP_BEGIN:" in line:
            mb["parts"], mb["active"] = {}, True
        elif "CIVADV_MAP_PART:" in line and mb.get("active"):
            i = line.find("CIVADV_MAP_PART:"); p = line[i+len("CIVADV_MAP_PART:"):]; c = p.find(":")
            if c != -1:
                try: mb["parts"][int(p[:c])] = p[c+1:]
                except ValueError: pass
        elif "CIVADV_MAP_END" in line and mb.get("active"):
            mb["active"] = False
            if mb.get("parts"):
                whole = "".join(mb["parts"][k] for k in sorted(mb["parts"]))
                try: yield ("map", json.loads(whole))
                except json.JSONDecodeError: pass
            mb["parts"] = {}


def tail_thread():
    if not os.path.exists(LUA_LOG):
        ui_queue.put(("status", "找不到 Lua.log，请检查路径")); return
    sb = {"parts": {}, "active": False}
    mb = {"parts": {}, "active": False}
    try:
        with open(LUA_LOG, "rb") as f: raw = f.read()
        lines = raw.decode("utf-8", errors="ignore").splitlines()
        last_state, last_map = None, None
        for kind, data in _iter_blocks(lines, sb, mb):
            if kind == "state": last_state = data
            elif kind == "map": last_map = data
        if last_state:
            with _lock: _latest["state"], _latest["turn"] = last_state, last_state.get("turn")
            msg = f"已载入历史日志 · 第 {last_state.get('turn')} 回合就绪"
            if last_map:
                with _lock: _map_data["data"], _map_data["turn"] = last_map, last_map.get("turn")
                msg += f" · 全图资源 {len(last_map.get('resources', []))} 个已缓存"
            ui_queue.put(("status", msg))
        else:
            ui_queue.put(("status", "等待游戏数据，请进入对局并推进一个回合…"))
    except Exception as e:
        ui_queue.put(("status", f"初始扫描失败: {e}"))

    try: last_size = os.path.getsize(LUA_LOG)
    except OSError: last_size = 0
    leftover = b""
    while True:
        time.sleep(0.5)
        try: cur_size = os.path.getsize(LUA_LOG)
        except OSError: continue
        if cur_size == last_size: continue
        if cur_size < last_size:
            last_size, leftover = 0, b""
            sb["parts"], sb["active"] = {}, False
            mb["parts"], mb["active"] = {}, False
        try:
            with open(LUA_LOG, "rb") as f:
                f.seek(last_size); chunk = f.read(cur_size - last_size)
            last_size = cur_size
            data = leftover + chunk
            segs = data.split(b"\n"); leftover = segs.pop()
            lines = [s.decode("utf-8", errors="ignore").rstrip("\r") for s in segs]
            for kind, parsed in _iter_blocks(lines, sb, mb):
                if kind == "state":
                    with _lock:
                        is_new = parsed.get("turn") != _latest["turn"]
                        _latest["state"], _latest["turn"] = parsed, parsed.get("turn")
                    if is_new:
                        ui_queue.put(("status", f"第 {parsed.get('turn')} 回合局势已到达"))
                elif kind == "map":
                    with _lock: _map_data["data"], _map_data["turn"] = parsed, parsed.get("turn")
                    ui_queue.put(("status", f"全图资源扫描完成（第{parsed.get('turn')}回合，{len(parsed.get('resources', []))}个）"))
        except Exception:
            continue


def _map_summary_text(md):
    if not md or (not md.get("resources") and not md.get("goodyHuts")): return None
    res, turn = (md.get("resources") or []), md.get("turn", "?")
    def fmt(lst, limit=60):
        return " | ".join(f"{r['r']}({r['x']},{r['y']})"
                          + ("" if r.get("own") in (None, "无主") else f"[{r['own']}]")
                          + ("" if r.get("i") is None else f"[{r['i']}]")
                          for r in lst[:limit])
    def unowned(r): return r.get("own") in (None, "无主")
    ulux = [r for r in res if r.get("c") == "L" and unowned(r)]       # 无主奢侈=可抢快乐
    ustr = [r for r in res if r.get("c") == "S" and unowned(r)]       # 无主战略=可抢军事
    olux = [r for r in res if r.get("c") == "L" and not unowned(r)]   # 已占奢侈
    ostr = [r for r in res if r.get("c") == "S" and not unowned(r)]   # 已占战略=谁控制军事资源(战斗情报)
    lines = [f"【全图资源扫描 · 第{turn}回合 · 奢侈/战略】",
             f"总计 {len(res)} 个：无主奢侈 {len(ulux)}，无主战略 {len(ustr)}，已占奢侈 {len(olux)}，已占战略 {len(ostr)}"]
    # 战略资源(军事/博弈核心)全量展示——数量不多，上限给足，绝不截断关键情报
    if ustr: lines.append(f"★无主·战略({len(ustr)}): {fmt(ustr, 120)}")
    if ostr: lines.append(f"⚔已占·战略({len(ostr)})[谁控制军事资源]: {fmt(ostr, 120)}")
    # 奢侈资源：无主优先（可抢），已占次要
    if ulux: lines.append(f"★无主·奢侈({len(ulux)}): {fmt(ulux, 80)}")
    if olux: lines.append(f"已占·奢侈({min(len(olux),40)}/{len(olux)}): {fmt(olux, 40)}")
    # 部落村庄(Goody Huts)
    huts = md.get("goodyHuts") or []
    if huts:
        def hfmt(lst, limit=40):
            return " | ".join(f"({h['x']},{h['y']})" for h in lst[:limit])
        lines.append(f"🏕 部落村庄({len(huts)}个): {hfmt(huts)}")
    return "\n".join(lines)


_CONTEXT_MARKER_RE = re.compile(r"(?i)(?<![A-Za-z0-9_/])/(sm|s|m)(?![A-Za-z0-9_])")


def _parse_context_markers(raw):
    want_state, want_map = False, False

    def remove_marker(match):
        nonlocal want_state, want_map
        marker = match.group(1).lower()
        want_state = want_state or "s" in marker
        want_map = want_map or "m" in marker
        return " "

    cmd = _CONTEXT_MARKER_RE.sub(remove_marker, raw)
    return want_state, want_map, " ".join(cmd.split())


def _coord(obj):
    if isinstance(obj, dict) and obj.get("x") is not None and obj.get("y") is not None:
        return obj.get("x"), obj.get("y")
    return None


def _direction_from(origin, target):
    ox, oy = origin
    tx, ty = target
    dx, dy = tx - ox, ty - oy
    if dx == 0 and dy == 0:
        return "当前位置"
    ns = "北" if dy > 0 else ("南" if dy < 0 else "")
    ew = "东" if dx > 0 else ("西" if dx < 0 else "")
    if ns and ew:
        return ew + ns
    return ns or ew or "同坐标轴"


def _dist2(origin, target):
    ox, oy = origin
    tx, ty = target
    return (tx - ox) * (tx - ox) + (ty - oy) * (ty - oy)


def _iter_city_points(st):
    cities = st.get("cities") if isinstance(st, dict) else None
    if isinstance(cities, dict):
        iterable = cities.values()
    elif isinstance(cities, list):
        iterable = cities
    else:
        iterable = []
    for i, city in enumerate(iterable, 1):
        xy = _coord(city)
        if xy:
            name = city.get("name") if isinstance(city, dict) else None
            yield name or f"城市{i}", xy


def _reference_point(st):
    if not isinstance(st, dict):
        return None, None
    units = st.get("units") or []
    if isinstance(units, list):
        for u in units:
            if isinstance(u, dict) and "SETTLER" in str(u.get("type", "")):
                c = _coord(u)
                if c: return "当前开拓者", c
        for u in units:
            c = _coord(u)
            if c: return "当前单位", c
    expansion = st.get("expansion") or {}
    settlers = expansion.get("settlers") if isinstance(expansion, dict) else None
    if isinstance(settlers, list) and settlers:
        c = _coord(settlers[0])
        if c: return "开拓者", c
    for name, xy in _iter_city_points(st):
        return name, xy
    return None, None


def _neighbor_direction_text(st, limit=16):
    if not isinstance(st, dict):
        return None
    cities = list(_iter_city_points(st))
    expansion = st.get("expansion") or {}
    neighbors = expansion.get("neighbors") if isinstance(expansion, dict) else None
    if not cities or not isinstance(neighbors, list):
        return None
    items = []
    for neighbor in neighbors:
        nxy = _coord(neighbor)
        if not nxy:
            continue
        city_name, city_xy = min(cities, key=lambda item: _dist2(item[1], nxy))
        owner = neighbor.get("owner", "邻近城市") if isinstance(neighbor, dict) else "邻近城市"
        items.append((city_name, city_xy, owner, nxy, _dist2(city_xy, nxy)))
    items.sort(key=lambda item: item[4])
    return "邻近城市方向: " + " | ".join(
        f"{city}({cxy[0]},{cxy[1]})->{owner}({nxy[0]},{nxy[1]})={_direction_from(cxy, nxy)}"
        for city, cxy, owner, nxy, _ in items[:limit]
    ) if items else None


def _direction_check_text(st, md=None, candidate_limit=12, hut_limit=8):
    label, origin = _reference_point(st)
    if not origin:
        return COORD_RULE
    lines = [COORD_RULE, f"【方向预计算】以下方向均以{label}({origin[0]},{origin[1]})为参照。"]
    expansion = st.get("expansion") or {} if isinstance(st, dict) else {}
    candidates = expansion.get("candidates") if isinstance(expansion, dict) else None
    if isinstance(candidates, list) and candidates:
        items = []
        for c in candidates[:candidate_limit]:
            xy = _coord(c)
            if xy:
                score = c.get("score", "?") if isinstance(c, dict) else "?"
                items.append(f"({xy[0]},{xy[1]})={_direction_from(origin, xy)}[score={score}]")
        if items:
            lines.append("候选城点方向: " + " | ".join(items))
    huts = (md or {}).get("goodyHuts") if isinstance(md, dict) else None
    if isinstance(huts, list) and huts:
        sorted_huts = sorted((h for h in huts if _coord(h)), key=lambda h: _dist2(origin, _coord(h)))
        items = []
        for h in sorted_huts[:hut_limit]:
            xy = _coord(h)
            items.append(f"({xy[0]},{xy[1]})={_direction_from(origin, xy)}")
        if items:
            lines.append("最近部落村庄方向: " + " | ".join(items))
    neighbor_text = _neighbor_direction_text(st)
    if neighbor_text:
        lines.append(neighbor_text)
    return "\n".join(lines)


def _state_text(st, md=None):
    if not st:
        return "(暂无局势数据)"
    return _direction_check_text(st, md) + "\n\n" + json.dumps(st, ensure_ascii=False)


def encode_image(img):
    img = img.convert("RGB"); w, h = img.size
    s = min(1.0, MAX_IMG_DIM / max(w, h))
    if s < 1.0: img = img.resize((int(w*s), int(h*s)))
    buf = io.BytesIO(); img.save(buf, format="JPEG", quality=80)
    return base64.standard_b64encode(buf.getvalue()).decode()


def call_claude(content_blocks, history_note=None):
    messages.append({"role": "user", "content": content_blocks})
    try:
        r = client.messages.create(model=MODEL, max_tokens=4000, system=SYSTEM, messages=messages)
        text = "".join(b.text for b in r.content if b.type == "text")
    except Exception as e:
        messages.pop(); return f"[请求失败 · 模型={MODEL}] {e}"
    if history_note is not None:
        messages[-1] = {"role": "user", "content": history_note}
    messages.append({"role": "assistant", "content": text})
    if len(messages) > 30:
        del messages[0:len(messages) - 30]
    return text


# ============== GUI ==============
class AdvisorApp:
    def __init__(self, root):
        self.root = root
        root.title("文明6 实时顾问")
        root.geometry("800x720")

        top = tk.Frame(root); top.pack(fill="x", padx=8, pady=6)
        self.status = tk.StringVar(value="启动中…")
        tk.Label(top, textvariable=self.status, anchor="w", fg="#1a7",
                 wraplength=540, justify="left").pack(side="left", fill="x", expand=True)
        tk.Label(top, text="AI源:").pack(side="left", padx=(8, 2))
        self.model_var = tk.StringVar(value=MODEL)
        self.model_box = ttk.Combobox(top, textvariable=self.model_var, values=MODELS,
                                      width=24, state="normal")
        self.model_box.pack(side="left")
        self.model_box.bind("<<ComboboxSelected>>", self.on_model_change)
        self.model_box.bind("<Return>", self.on_model_change)

        self.out = scrolledtext.ScrolledText(root, wrap="word", font=("Microsoft YaHei", 10))
        self.out.pack(fill="both", expand=True, padx=8, pady=4)
        self.out.configure(state="disabled")

        btns = tk.Frame(root); btns.pack(fill="x", padx=8, pady=4)
        tk.Button(btns, text="📋 粘贴图片分析", command=self.paste_image).pack(side="left", padx=3)
        tk.Button(btns, text="🖼 上传图片分析", command=self.analyze_upload).pack(side="left", padx=3)
        tk.Button(btns, text="📊 载入局势",     command=self.advise_state).pack(side="left", padx=3)
        tk.Button(btns, text="🗺 全图资源分析", command=self.advise_map).pack(side="left", padx=3)

        bottom = tk.Frame(root); bottom.pack(fill="x", padx=8, pady=6)
        self.entry = tk.Entry(bottom, font=("Microsoft YaHei", 11))
        self.entry.pack(side="left", fill="x", expand=True, padx=(0, 6))
        self.entry.bind("<Return>", lambda e: self.send_text())
        self.entry.bind("<Control-v>", self.on_paste)
        self.entry.bind("<Control-V>", self.on_paste)
        tk.Button(bottom, text="发送", command=self.send_text).pack(side="left")

        self.busy = False
        try:
            with open(HISTORY_FILE, "a", encoding="utf-8") as f:
                f.write("=" * 50 + f"\n会话开始 {time.strftime('%Y-%m-%d %H:%M:%S')}\n" + "=" * 50 + "\n\n")
        except Exception:
            pass
        threading.Thread(target=tail_thread, daemon=True).start()
        self.poll_queue()
        self.log("系统",
                 f"顾问已启动，当前 AI 源：{MODEL}（右上角可切换）。\n"
                 "文字框命令标记：/s=附带局势  /m=附带全图资源  /sm=两者都带（可放句首、句中或句尾）。\n"
                 "不带前缀=纯对话。图片：打字说明想问什么(可留空)，Win+Shift+S 截图后 Ctrl+V 粘贴。")

    # ---------- 通用 ----------
    def on_model_change(self, event=None):
        global MODEL
        m = self.model_var.get().strip()
        if m:
            MODEL = m
            self.log("系统", f"已切换 AI 源为：{MODEL}")

    def log(self, who, text):
        self.out.configure(state="normal")
        self.out.insert("end", f"\n【{who}】\n{text}\n")
        self.out.see("end")
        self.out.configure(state="disabled")
        append_history(who, text)      # 同步落盘到 history.txt

    def poll_queue(self):
        try:
            while True:
                kind, payload = ui_queue.get_nowait()
                if kind == "status":
                    self.status.set(payload)
                elif kind == "reply":
                    self.log("顾问", payload)
                elif kind == "done":
                    self.busy = False               # 关键：无论成功失败都解除忙碌
        except queue.Empty:
            pass
        self.root.after(150, self.poll_queue)

    def _gather_note(self):
        st = self._get_state(); md = self._get_map()
        turn = st.get("turn") if st else "?"
        if md:
            return f"已收集局势：第{turn}回合 + 全图资源{len(md.get('resources', []))}个"
        return f"已收集局势：第{turn}回合（全图资源待5回合触发）"

    def _run(self, worker, label):
        """worker 必须返回回复文本。busy 在 finally 里一定会被解除。"""
        if self.busy:
            self.log("系统", "上一条还在处理中，请稍候…")
            return
        self.busy = True
        def wrapper():
            t0 = time.time()
            ui_queue.put(("status", f"⏳ 正在请求 {MODEL} …（{label}）"))
            try:
                text = worker()
            except Exception as e:
                text = f"[执行出错] {e}"
            dt = time.time() - t0
            ui_queue.put(("reply", text))
            ui_queue.put(("status", f"✅ 完成 · {label} · 用时 {dt:.1f}s · 模型 {MODEL}"))
            ui_queue.put(("done", None))
        threading.Thread(target=wrapper, daemon=True).start()

    def _take_entry(self):
        t = self.entry.get().strip(); self.entry.delete(0, "end"); return t
    def _get_state(self):
        with _lock: return _latest["state"]
    def _get_map(self):
        with _lock: return _map_data["data"]

    # ---------- 剪贴板 ----------
    def _clipboard_image(self):
        try:
            data = ImageGrab.grabclipboard()
        except Exception as e:
            self.log("系统", f"读取剪贴板失败：{e}（请确认 Pillow 版本较新，或改用“上传图片”）")
            return None
        if isinstance(data, Image.Image):
            return data
        if isinstance(data, list):
            for p in data:
                if isinstance(p, str) and os.path.splitext(p)[1].lower() in (
                        ".png", ".jpg", ".jpeg", ".bmp", ".webp"):
                    try: return Image.open(p)
                    except Exception: pass
        return None

    def on_paste(self, event):
        img = self._clipboard_image()
        if img is not None:
            self._start_image(img, "粘贴图片")
            return "break"          # 拦截默认文本粘贴
        return None                 # 没图 → 放行普通文本粘贴

    def paste_image(self):
        img = self._clipboard_image()
        if img is None:
            self.log("系统", "剪贴板里没有可识别的图片。先用 Win+Shift+S 截图，或复制图片文件，再试。")
            return
        self._start_image(img, "粘贴图片")

    def analyze_upload(self):
        path = filedialog.askopenfilename(title="选择图片",
            filetypes=[("图片", "*.png *.jpg *.jpeg *.bmp *.webp"), ("所有文件", "*.*")])
        if not path: return
        try:
            img = Image.open(path)
        except Exception as e:
            self.log("系统", f"打开图片失败：{e}"); return
        self._start_image(img, "上传图片")

    def _start_image(self, img, source_label):
        """主线程：先给即时反馈，再丢到 worker。"""
        text = self._take_entry()
        try:
            w, h = img.size
        except Exception:
            w = h = "?"
        self.log("你", f"（{source_label}{('：'+text) if text else ''}）")
        self.log("系统", f"已捕获图片 {w}×{h}。{self._gather_note()}，正在压缩并请求模型…")
        self._run(lambda im=img, t=text, s=source_label: self._image_worker(im, s, t), "图片分析")

    def _image_worker(self, img, source_label, user_text):
        st, md = self._get_state(), self._get_map()
        ui_queue.put(("status", "🖼 正在压缩图片…"))
        b64 = encode_image(img)
        ui_queue.put(("status", f"⏳ 图片已就绪，正在请求 {MODEL} …"))
        state_txt = _state_text(st, md)
        map_txt   = _map_summary_text(md) or "(暂无全图资源数据)"
        head = "这是当前游戏地图截图，附下方只读局势数据和全图资源扫描。\n"
        if user_text:
            body = ("请围绕我的问题/指令作答：「" + user_text + "」\n"
                    "充分结合图片中的地理信息、局势数据和全图资源，给出具体可执行结论；涉及位置时给坐标或方向。")
        else:
            body = ("我没有指定具体问题。请通读地图与数据，按优先级给出当前最该做的几件事；"
                    "若全图资源显示迷雾中有无主高价值资源，重点指出。")
        prompt = head + body + "\n\n【局势数据】\n" + state_txt + "\n\n" + map_txt
        content = [
            {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": b64}},
            {"type": "text",  "text": prompt},
        ]
        turn = st.get("turn") if st else "?"
        q = ("问题:" + user_text + " ") if user_text else "全局总览 "
        note = f"（{source_label}+第{turn}回合局势+全图资源 {q}）"
        return call_claude(content, history_note=note)

    # ---------- 文字 / 局势 / 全图 ----------
    def send_text(self):
        raw = self.entry.get().strip()
        if not raw: return
        self.entry.delete(0, "end")

        # 解析命令标记：/s 附带局势, /m 附带全图资源, /sm 两者都带；可放在句首、句中或句尾。
        want_state, want_map, cmd = _parse_context_markers(raw)

        # 无前缀 → 纯对话，保持原行为
        if not (want_state or want_map):
            self.log("你", raw)
            self._run(lambda: call_claude(raw), "对话")
            return

        # 组装要附带的数据
        st = self._get_state() if want_state else None
        md = self._get_map() if want_map else None
        tags = []
        if want_state: tags.append("局势" + (f"(第{st.get('turn')}回合)" if st else "(无数据)"))
        if want_map:   tags.append("全图资源" + (f"({len(md.get('resources', []))}个)" if md else "(无数据)"))
        self.log("你", (cmd if cmd else "(无具体命令)") + "  ［附带：" + " + ".join(tags) + "］")

        parts = []
        if want_state:
            parts.append("【局势数据】\n" + (_state_text(st, md) if st else "(暂无局势数据，mod 未就绪或未进对局)"))
        if want_map:
            parts.append(_map_summary_text(md) or "(暂无全图资源数据，全图扫描每5回合触发一次)")
        instruction = cmd if cmd else (
            "请基于附带的数据，给出当前最该做的几件事并按优先级排序；"
            + ("若全图资源显示迷雾中有无主高价值资源，重点指出。" if want_map else ""))
        payload = instruction + "\n\n" + "\n\n".join(parts)

        note_tags = ("局势" if want_state else "") + ("+全图" if want_map else "")
        note = f"（{note_tags} 数据已附带 · 命令: {cmd or '空'}）"
        label = "局势" + ("+全图" if want_map else "") if want_state else "全图资源"
        self._run(lambda: call_claude(payload, history_note=note), label)

    def advise_state(self):
        st = self._get_state()
        if st is None:
            self.log("系统", "还没收到游戏数据：确认 mod 已启用、已进入对局并推进了一个回合。"); return
        self.log("你", "（载入最新局势，请给发展路线与下一步）")
        self.log("系统", f"{self._gather_note()}，正在请求模型…")
        md = self._get_map()
        map_txt = _map_summary_text(md) or "(全图资源扫描尚未到达)"
        payload = ("【最新局势数据】\n" + _state_text(st, md) + "\n\n" + map_txt +
                   "\n\n请给出最契合该领袖与开局的发展路线，以及接下来这一步的具体行动。")
        note = f"（已发送第{st.get('turn')}回合局势+全图资源，要求发展路线）"
        self._run(lambda: call_claude(payload, note), "局势建议")

    def advise_map(self):
        md = self._get_map()
        if md is None:
            self.log("系统", "还没有全图资源数据。全图扫描每5回合触发一次，请推进几回合后再试。"); return
        st = self._get_state()
        self.log("你", "（全图资源专项分析）")
        self.log("系统", f"{self._gather_note()}，正在请求模型…")
        map_txt = _map_summary_text(md)
        state_txt = _state_text(st, md) if st else "(无局势数据)"
        payload = (map_txt + "\n\n【当前局势数据】\n" + state_txt +
                   "\n\n请专项分析：\n"
                   "1. 迷雾(v=D)和光雾(v=F)中有哪些无主高价值奢侈/战略资源，坐标在哪，优先抢哪些；\n"
                   "2. 哪些资源因科技未解锁(k=false)而游戏内不可见，解锁哪个科技后能揭示；\n"
                   "3. 综合开拓者位置、候选建城点、全图资源，给卡位路线优先级与扩张方向；\n"
                   "4. 部落村庄(goodyHuts)在哪、哪些最近且可见，建议派哪个单位按什么顺序去拾取；\n"
                   "5. 邻近城市(neighbors)是否在争夺某资源富集区，如何应对。")
        note = f"（全图资源专项分析 第{md.get('turn')}回合）"
        self._run(lambda: call_claude(payload, note), "全图资源分析")


if __name__ == "__main__":
    root = tk.Tk()
    AdvisorApp(root)
    root.mainloop()
