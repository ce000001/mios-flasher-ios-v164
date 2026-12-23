#!/usr/bin/env python3
"""Apply an upstream miosflasher release to the iOS project sources.

Usage:
  apply_upstream.py <old_assets_dir> <new_assets_dir> <old_tag> <new_tag> \
                    <validator_output.txt> <release_notes.md>

The script assumes protocol-level parity has already been verified by
sync_upstream.sh (only MainActivity constants / copy changed).
It only rewrites constants, version strings, hashes, tests, CI workflow and
documentation; firmware / theme binaries are never committed.
"""
import datetime
import hashlib
import io
import os
import re
import sys

old_assets, new_assets, old_tag, new_tag, validator_out, notes_md = sys.argv[1:7]
old_ver = old_tag.lstrip("v")
new_ver = new_tag.lstrip("v")

FW = "mios-tft.bin"
STOCK = "Stock_TFT_2.5.15_FullAB_Rollback.bin"
THEMES = {"xiaomi_os": "xiaomi_os.ntm", "eva_system01": "eva_system01.ntm", "bmw_id8": "bmw_id8.ntm", "ktm_track_big": "ktm_track_big.ntm"}


def asset_stats(folder):
    out = {}
    for name in os.listdir(folder):
        p = os.path.join(folder, name)
        if not os.path.isfile(p):
            continue
        data = open(p, "rb").read()
        out[name] = {"size": len(data), "sha": hashlib.sha256(data).hexdigest()}
    return out


old_stats = asset_stats(old_assets)
new_stats = asset_stats(new_assets)


def require(name):
    if name not in new_stats:
        sys.exit(f"missing asset {name} in new APK")
    return new_stats[name]


def parse_validator(text):
    fw = None
    themes = {}
    parts = {}
    for line in text.splitlines():
        tokens = line.split()
        if not tokens:
            continue
        kv = dict(p.split("=", 1) for p in tokens[1:] if "=" in p)
        if tokens[0] == "FW":
            fw = kv
        elif tokens[0] == "PART":
            parts[kv["name"]] = {"size": int(kv["size"]), "md5": kv.get("md5", "")}
        elif tokens[0] == "THEME":
            themes[kv["slug"]] = {
                "total": int(kv["total"]),
                "crc": int(kv["crc"]),
                "flags": int(kv["flags"]),
                "title": kv.get("title", kv["slug"]),
            }
    if fw is None:
        sys.exit("validator output has no FW line")
    return fw, themes, parts


fw_info, theme_info, part_info = parse_validator(io.open(validator_out, encoding="utf-8").read())

# --- release notes summary -------------------------------------------------
def summarize(md_text, limit=200):
    raw = io.open(md_text, encoding="utf-8").read() if os.path.exists(md_text) else ""
    lines = []
    for ln in raw.splitlines():
        t = ln.strip()
        if not t or t.startswith("#") or t.startswith("```"):
            continue
        t = re.sub(r"^[-*+]\s*", "", t)
        t = re.sub(r"^\d+\.\s*", "", t)
        t = re.sub(r"[*`>|]", "", t).strip()
        if not t:
            continue
        t = re.sub(r"^mios-tft\s*&\s*miosflasher\s*v?[0-9.]+\s*", "", t, flags=re.I).strip()
        t = re.sub(r"^本次更新\s*[（(]?\s*v?[0-9.]+\s*[)）]?\s*", "", t).strip()
        if not t or re.match(r"^v?[0-9.]+$", t):
            continue
        lines.append(t)
        if len("；".join(lines)) >= limit:
            break
    t = "；".join(lines)
    t = re.sub(r"\s+", " ", t).strip()
    if len(t) > limit:
        t = t[:limit].rstrip() + "…"
    t = t.replace('"', "'")
    return t or "协议层零改动，仅内置资源与文案更新"


summary = summarize(notes_md)


def rw(path, fn):
    s = io.open(path, encoding="utf-8").read()
    s2 = fn(s)
    if s2 == s:
        print(f"WARN: no change applied to {path}")
    io.open(path, "w", encoding="utf-8").write(s2)
    print(f"updated {path}")


