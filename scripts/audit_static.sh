#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$( cd "$SCRIPT_DIR/.." && pwd )"

python3 - "$PROJECT_ROOT" <<'PYEOF'
import os
import re
import sys

root = sys.argv[1]
scan_dirs = [os.path.join(root, "Sources"), os.path.join(root, "Widgets")]

errors = []
warnings = []

def strip_comments_and_strings(text: str):
    """Return list of (line_no, raw_line, code_only_line) preserving exact line numbers."""
    lines = text.splitlines()
    out = []
    in_block_comment = False
    in_multiline_string = False

    for idx, raw in enumerate(lines, start=1):
        i = 0
        n = len(raw)
        buf = []
        in_string = False
        while i < n:
            if in_block_comment:
                if i + 1 < n and raw[i:i+2] == "*/":
                    in_block_comment = False
                    i += 2
                else:
                    i += 1
                continue
            if in_multiline_string:
                if i + 2 < n and raw[i:i+3] == '"""':
                    in_multiline_string = False
                    i += 3
                else:
                    i += 1
                continue
            if in_string:
                if raw[i] == "\\":
                    i += 2
                    continue
                if raw[i] == '"':
                    in_string = False
                i += 1
                continue

            if i + 1 < n and raw[i:i+2] == "//":
                break
            if i + 1 < n and raw[i:i+2] == "/*":
                in_block_comment = True
                i += 2
                continue
            if i + 2 < n and raw[i:i+3] == '"""':
                in_multiline_string = True
                i += 3
                continue
            if raw[i] == '"':
                in_string = True
                buf.append('""')
                i += 1
                continue

            buf.append(raw[i])
            i += 1

        out.append((idx, raw, "".join(buf)))
    return out

def has_ignore(raw_line: str) -> bool:
    return "// audit-ignore:" in raw_line

def has_ios17_availability_guard(code_lines, line_idx_0: int) -> bool:
    start = max(0, line_idx_0 - 15)
    window = "\n".join(code_lines[start:line_idx_0 + 1])
    return bool(re.search(r'[@#]available\s*\([^)]*iOS\s+17', window))

swift_files = []
for d in scan_dirs:
    if not os.path.isdir(d):
        continue
    for dirpath, _, filenames in os.walk(d):
        for fn in sorted(filenames):
            if fn.endswith(".swift"):
                swift_files.append(os.path.join(dirpath, fn))

# Compiled regexes
re_try_bang = re.compile(r'\btry!')
re_fatal_error = re.compile(r'\bfatalError\s*\(')
re_force_first_last = re.compile(r'\.(first|last)!')
re_force_dot = re.compile(r'[A-Za-z0-9_\)\]]!\.')
re_force_space = re.compile(r'[A-Za-z0-9_\)\]]!\s+(?![=])')

re_onchange_2param = re.compile(r'\.onChange\s*\(\s*of:[^)]*\)\s*\{\s*[A-Za-z_][A-Za-z0-9_]*\s*,\s*[A-Za-z_][A-Za-z0-9_]*\s+in\b')
re_observable_macro = re.compile(r'@Observable\b')
re_content_unavailable = re.compile(r'\bContentUnavailableView\b')
re_scroll_bounce = re.compile(r'\.scrollBounceBehavior\s*\(')
re_tipkit = re.compile(r'\bTipKit\b')
re_short_modal_sleep = re.compile(r'Task\.sleep\s*\(\s*nanoseconds:\s*(80_000_000|120_000_000)\s*\)')
# 丢弃 sqlite3_step 返回值的裸语句：写库失败时内存仍会被更新，造成"UI 显示已保存但重启后数据消失"
re_bare_sqlite_step = re.compile(r'^\s*sqlite3_step\s*\(')

