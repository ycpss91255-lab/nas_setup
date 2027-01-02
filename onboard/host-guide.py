#!/usr/bin/env python3
import argparse
import pathlib
import re
import sys

MISSING = "未確認"


def read_facts(path):
    facts = {}
    for line in path.read_text().splitlines():
        key, _, value = line.partition("\t")
        facts.setdefault(key, []).append(value)
    return facts


def one(facts, key):
    return facts.get(key, [""])[0]


def groups_of(facts, key):
    return [g for g in one(facts, key).split(",") if g]


def size(value):
    number = int(value)
    if number >= 10**12:
        return f"{number / 10**12:.1f} TB"
    return f"{number / 10**9:.0f} GB"


def disks(facts):
    out = []
    for line in facts.get("disk", []):
        name, length, rota, tran = (line.split("\t") + [""] * 4)[:4]
        if tran == "usb":
            continue
        if name.startswith("mmcblk"):
            kind = "SD／eMMC"
        elif rota == "1":
            kind = "HDD"
        else:
            kind = "NVMe SSD" if tran == "nvme" else "SSD"
        out.append(f"{kind} {size(length)}")
    return "、".join(out) or MISSING


def nvidia(facts):
    return facts.get("nvidia", []) + [g for g in facts.get("gpu", []) if "NVIDIA" in g]


def gpu(facts):
    cards = []
    for line in nvidia(facts):
        name, _, memory = line.partition(", ")
        found = re.match(r"(\d+) MiB", memory)
        if found:
            cards.append(f"{name}（{int(found[1]) / 1024:.0f} GiB）")
        elif name.startswith(("Orin", "NVIDIA GB")):
            cards.append(f"NVIDIA {name.removeprefix('NVIDIA ')}（和主記憶體共用）")
        else:
            cards.append(name)
    return "、".join(cards) or "無 NVIDIA GPU"


def cpu(facts):
    names = [re.sub(r"\((R|TM)\)| CPU| @.*", "", n).strip() for n in facts.get("cpu", [])]
    return f"{'＋'.join(names) or MISSING}（{one(facts, 'threads') or '?'} 執行緒）"


def user_mem(facts):
    value = one(facts, "user_mem")
    if value == "infinity":
        return "沒有上限"
    if value.isdigit():
        return f"{int(value) / 1024**3:.0f} GiB"
    return MISSING


def user_cpu(facts):
    value = one(facts, "user_cpu")
    if value == "infinity":
        return "沒有硬上限"
    return value or MISSING


def kib_gib(value):
    return f"{int(value[:-2]) / 1024**2:.0f} GiB" if value.endswith("Ki") else value


def cores(value):
    if value.endswith("m"):
        return f"{int(value[:-1]) / 1000:g}"
    return value


def ci_status(facts, node):
    role = one(facts, "k3s")
    if not role:
        return MISSING
    if role == "none":
        return "不接 CI"
    if node is None:
        return f"叢集成員，狀態{MISSING}"
    if node["ready"] != "True":
        return "叢集成員，目前離線"
    if node["unsched"] == "true":
        return "暫停接 CI"
    if "nvidia.com/gpu" in node["taints"]:
        return "接 CI（只接 GPU 工作）"
    if "ci.cluster/pool" in node["taints"]:
        return "接 CI（只接指定類別的工作）"
    return "接 CI"


def ci_share(node):
    if node is None or node["unsched"] == "true" or node["ready"] != "True":
        return "—"
    return f"{cores(node['cpu'])} 核、{kib_gib(node['mem'])}"


def ports(facts):
    value = one(facts, "ports")
    if value == "open":
        return "目前沒有限制"
    if re.fullmatch(r"[\d,-]+", value):
        return f"使用者服務只開放 {value}"
    if value:
        return f"有防火牆規則（{value}）"
    return MISSING


def table(head, rows):
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    lines += ["| " + " | ".join(str(c).replace("|", "／") for c in row) + " |" for row in rows]
    return "\n".join(lines)


def anchor(title):
    return re.sub(r"[^\w\- ]", "", title.strip().lower()).replace(" ", "-")