# --- App/AppModel.swift ----------------------------------------------------
def patch_appmodel(s):
    mios = require(FW)
    stock = require(STOCK)
    s, n1 = re.subn(
        r'(resourceName: "mios-tft",\s*\n\s*expectedSize: )[\d_]+(,\s*\n\s*expectedSha256: ")[0-9a-f]{64}(")',
        lambda m: f"{m.group(1)}{mios['size']:_}{m.group(2)}{mios['sha']}{m.group(3)}",
        s,
    )
    s, n2 = re.subn(
        r'(resourceName: "Stock_TFT_2\.5\.15_FullAB_Rollback",\s*\n\s*expectedSize: )[\d_]+(,\s*\n\s*expectedSha256: ")[0-9a-f]{64}(")',
        lambda m: f"{m.group(1)}{stock['size']:_}{m.group(2)}{stock['sha']}{m.group(3)}",
        s,
    )
    if n1 != 1 or n2 != 1:
        sys.exit(f"AppModel asset regex failed (mios={n1}, stock={n2})")
    s = s.replace(f"v{old_ver}", f"v{new_ver}")
    return s


rw("App/AppModel.swift", patch_appmodel)


# --- App/Views/ContentView.swift -------------------------------------------
def patch_contentview(s):
    s, n1 = re.subn(
        r'^(\s*)Text\("· 本版支持 mios-tft v[^"]*"\)',
        lambda m: f'{m.group(1)}Text("· 本版支持 mios-tft v{new_ver}：{summary}，向后兼容旧主题")',
        s,
        flags=re.M,
    )
    if n1 != 1:
        sys.exit(f"ContentView support-note regex matched {n1} times")
    s = s.replace(f"v{old_ver}", f"v{new_ver}")
    return s


rw("App/Views/ContentView.swift", patch_contentview)


# --- project.yml -----------------------------------------------------------
def patch_project(s):
    s, n1 = re.subn(r'MARKETING_VERSION: "[^"]+"', f'MARKETING_VERSION: "{new_ver}"', s)
    m = re.search(r'CURRENT_PROJECT_VERSION: "(\d+)"', s)
    if n1 != 1 or not m:
        sys.exit("project.yml version regex failed")
    new_build = int(m.group(1)) + 1
    s = re.sub(r'CURRENT_PROJECT_VERSION: "\d+"', f'CURRENT_PROJECT_VERSION: "{new_build}"', s)
    globals()["NEW_BUILD"] = new_build
    return s


rw("project.yml", patch_project)
new_build = globals().get("NEW_BUILD", "?")


# --- .github/workflows/build-ipa.yml --------------------------------------
def patch_workflow(s):
    s = s.replace(old_ver, new_ver)
    m = re.search(r"^([ \t]*)cat > /tmp/asset\.sha256 <<'SUMS'\r?\n(.*?)\r?\n[ \t]*SUMS[ \t]*\r?\n", s, flags=re.S | re.M)
    if not m:
        sys.exit("workflow SUMS heredoc not found")
    base = m.group(1)
    line_indent = base
    ordered = [FW, STOCK] + [n for n in sorted(new_stats) if n.endswith(".ntm")]
    lines = []
    for name in ordered:
        if name not in new_stats:
            continue
        lines.append(f"{line_indent}{new_stats[name]['sha']}  App/Resources/{name}")
    block = f"{base}cat > /tmp/asset.sha256 <<'SUMS'\n" + "\n".join(lines) + f"\n{base}SUMS\n"
    return s[:m.start()] + block + s[m.end():]


rw(".github/workflows/build-ipa.yml", patch_workflow)


# --- Tests -----------------------------------------------------------------
def patch_tests(s):
    fw_size = int(fw_info["size"])
    s, n1 = re.subn(
        r"(XCTAssertEqual\(firmware\.count, )[\d_]+(\))",
        lambda m: f"{m.group(1)}{fw_size:_}{m.group(2)}",
        s,
    )
    s, n2 = re.subn(
        r'(XCTAssertEqual\(Hex\.encode\(info\.md5\), ")[0-9a-f]{32}("\))',
        lambda m: f'{m.group(1)}{fw_info["md5"]}{m.group(2)}',
        s,
    )
    if n1 != 1 or n2 != 1:
        sys.exit(f"firmware test regex failed (count={n1}, md5={n2})")

    def patch_part(m):
        name = m.group(2)
        if name not in part_info:
            return m.group(0)
        return f"{m.group(1)}{part_info[name]['size']:_}{m.group(3)}"

    s = re.sub(
        r'(let \w+Part = info\.partitions\.first \{ \$0\.name == "([^"]+)" \}\s*\n\s*XCTAssertEqual\(\w+\?\.size, )[\d_]+(\))',
        patch_part,
        s,
    )

    def patch_block(text, func_name, slug):
        if slug not in theme_info:
            return text
        start = text.find(f"func {func_name}(")
        if start < 0:
            sys.exit(f"test block {func_name} not found")
        end = text.find("\n    }", start)
        block = text[start:end]
        total = theme_info[slug]["total"]
        crc = theme_info[slug]["crc"]
        crc_fmt = f"0x{crc >> 16:04X}_{crc & 0xFFFF:04X}"
        block, a = re.subn(r"XCTAssertEqual\(package\.totalBytes, [\d_]+\)",
                           f"XCTAssertEqual(package.totalBytes, {total:_})", block)
        block, b = re.subn(r"XCTAssertEqual\(package\.fullCrc32, 0x[0-9A-Fa-f_]+\)",
                           f"XCTAssertEqual(package.fullCrc32, {crc_fmt})", block)
        if a != 1 or b != 1:
            sys.exit(f"theme test regex failed in {func_name} (total={a}, crc={b})")
        return text[:start] + block + text[end:]

    s = patch_block(s, "testThemePackageValidation", "eva_system01")
    s = patch_block(s, "testBMWId8ThemePackageValidation", "bmw_id8")
    s = patch_block(s, "testKTMThemePackageValidation", "ktm_track_big")
    if "testXiaomiOSThemePackageValidation" in s:
        s = patch_block(s, "testXiaomiOSThemePackageValidation", "xiaomi_os")
    return s


