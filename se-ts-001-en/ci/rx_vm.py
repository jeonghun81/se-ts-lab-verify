# Regex timing inside the lab VM (same pattern as lab.sh v2.14.0), median of 5 runs
import re, time, statistics, sys
en = re.compile(r'^([0-9A-Za-z]+\s?)*$')
def t(s, n=5):
    r = []
    for _ in range(n):
        a = time.perf_counter(); en.match(s); r.append(time.perf_counter() - a)
    return statistics.median(r)
print(sys.version.split()[0])
bad = "LeaveAtReceptionIfNoAnswer#B1029"
print("bad_memo full", len(bad), round(t(bad, 1), 4), "s")
base = "LeaveAtReceptionIfNoAnswerThanks"
for k in (22, 24, 26):
    print("prefix", k, "chars", round(t(base[:k-1] + "#"), 4), "s")
print("good", round(t("Please leave it at the door", 1000) * 1000, 5), "ms")