def document(title, intro, sections):
    lines = [f"# {title}", "", intro, "", "## 大綱", ""]
    for heading, subs in sections:
        lines.append(f"- [{heading}](#{anchor(heading)})")
        lines += [f"  - [{sub}](#{anchor(sub)})" for sub, _ in subs]
    for heading, subs in sections:
        lines += ["", f"## {heading}"]
        for sub, body in subs:
            lines += ["", f"### {sub}", "", body]
    return "\n".join(lines) + "\n"


def code(*commands):
    return "```bash\n" + "\n".join(commands) + "\n```"


def purpose_table(names, facts, uses, extra=()):
    head = ["主機", "用途", *[title for title, _ in extra]]
    return table(head, [[n, uses.get(n, MISSING), *[value(facts.get(n)) for _, value in extra]] for n in names])


def machine_table(names, facts):
    rows = []
    for name in names:
        f = facts[name]
        rows.append([name, cpu(f), f"{one(f, 'mem_gib') or '?'} GiB",
                     gpu(f), disks(f)])
    return table(["主機", "CPU", "記憶體", "GPU", "本機磁碟"], rows)


def resource_table(names, facts, nodes):
    rows = [[n, user_mem(facts[n]), user_cpu(facts[n]), ci_status(facts[n], nodes.get(n)),
             ci_share(nodes.get(n))] for n in names]
    return table(["主機", "使用者記憶體上限", "使用者 CPU 上限", "CI", "CI 最多可排用量"], rows)


def dates(names, facts):
    found = sorted({one(facts[n], "date") for n in names if one(facts[n], "date")})
    if not found:
        return MISSING
    return found[0] if len(found) == 1 else f"{found[0]}～{found[-1]}"


def link_groups(facts, share):
    return [g for f, _, g in (line.partition("\t") for line in facts.get("linkgroup", [])) if f == share]


def links(names, facts, group=None):
    rows = {}
    for name in names:
        for line in facts[name].get("link", []):
            kind, share, link = line.split("\t")
            limited = link_groups(facts[name], share) if kind == "shared" else []
            if group and limited and group not in limited:
                continue
            who = "只有自己" if kind == "personal" else "依 NAS 權限"
            if limited and not group:
                who = f"只建給 {'、'.join(limited)}"
            rows.setdefault((kind, share, link, who), []).append(name)
    return [[f"`~/{link}`", share, who, "全部" if len(hosts) == len(names) else "、".join(hosts)]
            for (kind, share, link, who), hosts in sorted(rows.items())]


def start_here(label):
    return table(["要做什麼", "NAS 上的說明"], [
        ["第一次拿到帳號：改密碼、兩步驟驗證", "`lab-info/新人資料/README.md`"],
        ["裝置連 Wi-Fi", "`lab-info/新人資料/wifi/README.md`"],
        ["設定 SSH key（免打密碼）", f"`lab-info/ssh/{label}/`"],
        ["看機器狀態（Zabbix）、安裝網頁憑證", "`lab-info/zabbix/`"],
        ["資料夾、docker、GPU 的完整用法和限制", "GitHub `nas_setup` 的 `USAGE.md`"],
    ]) + "\n\n- 在 NAS 網頁的 File Station 開啟。只能在實驗室網路裡連。"


def account(group, names, facts):
    sudo = [n for n in names if group in groups_of(facts[n], "sudo")]
    login = ("- NAS、主機、Wi-Fi 用同一組帳號密碼。\n"
             "- 改密碼在 NAS 網頁：右上角帳號 → 登入與安全性 → 密碼。主機上的 `passwd` 不能改。改完要更新裝置上存的 Wi-Fi 密碼。\n"
             "- 短時間密碼打錯多次，那台裝置會被暫時封鎖。忘記密碼不要一直試，找管理員重設。")
    rights = (f"- 能用 sudo 的主機：{'、'.join(sudo) or '沒有'}。\n"
              "- 能登入哪些主機、能不能 sudo，由所屬群組決定，在主機上用 `id` 看自己的群組。\n"
              "- 群組有變動，下次登入生效。需要裝系統套件或加權限找管理員。")
    offline = ("主機連不到 NAS 時，之前在**那台**、連得到 NAS 時登入過才進得去，期限 30 天，離線登入不會延長。\n\n"
               "- 用密碼登入：從上次在那台**用密碼**登入起算。\n"
               "- 用 SSH key 登入：從上次在那台用密碼或 key 登入起算（取較新的）。\n"
               "- 沒在那台登入過的人，要等 NAS 恢復。")
    return [("帳號與密碼", login), ("權限與 sudo", rights), ("NAS 斷線時登入", offline)]


