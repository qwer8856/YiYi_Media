#!/usr/bin/env python3
"""patch_jar2.py — 把一组替换类注入 Spring Boot fat jar 的内层 license jar。

用法:
    python3 patch_jar2.py <原始 app.jar> <输出 app.jar> <override 目录>

override 目录按内层 jar 的路径镜像放置 .class：
    <override>/com/YiYi/license/core/LicenseVerifier.class
    <override>/com/YiYi/license/core/StubClaims.class
    <override>/com/YiYi/license/core/x190f769c4892f2f6c243.class

与 v1 的区别：
  * 支持多类替换 + 新增类（不只是替换既有条目）
  * 强制内层 jar 在外层以 ZIP_STORED 存放（Spring Boot 嵌套 jar 加载器按 STORED 寻址）
  * 保持外层其余 739 个条目原样（含原有压缩方式与顺序）
"""
from __future__ import annotations

import io
import os
import sys
import zipfile

INNER_PREFIX = "BOOT-INF/lib/"
INNER_MARK = "YiYi-license-core"


def find_inner(zf: zipfile.ZipFile) -> str:
    for n in zf.namelist():
        if n.startswith(INNER_PREFIX) and INNER_MARK in n and n.endswith(".jar"):
            return n
    raise SystemExit("没找到内层 license jar")


def load_overrides(root: str) -> dict[str, bytes]:
    out = {}
    for dp, _dn, fn in os.walk(root):
        for f in fn:
            if not f.endswith(".class"):
                continue
            full = os.path.join(dp, f)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            out[rel] = open(full, "rb").read()
    if not out:
        raise SystemExit(f"override 目录里没有 .class: {root}")
    return out


def rebuild_inner(src: zipfile.ZipFile, replace: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zo:
        for it in src.infolist():
            data = replace.get(it.filename)
            zo.writestr(it, src.read(it.filename) if data is None else data)
        existing = {i.filename for i in src.infolist()}
        for name, data in sorted(replace.items()):
            if name in existing:
                continue
            mkdirs = name.rsplit("/", 1)[0] + "/" if "/" in name else ""
            if mkdirs and mkdirs not in existing:
                zo.writestr(zipfile.ZipInfo(mkdirs), b"")
            zi = zipfile.ZipInfo(name, date_time=(2026, 12, 3, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zo.writestr(zi, data)
    return buf.getvalue()


def rebuild_outer(src: zipfile.ZipFile, inner_name: str, inner_bytes: bytes) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zo:
        for it in src.infolist():
            if it.filename == inner_name:
                zi = zipfile.ZipInfo(it.filename, date_time=it.date_time)
                zi.compress_type = zipfile.ZIP_STORED      # 嵌套 jar 必须 STORED
                zi.external_attr = it.external_attr
                zo.writestr(zi, inner_bytes)
            else:
                zo.writestr(it, src.read(it.filename))
    return buf.getvalue()


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    src_path, dst_path, override_dir = sys.argv[1:4]
    replace = load_overrides(override_dir)

    with zipfile.ZipFile(src_path) as outer:
        inner_name = find_inner(outer)
        inner = zipfile.ZipFile(io.BytesIO(outer.read(inner_name)))
        names = set(inner.namelist())
        missing = [k for k in replace if k not in names]
        new_inner = rebuild_inner(inner, replace)
        out = rebuild_outer(outer, inner_name, new_inner)

    with open(dst_path, "wb") as f:
        f.write(out)

    print(f"inner jar  : {inner_name}")
    print(f"overrides  : {len(replace)} class(es)")
    for k in sorted(replace):
        print(f"             {k}  ({len(replace[k])} bytes, "
              f"{'replace' if k in names else 'ADD'})")
    print(f"new classes: {len([k for k in replace if k not in names])}")
    print(f"jar size   : {os.path.getsize(src_path)} -> {len(out)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
