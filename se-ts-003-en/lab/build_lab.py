# -*- coding: utf-8 -*-
"""Builds lab.sh by putting each py/ file into its @@FILENAME@@ slot in lab.sh.in.
Usage: python3 build_lab.py   (from the lab/ folder)"""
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