GPU_NAMING = ("多張 GPU 的命名規範是 `x86-gpu-<每張最低記憶體 GB>-<張數>`，例如 `x86-gpu-16-2`。"
              "張數兩張以上才寫，多卡一定要寫記憶體；單卡是 `x86-gpu-16`，不挑記憶體是 `x86-gpu`。\n\n"
              "- 多卡**未啟用**：目前沒有兩張卡的機器，沒有實測。\n"
              "- 不挑記憶體的 `x86-gpu` 目前沒有開，用上表列出的名稱。")


def limit_note(names, facts):
    auto = [n for n in names if one(facts[n], "limit_auto") == "enabled"]
    if not auto:
        return "CI 下線時自動解除、上線時套回**尚未生效**。"
    return f"{'、'.join(auto)}：CI 下線後自動解除上限（有工作時等跑完），上線後套回。其他主機在收集當天還不會自動變動。"


def labels(runners, every=False):
    rows = [r for r in runners if every or (len(r) > 2 and r[2].isdigit() and int(r[2]))]
    if not rows:
        return MISSING
    return table(["runner 名稱", "同時最多幾個工作"], [[r[0], r[2]] for r in rows])


def ci_labels(runners):
    return ("GitHub workflow 的 `runs-on` 寫下表的一個名稱。`cpu-N` 的 N 是核數（每核 4 GB 記憶體），"
            "`gpu-N` 的 N 是 GPU 記憶體最低 GB。數字是收集當天的設定。\n\n"
            + code("runs-on: x86-cpu-2") + "\n\n" + labels(runners) + "\n\n" + GPU_NAMING)


def own_logs():
    return ("一般帳號讀不到系統紀錄，`journalctl` 和 `dmesg` 看不到內容，要查請找管理員。\n\n"
            "自己的容器：\n\n" + code("docker ps -a", "docker logs --tail 100 <容器>", "docker compose logs --tail 100")
            + "\n\n自己的程式，啟動時把輸出寫到檔案：\n\n"
            + code("nohup python3 train.py > train.log 2>&1 &", "tail -f train.log"))


