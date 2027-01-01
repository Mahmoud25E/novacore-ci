# -*- coding: utf-8 -*-
"""تشغيل مجموعة اختبارات NetPulse كاملة على ويندوز، كل ملف اختبار في
عملية منفصلة بمهلة خاصة بيه (سلايس).

ليه؟ لأن تشغيل 1600+ اختبار في عملية واحدة بيوصل لمهلة الأداة اللي
بتشغّله وبيضيّع نتيجة الشغل كله. هنا كل ملف اختبار بياخد عمليته ومهلته،
فالفشل بيتنسب لملفه بالظبط، ومفيش ملف بيعطّل الباقي.

المخرج:
  * سطر لكل ملف: عدّد/فشل/خطأ/متخطي/الزمن
  * ملخص نهائي: إجمالي الاختبارات، الناجح، الفاشل، الخطأ، المتخطي
  * أسماء الاختبارات الفاشلة والملفات اللي فشلت أو عدّت المهلة
  * كود خروج 1 لو أي اختبار فشل أو أي ملف عدّى مهلته

stdlib بس.
"""
import argparse
import glob
import os
import re
import subprocess
import sys
import time


def utf8_stdio():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def parse(out):
    ran = fail = err = skip = 0
    m = re.search(r"Ran (\d+) tests?", out)
    if m:
        ran = int(m.group(1))
    m = re.search(r"FAILED \(([^)]*)\)", out)
    if m:
        for part in m.group(1).split(","):
            k, _, v = part.partition("=")
            k = k.strip()
            try:
                v = int(v.strip())
            except ValueError:
                continue
            if k == "failures":
                fail = v
            elif k == "errors":
                err = v
            elif k == "skipped":
                skip = v
    names = re.findall(r"^(?:FAIL|ERROR): (\S+) \(([^)]+)\)", out, re.M)
    return ran, fail, err, skip, ["%s (%s)" % (n, c) for n, c in names]