for path in swift_files:
    rel = os.path.relpath(path, root)
    base = os.path.basename(path)
    with open(path, "r", encoding="utf-8") as f:
        text = f.read()

    parsed = strip_comments_and_strings(text)
    code_only_list = [c for _, _, c in parsed]
    file_has_nav_stack = any("NavigationStack" in c for c in code_only_list)

    # Line-by-line checks
    for i0, (line_no, raw, code) in enumerate(parsed):
        if not code.strip() or has_ignore(raw):
            continue

        # 1. Crash redlines
        if re_try_bang.search(code):
            errors.append((rel, line_no, "崩溃红线: 禁止使用 try!（请改用 do/catch 或 try?，或加 // audit-ignore: 原因）"))
        if re_fatal_error.search(code):
            # 允许 Swift 编译器强制要求的 UIView/MKAnnotationView `required init?(coder:)` 样板代码
            prev_ctx = "\n".join(code_only_list[max(0, i0 - 2):i0 + 1])
            if not ("init?(coder" in prev_ctx or "init(coder:)" in raw):
                errors.append((rel, line_no, "崩溃红线: 禁止使用 fatalError()（请安全降级或加 // audit-ignore: 原因）"))

        # Suspicious force unwraps -> Warning (excluding @IBOutlet / known safe system APIs)
        if "@IBOutlet" not in code:
            if re_force_first_last.search(code):
                warnings.append((rel, line_no, "强制解包提醒: 发现 .first! / .last!，建议改用 if let / guard let"))
            elif re_force_dot.search(code):
                warnings.append((rel, line_no, "强制解包提醒: 发现可疑的 !. 链式强解包，请确认非空"))
            elif re_force_space.search(code):
                warnings.append((rel, line_no, "强制解包提醒: 发现可疑的强制解包 (! )，请确认非空"))

        # 2. iOS 16.1.1 compatibility redlines
        if not has_ios17_availability_guard(code_only_list, i0):
            if re_onchange_2param.search(code):
                errors.append((rel, line_no, "iOS 16 兼容红线: 双参数 .onChange(of:) { old, new in 仅支持 iOS 17+，请改用单参数闭包"))
            if re_observable_macro.search(code):
                errors.append((rel, line_no, "iOS 16 兼容红线: @Observable 宏仅支持 iOS 17+，请使用 ObservableObject"))
            if re_content_unavailable.search(code):
                errors.append((rel, line_no, "iOS 16 兼容红线: ContentUnavailableView 仅支持 iOS 17+"))
            if re_scroll_bounce.search(code):
                errors.append((rel, line_no, "iOS 16 兼容红线: .scrollBounceBehavior 仅支持 iOS 17+"))
            if re_tipkit.search(code):
                errors.append((rel, line_no, "iOS 16 兼容红线: TipKit 仅支持 iOS 17+"))

        # 3. 数据安全红线：sqlite3_step 的返回值必须被检查
        if re_bare_sqlite_step.search(code):
            errors.append((rel, line_no, "数据安全红线: sqlite3_step(...) 的返回值被丢弃，写库失败时内存仍会更新（UI 显示已保存但重启后数据消失）。请改为 guard/if 判断 SQLITE_DONE，或加 // audit-ignore: 原因"))

        # 4. iOS 16 SwiftUI known traps
        if ".repeatForever" in code and (base == "TodayView.swift" or file_has_nav_stack):
            errors.append((rel, line_no, "iOS 16 SwiftUI 坑位: TodayView / NavigationStack 内禁止使用 .repeatForever 动画（易触发导航/交互锁死）"))

        if "DayRouteMapView" in code:
            window = "\n".join(code_only_list[i0:min(len(code_only_list), i0 + 8)])
            if ".id(" in window:
                errors.append((rel, line_no, "iOS 16 SwiftUI 坑位: 禁止对 DayRouteMapView 使用 .id(...)（会导致 MKMapView 反复销毁重建卡顿）"))

        if base in ("SettingsView.swift", "StayDetailSheet.swift", "TodayView.swift"):
            if re_short_modal_sleep.search(code):
                errors.append((rel, line_no, "iOS 16 弹窗坑位: 禁止使用 80ms/120ms 过短延迟接力弹窗，请改用 PresentationScheduler.whenReady / waitUntilIdle"))

    # 4. Struct-level check: UIViewRepresentable using MKMapView without dismantleUIView
    brace_depth = 0
    in_rep = False
    rep_start_line = 0
    rep_depth = 0
    rep_uses_mkmap = False
    rep_has_dismantle = False
    rep_ignored = False

    for line_no, raw, code in parsed:
        if not in_rep and re.search(r'\bstruct\s+\w+[^{]*\bUIViewRepresentable\b', code):
            in_rep = True
            rep_start_line = line_no
            rep_depth = brace_depth
            rep_uses_mkmap = False
            rep_has_dismantle = False
            rep_ignored = has_ignore(raw)

        if in_rep:
            if "MKMapView" in code:
                rep_uses_mkmap = True
            if "dismantleUIView" in code:
                rep_has_dismantle = True

        brace_depth += code.count("{") - code.count("}")

        # 结束判定只看括号深度回到声明处；旧实现里的 `"{" in text[0:]` 是恒真条件
        # （text[0:] 就是整个文件文本），会让这条检查形同虚设。
        if in_rep and brace_depth <= rep_depth and line_no > rep_start_line:
            if rep_uses_mkmap and not rep_has_dismantle and not rep_ignored:
                errors.append((rel, rep_start_line, "iOS 16 地图坑位: 使用 MKMapView 的 UIViewRepresentable 必须实现 dismantleUIView 以释放代理/图层防止内存泄漏与假死"))
            in_rep = False

print("==========================================")
print(f"🔍 静态代码门禁扫描完成（共扫描 {len(swift_files)} 个 Swift 文件）")
print("==========================================")

if warnings:
    print(f"⚠️  Warnings ({len(warnings)}):")
    for rel, ln, msg in warnings[:40]:
        print(f"  [WARN]  {rel}:{ln} — {msg}")
    if len(warnings) > 40:
        print(f"  ... 另有 {len(warnings) - 40} 条提醒未展开")

if errors:
    print(f"❌ Errors ({len(errors)}):")
    for rel, ln, msg in errors:
        print(f"  [ERROR] {rel}:{ln} — {msg}")
    print("==========================================")
    print("🚫 静态门禁未通过，已阻断打包（应急跳过可设置 SKIP_AUDIT=1）。")
    sys.exit(1)

print(f"✅ 静态门禁通过（0 Errors, {len(warnings)} Warnings）")
sys.exit(0)
PYEOF