def user_doc(label, group, names, facts, nodes, runners, domain, port_note, uses):
    limits = (resource_table(names, facts, nodes) + "\n\n"
              "- 記憶體上限是**那台主機上所有登入者加起來**的用量，不是每人一份。超過時自己的程式可能被結束。\n"
              "- CPU 沒有硬上限時，和 CI 依權重分配，CI 忙碌時可能變慢。\n"
              f"- 上限是替 CI 保留資源。{limit_note(names, facts)}\n"
              "- CI 欄位是收集當天的狀態，會隨管理員調整。")
    ranges = sorted({one(facts[n], "ports") for n in names
                     if re.fullmatch(r"[\d,-]+", one(facts[n], "ports"))})
    port_text = port_note + "\n\n" if port_note else ""
    if ranges:
        port_text += (f"**自己開的服務要用 {'、'.join(ranges)}（下表的主機）。開在其他 TCP port，從別台電腦連不到（系統服務和管理員開的例外除外）。**\n\n"
                      "例如用 docker 開網頁服務，主機這邊的 port 也要在範圍內：\n\n"
                      + code(f"docker run -d -p {ranges[0].split('-')[0]}:80 nginx") + "\n\n")
    port_text += (table(["主機", "對外 port"], [[n, ports(facts[n])] for n in names])
                  + "\n\n- 自己開的服務，實驗室網路裡的其他人可能連得到，請自己加上驗證。\n"
                    "- 自己的 docker 在主機這邊不能用 1024 以下的 port。")
    for name in names:
        if one(facts[name], "udp_open"):
            port_text += f"\n- {name} 是相容模式，UDP {one(facts[name], 'udp_open')} 擋不住。"
    folder = (table(["路徑", "NAS 資料夾", "誰能用", "哪幾台"], links(names, facts, group))
              + "\n\n- 這些是 NAS 上的資料夾，每台看到同一份。\n"
                "- 家目錄其他位置只存在那一台，主機重灌會消失。")
    connect = ("只能在實驗室網路裡連線，帳號密碼是自己的 LDAP 帳號。\n\n"
               + code(f"ssh <帳號>@<主機名稱>.{domain}")
               + f"\n\n- 免密碼登入的設定看 NAS 的 `lab-info/ssh/{label}/`。")
    docker_hosts = [n for n in names if one(facts[n], "rootless") == "yes"]
    docker = (f"- 有自己的 docker（rootless，不用 sudo）：{'、'.join(docker_hosts) or '沒有'}。\n"
              "- 系統的 docker 連不上，是正常的。\n\n"
              + code("docker run --rm hello-world")
              + "\n\n清理建置快取和沒有名稱、也沒在用的映像：\n\n" + code("docker-clean"))
    usage = [("連線", connect), ("docker", docker)]
    gpu_hosts = [n for n in names if nvidia(facts[n])]
    if gpu_hosts:
        x86 = [n for n in gpu_hosts if one(facts[n], "arch") == "x86_64"]
        arm = [n for n in gpu_hosts if n not in x86]
        ready = [n for n in x86 if one(facts[n], "cdi") == "yes"]
        text = f"有 NVIDIA GPU 的主機：{'、'.join(gpu_hosts)}。GPU 沒有分配給個人，用之前先看有沒有人在用。\n\n"
        if x86:
            text += code("nvidia-smi")
        if ready:
            text += f"\n\n在容器裡使用 GPU（{'、'.join(ready)}）：\n\n"
            text += code("docker run --rm --device nvidia.com/gpu=all ubuntu:24.04 nvidia-smi -L")
        if arm:
            text += (f"\n\n- {'、'.join(arm)} 是 ARM 架構，x86 的映像檔不能直接用。"
                     "GPU 在容器裡的用法先問管理員。")
        usage.append(("GPU", text))
    usage.append(("CI runner", ci_labels(runners)))
    usage.append(("查紀錄", own_logs()))
    usage.append(("外接設備", "在容器裡使用 USB、相機、序列埠**尚未開放**。有需要先找管理員。"))
    usage.append(("找管理員", "- 開帳號、改權限、忘記密碼、裝系統套件。\n"
                              "- 新裝置要連 Wi-Fi 或有線網路。\n"
                              "- 要從公司連入（平常不開放）。\n"
                              "- NAS 上的個人與共用資料沒有另外備份，重要資料自己留一份。"))
    sections = [
        ("從這裡開始", [("其他說明在哪裡", start_here(label))]),
        ("帳號", account(group, names, facts)),
        ("主機", [("你可以登入的主機", purpose_table(names, facts, uses, [("作業系統", lambda f: one(f, "os") or MISSING)])
                 + "\n\n" + machine_table(names, facts)),
                ("資源和 CI", limits), ("連接埠限制", port_text), ("資料夾", folder)]),
        ("可以做的事", usage),
    ]
    intro = f"給 `{label}` 群組的使用者。內容依 {dates(names, facts)} 各主機的實際設定產生。"
    return document("實驗室主機使用說明", intro, sections)