def main():
    utf8_stdio()
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", required=True)
    ap.add_argument("--match", default="test_*.py", help="نمط أسماء ملفات الاختبار")
    ap.add_argument("--timeout", type=int, default=900, help="مهلة كل ملف اختبار (ثانية)")
    ap.add_argument("--logs", default="test-logs", help="مجلد لوجات كل ملف")
    # 4.3.7: تقسيم السويت على جوبات متوازية — توزيع ثابت بالـhash على اسم الملف
    # (مش round-robin على الترتيب الأبجدي) عشان الملفات البطيئة ما تتكدّسش في جوب.
    ap.add_argument("--shard", default="", help="شريحة i/n (مثال 2/4)")
    ap.add_argument("--json-out", default="", help="ملف JSON بملخص الشريحة")
    args = ap.parse_args()

    project = os.path.abspath(args.project)
    tests_dir = os.path.join(project, "tests")
    if not os.path.isdir(tests_dir):
        print("FAIL مش لاقي مجلد tests في %s" % project, flush=True)
        return 2
    mods = sorted(os.path.basename(p) for p in glob.glob(os.path.join(tests_dir, args.match)))
    if not mods:
        print("FAIL مفيش ملفات اختبار بتطابق %s" % args.match, flush=True)
        return 2

    if args.shard:
        try:
            i_s, n_s = args.shard.split("/")
            idx, cnt = int(i_s), int(n_s)
            if not (cnt >= 1 and 1 <= idx <= cnt):
                raise ValueError
        except Exception:
            print("FAIL --shard لازم يكون بالشكل i/n (مثال 2/4)", flush=True)
            return 2
        import hashlib

        def _bucket(name):
            return int(hashlib.md5(name.encode("utf-8")).hexdigest(), 16) % cnt

        mods = [m for m in mods if _bucket(m) == idx - 1]
        print("شريحة %s: %d ملف" % (args.shard, len(mods)), flush=True)
        if not mods:
            print("FAIL الشريحة فاضية", flush=True)
            return 2

    logs = os.path.join(project, args.logs)
    os.makedirs(logs, exist_ok=True)
    env = dict(os.environ)
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONUTF8"] = "1"
    env.pop("NETPULSE_DATABASE_URL", None)

    print("== تشغيل الاختبارات ==", flush=True)
    print("project: %s | ملفات: %d | مهلة الملف: %d ث" % (project, len(mods), args.timeout), flush=True)

    t_all = time.time()
    totals = {"ran": 0, "fail": 0, "err": 0, "skip": 0}
    times = []
    bad = []
    failed_names = []
    slow = []

    for i, mod in enumerate(mods, 1):
        cmd = [sys.executable, "-m", "unittest", "discover",
               "-s", "tests", "-t", "tests", "-p", mod, "-v"]
        # 4.3.11: NETPULSE_SKIP_HARDEN بيتشال لملفات test_harden_* بس —
        # الاختبارات دي بتقيس التضييق نفسه، فتخطيه بيخليها تفشل كذب
        # (test_harden_sids_425 فشل مرتين في 4.3.10 بسبب ده).
        env_mod = dict(env)
        if mod.startswith("test_harden_"):
            env_mod.pop("NETPULSE_SKIP_HARDEN", None)
            print("  [harden] %s — وضع التضييق الحقيقي (NETPULSE_SKIP_HARDEN متشال)" % mod, flush=True)
        t0 = time.time()
        status = ""
        try:
            p = subprocess.run(cmd, cwd=project, capture_output=True, text=True,
                               encoding="utf-8", errors="replace", timeout=args.timeout, env=env_mod)
            out = (p.stdout or "") + "\n" + (p.stderr or "")
            rc = p.returncode
        except subprocess.TimeoutExpired as ex:
            out = ((ex.stdout or b"").decode("utf-8", "replace") if isinstance(ex.stdout, bytes)
                   else (ex.stdout or ""))
            out += "\n" + ((ex.stderr or b"").decode("utf-8", "replace") if isinstance(ex.stderr, bytes)
                           else (ex.stderr or ""))
            rc = "TIMEOUT"
        dt = time.time() - t0
        ran, fail, err, skip, names = parse(out)
        totals["ran"] += ran
        totals["fail"] += fail
        totals["err"] += err
        totals["skip"] += skip
        if rc == "TIMEOUT":
            status = "TIMEOUT بعد %d ث" % args.timeout
            bad.append((mod, status))
        elif rc != 0 or fail or err:
            status = "فشل (fail=%d err=%d)" % (fail, err)
            bad.append((mod, status))
            failed_names.extend("%s :: %s" % (mod, n) for n in names)
        else:
            status = "تمام"
        if rc != 0 or fail or err:
            # تفاصيل الفشل في اللوج نفسه (مش بس اسم الملف) — أول 25 سطر
            # من كل FAIL/ERROR وبعده الـtraceback.
            blocks = re.split(r"(?m)^(?=(?:FAIL|ERROR): )", out)
            for b in blocks:
                if b.startswith("FAIL: ") or b.startswith("ERROR: "):
                    print("      --- تفاصيل: " + b.splitlines()[0], flush=True)
                    for line in b.splitlines()[1:25]:
                        print("      " + line, flush=True)
                    break
        times.append((mod, int(dt)))
        if dt > 120:
            slow.append((mod, int(dt)))
        with open(os.path.join(logs, mod + ".log"), "w", encoding="utf-8") as f:
            f.write(out)
        print("[%3d/%3d] %-46s %-28s ran=%d fail=%d err=%d skip=%d  %.0f ث"
              % (i, len(mods), mod, status, ran, fail, err, skip, dt), flush=True)

    total_time = time.time() - t_all
    ok = totals["ran"] - totals["fail"] - totals["err"] - totals["skip"]
    print("\n== ملخص الاختبارات ==", flush=True)
    print("ملفات: %d | عدّت: %d | فشلت أو عدّت المهلة: %d"
          % (len(mods), len(mods) - len(bad), len(bad)), flush=True)
    print("اختبارات: %d | ناجح: %d | متخطي: %d | فاشل: %d | خطأ: %d"
          % (totals["ran"], ok, totals["skip"], totals["fail"], totals["err"]), flush=True)
    print("الزمن الكلي: %.0f ث" % total_time, flush=True)
    if slow:
        print("أبطأ الملفات: " + ", ".join("%s (%d ث)" % s for s in sorted(slow, key=lambda x: -x[1])[:5]),
              flush=True)
    if bad:
        print("\nملفات فشلت:", flush=True)
        for mod, status in bad:
            print("  - %s — %s" % (mod, status), flush=True)
    if failed_names:
        print("\nاختبارات فشلت:", flush=True)
        for n in failed_names[:60]:
            print("  - %s" % n, flush=True)
        if len(failed_names) > 60:
            print("  ... و%d غيرهم" % (len(failed_names) - 60), flush=True)
    # 4.2.9: ملخص الفشل في GITHUB_STEP_SUMMARY — لوج الجوب بيتقطع في المتصفح،
    # فلازم قائمة الملفات والاختبارات الفاشلة تبقى في صفحة الملخص.
    if args.json_out:
        try:
            import json
            payload = {
                "shard": args.shard or "1/1",
                "files": len(mods),
                "passed_files": len(mods) - len(bad),
                "failed_files": [{"file": m, "status": st} for m, st in bad],
                "tests_ran": totals["ran"],
                "fail": totals["fail"],
                "err": totals["err"],
                "skip": totals["skip"],
                "failed_tests": failed_names,
                "slowest": [{"file": m, "secs": t} for m, t in sorted(times, key=lambda x: -x[1])[:10]],
                "duration_secs": int(total_time),
            }
            with open(args.json_out, "w", encoding="utf-8") as jf:
                json.dump(payload, jf, ensure_ascii=False, indent=2)
            print("JSON: %s" % args.json_out, flush=True)
        except Exception as ex:
            print("warn: تعذّر كتابة JSON (%s)" % ex, flush=True)

    step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if step_summary and bad:
        try:
            with open(step_summary, "a", encoding="utf-8") as sf:
                sf.write("\n## فشل الاختبارات (windows/linux)\n")
                sf.write("ملفات: %d | عدّت: %d | فشلت أو عدّت المهلة: %d\n\n"
                         % (len(mods), len(mods) - len(bad), len(bad)))
                for mod, status in bad:
                    sf.write("- `%s` — %s\n" % (mod, status))
                if failed_names:
                    sf.write("\nاختبارات فشلت (%d):\n\n" % len(failed_names))
                    for n in failed_names[:80]:
                        sf.write("- `%s`\n" % n)
                # 4.3.4: أول بلوك FAIL/ERROR لكل ملف فاشل — عشان السبب
                # (False/None/AssertionError) يبان في الملخص مش في لوج مقصوص.
                sf.write("\n### تفاصيل أول فشل في كل ملف\n\n")
                for mod, _status in bad:
                    try:
                        with open(os.path.join(logs, mod + ".log"), encoding="utf-8",
                                  errors="replace") as lf:
                            txt = lf.read()
                    except Exception:
                        continue
                    blocks = re.split(r"(?m)^(?=(?:FAIL|ERROR): )", txt)
                    for b in blocks:
                        if b.startswith("FAIL: ") or b.startswith("ERROR: "):
                            lines = b.splitlines()[:14]
                            sf.write("**%s**\n```\n%s\n```\n" % (mod, "\n".join(lines)))
                            break
        except Exception:
            pass
    # في الآخر: مقتطف من كل ملف فاشل (عشان يبان في آخر اللوج اللي بيتقري
    # بسهولة، مش وسط 140 سطر).
    if bad:
        print("\n== مقتطفات الفشل ==", flush=True)
        for mod, status in bad:
            print("\n----- %s (%s) -----" % (mod, status), flush=True)
            try:
                with open(os.path.join(logs, mod + ".log"), encoding="utf-8", errors="replace") as f:
                    text = f.read()
            except Exception as ex:
                print("  (مش قادر أقرا اللوج: %s)" % ex, flush=True)
                continue
            blocks = re.split(r"(?m)^(?=(?:FAIL|ERROR): )", text)
            shown = 0
            for b in blocks:
                if b.startswith("FAIL: ") or b.startswith("ERROR: "):
                    lines = b.splitlines()
                    print("  " + lines[0], flush=True)
                    for line in lines[1:14]:
                        print("    " + line, flush=True)
                    shown += 1
                    if shown >= 3:
                        break
    return 0 if not bad else 1


if __name__ == "__main__":
    sys.exit(main())