rw("Packages/MiOSFlasherCore/Tests/MiOSFlasherCoreTests/PackageValidationTests.swift", patch_tests)


# --- README.md -------------------------------------------------------------
def fmt_asset_row(label, name):
    o = old_stats.get(name)
    n = new_stats.get(name)
    if not n:
        return None
    old_cell = f"{o['size']:,} B / `{o['sha'][:8]}…`" if o else "—"
    if o and o["sha"] == n["sha"]:
        new_cell = "未变"
    else:
        new_cell = f"**{n['size']:,} B / `{n['sha'][:8]}…`**"
    return f"| `{label}` | {old_cell} | {new_cell} |"


def patch_readme(s):
    s = s.replace(f"miosflasher_v{old_ver}.apk", f"miosflasher_v{new_ver}.apk")
    s = s.replace(f"上游 v{old_ver} Release", f"上游 v{new_ver} Release")
    s = s.replace(f"上游仓库已到 v{old_ver}", f"上游仓库已到 v{new_ver}")
    s = s.replace(f"本仓库已按此流程对齐到 **v{old_ver}**", f"本仓库已按此流程对齐到 **v{new_ver}**")
    s = re.sub(r"(同步分支[^\n]*?)（build \d+）", lambda m: f"{m.group(1)}（build {new_build}）", s)

    date = (datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8)))).strftime("%Y-%m-%d")
    rows = [
        fmt_asset_row("mios-tft.bin", FW),
        fmt_asset_row("xiaomi_os.ntm", "xiaomi_os.ntm"),
        fmt_asset_row("eva_system01.ntm", "eva_system01.ntm"),
        fmt_asset_row("bmw_id8.ntm", "bmw_id8.ntm"),
        fmt_asset_row("ktm_track_big.ntm", "ktm_track_big.ntm"),
        fmt_asset_row("原厂回滚包", STOCK),
    ]
    rows = [r for r in rows if r]
    record = (
        f"### v{new_ver} 同步记录（{date}）\n\n"
        f"| 项目 | v{old_ver} | v{new_ver} |\n"
        f"| --- | --- | --- |\n"
        + "\n".join(rows) + "\n"
        f"| 协议层（BLE / Encryption2 / OTA / MTH1 / NTM1 校验） | — | **零改动**：`jadx` 反编译 {old_ver} 与 {new_ver} 逐文件比对，`com/mios/flasher` 除 `MainActivity`（哈希常量 / 版本文案）外全部字节级一致 |\n"
        f"| 上游新增 | — | {summary} |\n\n"
        "> 升级提醒：新版 `.ntm` 不会自动覆盖正在启用中的旧主题槽位，上传前先切回内置或删除旧槽位。\n\n"
    )
    marker = f"### v{old_ver} 同步记录"
    idx = s.find(marker)
    if idx < 0:
        sys.exit("README sync-record marker not found")
    if f"### v{new_ver} 同步记录" not in s:
        s = s[:idx] + record + s[idx:]
    return s


rw("README.md", patch_readme)


# --- App/Resources/README.md ----------------------------------------------
def patch_res_readme(s):
    s = s.replace(f"v{old_ver}", f"v{new_ver}")
    for name, st in new_stats.items():
        s = re.sub(
            r"(- `" + re.escape(name) + r"`（[^）]*?)[\d,]+ B）",
            lambda m: f"{m.group(1)}{st['size']:,} B）",
            s,
        )
    return s


rw("App/Resources/README.md", patch_res_readme)

print("apply_upstream: done")
print(f"SUMMARY {summary}")