def admin_doc(every, facts, nodes, runners, domain, mapping, admin_code, port_note, uses):
    names = [n for n in every if n in facts]
    missing = [n for n in every if n not in facts]
    rows = [[n, cpu(facts[n]), f"{one(facts[n], 'mem_gib')} GiB", gpu(facts[n]), disks(facts[n])] for n in names]
    rows += [[n] + [MISSING] * 4 for n in missing]
    inventory = table(["主機", "CPU", "記憶體", "GPU", "本機磁碟"], rows)
    columns = [(title, lambda f, key=key: one(f, key) if f else MISSING)
               for title, key in (("機型", "model"), ("作業系統", "os"), ("資料日期", "date"))]
    inventory += "\n\n" + purpose_table(every, facts, uses, columns)
    inventory += f"\n\n完整名稱是 `<主機>.{domain}`。「{MISSING}」是收集時連不上或不在納管範圍。"
    login = table(["主機", "可登入群組", "sudo 群組"],
                  [[n, "、".join(groups_of(facts[n], "allow")), "、".join(groups_of(facts[n], "sudo")) or "無"]
                   for n in names])
    mapping_rows = table(["群組", "說明資料夾", "可登入主機數"],
                         [[g, c, sum(g in groups_of(facts[n], "allow") for n in names)] for c, g in mapping])
    mapping_rows += (f"\n\n- `{admin_code}` 資料夾只有管理群組和 NAS 管理員讀得到。其他資料夾只有對應群組和 NAS 管理員讀得到。\n"
                     "- File Station 看得到資料夾名稱，但打不開沒有權限的資料夾。")
    weights = table(["主機", "user.slice CPUWeight", "k3s 角色", "節點 taint"],
                    [[n, one(facts[n], "user_weight"), one(facts[n], "k3s"),
                      nodes[n]["taints"] if n in nodes else "—"] for n in names])
    ci = resource_table(names, facts, nodes) + "\n\n" + weights
    ci += "\n\n- 使用者上限是 `user.slice` 整體的上限，系統 docker 的容器不在裡面。"
    classes = (table(["runner 類別", "最少", "最多"], runners) if runners else MISSING) + "\n\n" + GPU_NAMING
    services = table(["主機", "對外 port", "系統 docker", "個人 docker", "自動升級", "docker 定期清理", "開機目標"],
                     [[n, ports(facts[n]), one(facts[n], "docker_system"), one(facts[n], "rootless"),
                       {"0": "停用", "1": "啟用"}.get(one(facts[n], "auto_upgrade"), MISSING),
                       one(facts[n], "docker_gc") or "無", one(facts[n], "target")] for n in names])
    folder = table(["路徑", "NAS 資料夾", "誰能用", "哪幾台"], links(names, facts))
    ldap = "bash ldap/ldap-user.sh --nas <NAS> --domain <LDAP 網域>"
    accounts = ("在管理用電腦的 `nas_setup` repo 根目錄執行，參數看 `--help`。\n\n"
                + code(f"{ldap} list",
                       f"{ldap} add --user <帳號> --group <群組>",
                       f"{ldap} group-add --group <群組> --user <帳號>",
                       f"{ldap} group-del --group <群組> --user <帳號>",
                       f"{ldap} del --user <帳號>"))
    sync = "bash onboard/access-sync.sh"
    tables = "--csv <權限表> --roles <角色表> --sudo-pw-file <密碼檔>"
    access = ("權限表是正本。先比對，再用 `--dry-run` 預覽，最後套用。\n\n"
              + code(f"{sync} check {tables}",
                     f"{sync} apply {tables} --hosts <主機> --dry-run",
                     f"{sync} apply {tables} --hosts <主機>"))
    onboard = ("看 `onboard/README.md`「一個指令上線」。\n\n"
               + code("bash onboard/new-host.sh --class <類別> --login <安裝帳號> <名稱> <MAC> --dry-run",
                      "bash onboard/new-host.sh --class <類別> --login <安裝帳號> <名稱> <MAC>"))
    drain = ("下線只擋新的工作，執行中的跑完。**腳本目前在管理工作站的 `ci_cluster` 本機分支，尚未推送**，"
             "要用含固定分配模式的分支（舊分支讀不懂設定檔）。手冊是 `doc/host-state.md`。沒加 `--run` 只預覽。\n\n"
             + code("script/deploy-cluster.sh status",
                    "script/deploy-cluster.sh offline <主機> --reason \"維修\" --run",
                    "script/deploy-cluster.sh online <主機> --run")
             + f"\n\n使用者上限：{limit_note(names, facts)}\n\n"
               "- `online` 時使用者用量超過上限九成會拒絕，主機維持下線。\n"
               "- 不要用 `reserve --default` 暫時解除：它會移除該台的設定，上線後不會套回。\n"
               "- 只停 k3s 服務不算下線，上限不會解除。")
    welcome = ("1. 建帳號時 LDAP 有填信箱，歡迎信會自動寄出（NAS 上的 `welcome-mail` 服務）。"
               "補寄見 `welcome-mail/README.md`「手動寄信」，先加 `--dry-run`。\n"
               "2. 帳號加入 Wi-Fi 群組，否則連不上：\n\n"
               + code("bash ldap/ldap-user.sh --nas <NAS> --domain <LDAP 網域> group-add --group \"<Wi-Fi 群組>\" --user <帳號>")
               + "\n\n3. 取得裝置的 Wi-Fi MAC 後加進白名單（第一次使用先照 `radius/README.md` 設定）：\n\n"
               + code("bash radius/wifi-allow.sh add <MAC> \"<裝置名稱>\" <帳號>"))
    network = ("主機的固定 IP 與名稱由 NAS 管理，主機本身不設固定 IP。在接實驗室網段的管理電腦執行，"
               "說明見 `network/add-host.md`。\n\n"
               + code("bash network/add-host.sh add <名稱> <MAC> --dry-run",
                      "bash network/add-host.sh add <名稱> <MAC>"))
    logs = ("- 主機紀錄集中在 NAS：NAS 網頁的 Syslog 伺服器 → Syslog 檢視器；或 SSH 到 NAS 看下面的檔案。說明見 `syslog/README.md`。\n"
            "- 舊檔名是 `messages_日期`，不會自動刪除。\n\n"
            + code("grep <主機名稱> /share/syslog/messages", "grep <帳號> /share/syslog/messages")
            + "\n\n- 告警信：SSH 或 sudo 在 10 分鐘內連續失敗 3 次（`login-watch/README.md`）；"
              "主機連得到但 120 分鐘沒有紀錄（`syslog-watch/README.md`）。\n"
              "- 主機下線與狀態看 Zabbix。")
    field = ("帶到場域、長時間連不到 NAS 的主機。上線用 `--class field`：LDAP 帳號離線登入不過期（見 `ldap/README.md`「場域主機:離線不過期」）。"
             "帶出去前，要用的人在連得到 NAS 時先用**密碼**登入一次（只用 SSH key 登入，離線時不能用密碼登入和 sudo）；有連接埠限制的主機另外解除。目前沒有任何主機標為場域。\n\n"
             "以下**尚未生效**（#371，腳本未合併）：`--field` 旗標，以及另外兩個本機帳號。\n\n"
             + table(["用途", "帳號", "權限", "SSH"], [
                 ["正式部署", "本機帳號，場域主機共用", "沒有 sudo，rootless docker，開機自動啟動", "只收 key"],
                 ["管理", "本機帳號，上線時指定名稱", "sudo", "只收專用 key"]])
             + "\n\n沒測到：Jetson 實機、部署帳號在 rootless docker 裡用 GPU、整套遠端上線。")
    revoke = ("要立刻停掉某人的使用，**先移出群組，不要先刪帳號**。移出群組只擋之後的登入，已開著的 SSH、程式和容器要逐台結束；"
              "離線主機在期限內仍可用舊密碼或 key 登入。完整步驟照 `lab_resource` 的 `admin/ldap/emergency-revoke.md`。\n\n"
              + code("bash ldap/ldap-user.sh --nas <NAS> --domain <LDAP 網域> group-del --group <群組> --user <帳號>"))
    backup = ("- NAS 的系統設定、LDAP、憑證、密碼檔和各服務設定每天加密備份到 USB。\n"
              "- **不備份**使用者家目錄、共用資料夾、Syslog 內容、監控歷史資料。\n"
              "- 檢查與還原見 `backup/README.md`。")
    publish = ("主機或權限有變動後重跑。先預覽再發佈。\n\n"
               + code("bash onboard/host-guide.sh run --config <設定檔> --dry-run",
                      "bash onboard/host-guide.sh run --config <設定檔>"))
    port_help = (port_note + "\n\n" if port_note else "") + "範圍設定、解除和開例外看 `port-policy/README.md`。"
    emergency = ("- 每台有本機管理帳號，只在 LDAP 故障、移除主機或重新上線時使用，平常用自己的管理帳號。\n"
                 "- 用法看 `onboard/LAB-ADMIN.md`。")
    sections = [
        ("主機", [("清單與配置", inventory), ("資源和 CI", ci), ("CI runner 類別", classes),
                ("服務與限制", services), ("NAS 資料夾", folder)]),
        ("權限", [("登入與 sudo", login), ("群組與說明資料夾", mapping_rows)]),
        ("管理者操作", [("帳號與群組", accounts), ("新人開通", welcome), ("登入權限", access), ("新主機上線", onboard),
                   ("網路", network), ("連接埠限制", port_help), ("暫停或恢復接 CI", drain), ("紀錄與告警", logs),
                   ("場域主機", field), ("緊急處理", revoke + "\n\n" + emergency), ("備份", backup),
                   ("更新這份說明", publish)]),
    ]
    intro = (f"只給管理群組。主機資料依 {dates(names, facts)} 各主機的實際設定產生。文中的檔案路徑在 `nas_setup` repo。"
             "一般使用者看到的內容在各群組的說明資料夾。")
    return document("實驗室主機管理說明", intro, sections)


