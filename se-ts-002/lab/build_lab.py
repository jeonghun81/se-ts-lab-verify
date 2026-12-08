# -*- coding: utf-8 -*-
"""lab.sh.in 의 @@파일명@@ 자리에 py/ 아래 파일 내용을 넣어 lab.sh 를 만든다.
사용법: python3 build_lab.py   (lab/ 폴더에서)"""
import os, re
H = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(H, "lab.sh.in"), encoding="utf-8").read()
def sub(m):
    body = open(os.path.join(H, "py", m.group(1)), encoding="utf-8").read().rstrip("\n")
    assert "PYEOF" not in body
    return body
out = re.sub(r"^@@([A-Za-z0-9_.]+)@@$", sub, src, flags=re.M)
open(os.path.join(H, "lab.sh"), "w", encoding="utf-8").write(out)
os.chmod(os.path.join(H, "lab.sh"), 0o755)
print("lab.sh", len(out))
