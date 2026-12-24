# สรุปรายงาน crash จาก Simulator ให้อ่านใน log ของ GitHub Actions
import json, sys
r = json.loads(open(sys.argv[1]).read().split("\n", 1)[1])
print("CRASH", r.get("exception"), r.get("termination"), r.get("asi"), r.get("lastExceptionBacktrace") and "objc")
imgs = r["usedImages"]
def show(fr):
    for f in fr[:25]: print("  CRASH", imgs[f["imageIndex"]].get("name"), f.get("symbol"), f.get("sourceFile"), f.get("sourceLine"))
if r.get("lastExceptionBacktrace"): show(r["lastExceptionBacktrace"]); print("  CRASH ---")
show(r["threads"][r.get("faultingThread", 0)]["frames"])