def main():
    parser = argparse.ArgumentParser()
    for name in ("hosts", "map", "facts", "domain", "out"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--admin-code", default="admin")
    parser.add_argument("--port-note", default="")
    parser.add_argument("--purpose", default="")
    args = parser.parse_args()
    mapping = [tuple(line.split("=", 1)) for line in pathlib.Path(args.map).read_text().splitlines() if line]
    bad = [e for e in mapping if len(e) != 2 or not re.fullmatch(r"[a-z0-9-]+", e[0])]
    if bad:
        sys.exit(f"錯誤:對照檔格式不對:{bad[0][0]}")
    every = [line.split()[0] for line in pathlib.Path(args.hosts).read_text().splitlines()
             if line.strip() and not line.startswith("#")]
    store = pathlib.Path(args.facts)
    facts = {n: read_facts(store / n) for n in every if (store / n).is_file()}
    nodes, runners = {}, []
    uses = {}
    if args.purpose:
        uses = dict(line.split("\t", 1) for line in pathlib.Path(args.purpose).read_text().splitlines() if "\t" in line)
    if (store / "_cluster").is_file():
        for line in (store / "_cluster").read_text().splitlines():
            kind, *rest = line.split("\t")
            if kind == "node":
                name, ready, cpus, mem, unsched, taints = (rest + [""] * 6)[:6]
                nodes[name] = {"ready": ready, "cpu": cpus, "mem": mem, "unsched": unsched, "taints": taints}
            elif kind == "runner":
                runners.append(rest)
    docs = {}
    for label, group in mapping:
        if label == args.admin_code:
            docs[label] = admin_doc(every, facts, nodes, runners, args.domain, mapping, args.admin_code, args.port_note, uses)
            continue
        names = [n for n in every if n in facts and group in groups_of(facts[n], "allow")]
        if not names:
            docs[label] = f"# 實驗室主機使用說明\n\n`{label}` 群組目前沒有可以登入的主機。\n"
            continue
        docs[label] = user_doc(label, group, names, facts, nodes, runners, args.domain, args.port_note, uses)
    for label, text in docs.items():
        target = pathlib.Path(args.out) / label
        target.mkdir(parents=True, exist_ok=True)
        (target / "README.md").write_text(text)


main()
