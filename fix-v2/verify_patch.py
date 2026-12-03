#!/usr/bin/env python3
"""verify_patch.py — 纯标准库校验 yiyi-1203-free-patch 补丁包。

不依赖 JDK：自实现 class 文件解析器 + 轻量字节码扫描器。

用法:
    python verify_patch.py <orig.jar> <patched.jar> <stub.class>

校验项:
  A. 外层 jar 条目集合/压缩方式/entry 顺序是否与原始一致
  B. 内层 BOOT-INF/lib/YiYi-license-core-*.jar 是否存在、是否 STORED
  C. 内层 jar 内除 LicenseVerifier.class 外是否有其它条目变化
  D. 桩 class 的 verify 方法描述符 vs 原 class 的 verify 方法描述符
  E. 桩 class 引用的 LicenseClaims/LicenseValidation 构造器描述符
     是否与内层 jar 中真实声明的构造器匹配（决定 NoSuchMethodError）
  F. 桩 class 引用的 LicenseState.ACTIVE 是否为真实枚举常量
  G. 原 class verify 的调用链 / 字符串常量（证明原始授权判定路径）
"""
from __future__ import annotations

import hashlib
import io
import json
import sys
import zipfile

# ---------------------------------------------------------------- class parser

CP_UTF8, CP_INT, CP_FLOAT, CP_LONG, CP_DOUBLE = 1, 3, 4, 5, 6
CP_CLASS, CP_STRING, CP_FIELDREF, CP_METHODREF = 7, 8, 9, 10
CP_IFACEMETHODREF, CP_NAMEANDTYPE, CP_METHODHANDLE = 11, 12, 15
CP_METHODTYPE, CP_DYNAMIC, CP_INVOKEDYNAMIC, CP_MODULE, CP_PACKAGE = 16, 17, 18, 19, 20


class Pool:
    """constant pool"""

    def __init__(self, data: bytes):
        self.items: list = [None]
        self.utf8: dict[int, str] = {}
        self.cls: dict[int, int] = {}
        self.string: dict[int, int] = {}
        self.nat: dict[int, tuple] = {}
        self.refs: list[tuple] = []          # (tag, class_idx, nameandtype_idx)
        self.handle: dict[int, tuple] = {}

        n = int.from_bytes(data[8:10], "big")
        p = 10
        i = 1
        while i < n:
            tag = data[p]
            p += 1
            item = {"tag": tag, "off": p - 1}
            if tag == CP_UTF8:
                ln = int.from_bytes(data[p:p + 2], "big")
                p += 2
                item["val"] = data[p:p + ln].decode("utf-8", "replace")
                self.utf8[i] = item["val"]
                p += ln
            elif tag in (CP_INT, CP_FLOAT):
                item["val"] = int.from_bytes(data[p:p + 4], "big", signed=(tag == CP_INT))
                p += 4
            elif tag in (CP_LONG, CP_DOUBLE):
                item["val"] = int.from_bytes(data[p:p + 8], "big")
                p += 8
            elif tag in (CP_CLASS, CP_STRING, CP_METHODTYPE, CP_MODULE, CP_PACKAGE):
                item["val"] = int.from_bytes(data[p:p + 2], "big")
                if tag == CP_CLASS:
                    self.cls[i] = item["val"]
                elif tag == CP_STRING:
                    self.string[i] = item["val"]
                p += 2
            elif tag in (CP_FIELDREF, CP_METHODREF, CP_IFACEMETHODREF):
                c = int.from_bytes(data[p:p + 2], "big")
                nt = int.from_bytes(data[p + 2:p + 4], "big")
                item["val"] = (c, nt)
                self.refs.append((i, tag, c, nt))
                p += 4
            elif tag == CP_NAMEANDTYPE:
                a = int.from_bytes(data[p:p + 2], "big")
                b = int.from_bytes(data[p + 2:p + 4], "big")
                item["val"] = (a, b)
                self.nat[i] = (a, b)
                p += 4
            elif tag == CP_METHODHANDLE:
                k = data[p]
                r = int.from_bytes(data[p + 1:p + 3], "big")
                item["val"] = (k, r)
                self.handle[i] = (k, r)
                p += 3
            elif tag in (CP_DYNAMIC, CP_INVOKEDYNAMIC):
                item["val"] = int.from_bytes(data[p:p + 4], "big")
                p += 4
            else:
                raise ValueError(f"未知 constant pool tag {tag} @{i}")
            self.items.append(item)
            i += 2 if tag in (CP_LONG, CP_DOUBLE) else 1

    def class_name(self, idx: int) -> str:
        return self.utf8.get(self.cls.get(idx, -1), f"?cp{idx}")

    def utf(self, idx: int) -> str:
        return self.utf8.get(idx, f"?cp{idx}")

    def literal(self, idx: int) -> str:
        return self.utf8.get(self.string.get(idx, -1), f"?cp{idx}")

    def member(self, idx: int) -> tuple[str, str, str]:
        """Methodref/Fieldref -> (owner, name, desc)"""
        for i, tag, c, nt in self.refs:
            if i == idx:
                nm, ds = self.nat.get(nt, (0, 0))
                return self.class_name(c), self.utf8.get(nm, "?"), self.utf8.get(ds, "?")
        return ("?", "?", "?")


class Method:
    def __init__(self, name: str, desc: str, flags: int, code: bytes | None):
        self.name, self.desc, self.flags, self.code = name, desc, flags, code
        self.max_stack = self.max_locals = 0

    def __repr__(self) -> str:
        return f"{self.name}{self.desc}"


class ClassFile:
    def __init__(self, data: bytes):
        self.size = len(data)
        self.sha = hashlib.sha256(data).hexdigest()
        self.data = data
        self.magic = int.from_bytes(data[0:4], "big")
        if self.magic != 0xCAFEBABE:
            raise ValueError(f"不是 class 文件 (magic={self.magic:#x})")
        self.minor = int.from_bytes(data[4:6], "big")
        self.major = int.from_bytes(data[6:8], "big")
        self.cp = Pool(data)
        p = self._cp_end(data)
        self.access = int.from_bytes(data[p:p + 2], "big")
        self.this_idx = int.from_bytes(data[p + 2:p + 4], "big")
        self.super_idx = int.from_bytes(data[p + 4:p + 6], "big")
        p += 6
        ic = int.from_bytes(data[p:p + 2], "big")
        p += 2
        self.interfaces = []
        for _ in range(ic):
            self.interfaces.append(self.cp.class_name(int.from_bytes(data[p:p + 2], "big")))
            p += 2
        self.fields, p = self._members(data, p, is_method=False)
        self.methods, p = self._members(data, p, is_method=True)
        self.attrs = self._attrs(data, p)[0]

    # cp 结束偏移：重新走一遍（简单可靠）
    def _cp_end(self, data: bytes) -> int:
        n = int.from_bytes(data[8:10], "big")
        p, i = 10, 1
        while i < n:
            tag = data[p]
            p += 1
            if tag == CP_UTF8:
                ln = int.from_bytes(data[p:p + 2], "big")
                p += 2 + ln
            elif tag in (CP_INT, CP_FLOAT):
                p += 4
            elif tag in (CP_LONG, CP_DOUBLE):
                p += 8
            elif tag in (CP_CLASS, CP_STRING, CP_METHODTYPE, CP_MODULE, CP_PACKAGE):
                p += 2
            elif tag in (CP_FIELDREF, CP_METHODREF, CP_IFACEMETHODREF, CP_NAMEANDTYPE, CP_DYNAMIC, CP_INVOKEDYNAMIC):
                p += 4
            elif tag == CP_METHODHANDLE:
                p += 3
            else:
                raise ValueError(f"未知 cp tag {tag}")
            i += 2 if tag in (CP_LONG, CP_DOUBLE) else 1
        return p

    def _attrs(self, data: bytes, p: int):
        n = int.from_bytes(data[p:p + 2], "big")
        p += 2
        out = []
        for _ in range(n):
            ni = int.from_bytes(data[p:p + 2], "big")
            ln = int.from_bytes(data[p + 2:p + 6], "big")
            name = self.cp.utf(ni)
            out.append((name, data[p + 6:p + 6 + ln]))
            p += 6 + ln
        return out, p

    def _members(self, data: bytes, p: int, is_method: bool):
        n = int.from_bytes(data[p:p + 2], "big")
        p += 2
        out = []
        for _ in range(n):
            flags = int.from_bytes(data[p:p + 2], "big")
            ni = int.from_bytes(data[p + 2:p + 4], "big")
            di = int.from_bytes(data[p + 4:p + 6], "big")
            attrs, p = self._attrs(data, p + 6)
            code = None
            if is_method:
                m = Method(self.cp.utf(ni), self.cp.utf(di), flags, None)
                for an, ab in attrs:
                    if an == "Code":
                        m.max_stack = int.from_bytes(ab[0:2], "big")
                        m.max_locals = int.from_bytes(ab[2:4], "big")
                        clen = int.from_bytes(ab[4:8], "big")
                        m.code = ab[8:8 + clen]
                out.append(m)
            else:
                out.append((self.cp.utf(ni), self.cp.utf(di), flags))
        return out, p

    @property
    def name(self) -> str:
        return self.cp.class_name(self.this_idx)


# ------------------------------------------------------- bytecode mini-scanner

_LEN1 = set(range(0x00, 0x10)) | set(range(0x1a, 0x36)) | set(range(0x3b, 0x84)) \
    | set(range(0x85, 0x99)) | set(range(0xac, 0xb2)) | {0xbe, 0xbf, 0xc2, 0xc3, 0xca}
_LEN = {0x10: 2, 0x11: 3, 0x12: 2, 0x13: 3, 0x14: 3,
        0x15: 2, 0x16: 2, 0x17: 2, 0x18: 2, 0x19: 2,
        0x36: 2, 0x37: 2, 0x38: 2, 0x39: 2, 0x3a: 2, 0x84: 3,
        0xa9: 2, 0xb2: 3, 0xb3: 3, 0xb4: 3, 0xb5: 3,
        0xb6: 3, 0xb7: 3, 0xb8: 3, 0xb9: 5, 0xba: 5,
        0xbb: 3, 0xbc: 2, 0xbd: 3, 0xc0: 3, 0xc1: 3,
        0xc5: 4, 0xc6: 3, 0xc7: 3, 0xc8: 5, 0xc9: 5}
for _o in range(0x99, 0xa9):
    _LEN[_o] = 3

_INVOKE = {0xb6: "invokevirtual", 0xb7: "invokespecial", 0xb8: "invokestatic",
           0xb9: "invokeinterface", 0xba: "invokedynamic"}


def scan(code: bytes, cp: Pool) -> dict:
    """返回 calls 序列 / 字符串常量 / 类常量 / field 访问"""
    calls, strings, classes, fields = [], [], [], []
    p = 0
    n = len(code)
    while p < n:
        op = code[p]
        if op == 0xaa:                              # tableswitch
            pad = (4 - (p + 1) % 4) % 4
            q = p + 1 + pad
            default = int.from_bytes(code[q:q + 4], "big", signed=True)
            lo = int.from_bytes(code[q + 4:q + 8], "big", signed=True)
            hi = int.from_bytes(code[q + 8:q + 12], "big", signed=True)
            p = q + 12 + 4 * (hi - lo + 1)
            calls.append(("tableswitch", f"default->{default} lo={lo} hi={hi}"))
            continue
        if op == 0xab:                              # lookupswitch
            pad = (4 - (p + 1) % 4) % 4
            q = p + 1 + pad
            npairs = int.from_bytes(code[q + 4:q + 8], "big", signed=True)
            p = q + 8 + 8 * npairs
            calls.append(("lookupswitch", f"npairs={npairs}"))
            continue
        if op == 0xc4:                              # wide
            p += 4 if code[p + 1] != 0x84 else 6
            continue
        if op in _LEN1:
            p += 1
            continue
        ln = _LEN.get(op)
        if ln is None:
            p += 1
            continue
        if op in _INVOKE:
            idx = int.from_bytes(code[p + 1:p + 3], "big")
            owner, name, desc = cp.member(idx)
            calls.append((_INVOKE[op], f"{owner}.{name}{desc}"))
        elif op in (0xb2, 0xb3, 0xb4, 0xb5):
            idx = int.from_bytes(code[p + 1:p + 3], "big")
            owner, name, desc = cp.member(idx)
            fields.append((["getstatic", "putstatic", "getfield", "putfield"][op - 0xb2],
                           f"{owner}.{name}:{desc}"))
        elif op == 0x12:
            strings.append(cp.literal(code[p + 1]))
        elif op == 0x13:
            strings.append(cp.literal(int.from_bytes(code[p + 1:p + 3], "big")))
        elif op in (0xbb, 0xbd, 0xc0, 0xc1, 0xc5):
            classes.append(cp.class_name(int.from_bytes(code[p + 1:p + 3], "big")))
        p += ln
    return {"calls": calls, "strings": strings, "classes": classes, "fields": fields}


# ---------------------------------------------------------------- zip helpers

def entries(zf: zipfile.ZipFile) -> list[tuple[str, int, int]]:
    return [(i.filename, i.compress_type, i.file_size) for i in zf.infolist()]


def find_inner(zf: zipfile.ZipFile) -> str | None:
    for n in zf.namelist():
        if n.startswith("BOOT-INF/lib/") and "YiYi-license-core" in n and n.endswith(".jar"):
            return n
    return None


def acc(a: int) -> str:
    bits = []
    for b, s in ((0x0001, "public"), (0x0002, "private"), (0x0004, "protected"),
                 (0x0008, "static"), (0x0010, "final"), (0x0020, "synchronized/super"),
                 (0x0400, "abstract"), (0x1000, "synthetic"), (0x2000, "annotation")):
        if a & b:
            bits.append(s)
    return " ".join(bits)


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__)
        return 2
    orig_path, patched_path, stub_path = sys.argv[1:4]
    R: dict = {"inputs": {}}

    for tag, pth in (("orig", orig_path), ("patched", patched_path), ("stub", stub_path)):
        blob = open(pth, "rb").read()
        R["inputs"][tag] = {"path": pth, "size": len(blob),
                            "sha256": hashlib.sha256(blob).hexdigest()}

    # ---- A/B/C: jar 结构对比
    with zipfile.ZipFile(orig_path) as zo, zipfile.ZipFile(patched_path) as zp:
        eo, ep = entries(zo), entries(zp)
        R["outer"] = {
            "orig_count": len(eo), "patched_count": len(ep),
            "same_order": [x[0] for x in eo] == [x[0] for x in ep],
            "only_orig": sorted({x[0] for x in eo} - {x[0] for x in ep}),
            "only_patched": sorted({x[0] for x in ep} - {x[0] for x in eo}),
        }
        do = {x[0]: x for x in eo}
        dp = {x[0]: x for x in ep}
        method_changes = [(n, do[n][1], dp[n][1]) for n in do if n in dp and do[n][1] != dp[n][1]]
        size_changes = sorted(
            ({"entry": n, "orig": do[n][2], "patched": dp[n][2], "delta": dp[n][2] - do[n][2]}
             for n in do if n in dp and do[n][2] != dp[n][2]),
            key=lambda d: -abs(d["delta"]))
        R["outer"]["compress_method_changes"] = method_changes
        R["outer"]["size_changes"] = size_changes[:20]

        io_name = find_inner(zo)
        ip_name = find_inner(zp)
        R["inner_jar"] = {"orig_name": io_name, "patched_name": ip_name,
                          "same_name": io_name == ip_name}
        if not io_name or not ip_name:
            print(json.dumps(R, indent=2, ensure_ascii=False))
            return 3
        inner_o = zipfile.ZipFile(io.BytesIO(zo.read(io_name)))
        inner_p = zipfile.ZipFile(io.BytesIO(zp.read(ip_name)))
        eio = {x[0]: x for x in entries(inner_o)}
        eip = {x[0]: x for x in entries(inner_p)}
        R["inner_jar"].update({
            "orig_entries": len(eio), "patched_entries": len(eip),
            "orig_stored": eio[io_name][1] == 0 if io_name in eio else None,
            "patched_stored": eip[ip_name][1] == 0 if ip_name in eip else None,
            "outer_store_of_inner_jar": {"orig": do.get(io_name, (None, None))[1],
                                          "patched": dp.get(io_name, (None, None))[1]},
        })
        differing = []
        for n in sorted(set(eio) | set(eip)):
            if n not in eio or n not in eip:
                differing.append({"entry": n, "status": "added/removed"})
                continue
            if inner_o.read(n) != inner_p.read(n):
                differing.append({"entry": n, "status": "content changed",
                                  "orig_size": eio[n][2], "patched_size": eip[n][2]})
        R["inner_jar"]["differing_entries"] = differing

        stub_bytes = open(stub_path, "rb").read()
        matched = [d["entry"] for d in differing
                   if patched_path and inner_p.read(d["entry"]) == stub_bytes]
        R["inner_jar"]["injected_stub_matches"] = matched

        orig_cls = ClassFile(inner_o.read("com/YiYi/license/core/LicenseVerifier.class"))
        stub_cls = ClassFile(stub_bytes)

        # ---- D: 方法描述符对照
        def sigs(cf: ClassFile):
            return [{"name": m.name, "desc": m.desc, "flags": acc(m.flags),
                     "max_stack": m.max_stack, "max_locals": m.max_locals,
                     "code_len": len(m.code) if m.code is not None else None}
                    for m in cf.methods]

        R["class_compare"] = {
            "orig": {"name": orig_cls.name, "major": orig_cls.major, "minor": orig_cls.minor,
                      "access": acc(orig_cls.access), "size": orig_cls.size,
                      "sha256": orig_cls.sha, "interfaces": orig_cls.interfaces,
                      "fields": [{"name": f[0], "desc": f[1], "flags": acc(f[2])} for f in orig_cls.fields],
                      "methods": sigs(orig_cls)},
            "stub": {"name": stub_cls.name, "major": stub_cls.major, "minor": stub_cls.minor,
                      "access": acc(stub_cls.access), "size": stub_cls.size,
                      "sha256": stub_cls.sha, "interfaces": stub_cls.interfaces,
                      "fields": [{"name": f[0], "desc": f[1], "flags": acc(f[2])} for f in stub_cls.fields],
                      "methods": sigs(stub_cls)},
        }
        so = {(m.name, m.desc) for m in orig_cls.methods}
        ss = {(m.name, m.desc) for m in stub_cls.methods}
        R["class_compare"]["verify_desc_orig"] = [d for (n, d) in so if n == "verify"]
        R["class_compare"]["verify_desc_stub"] = [d for (n, d) in ss if n == "verify"]
        R["class_compare"]["verify_desc_identical"] = sorted(d for (n, d) in so if n == "verify") == \
                                                       sorted(d for (n, d) in ss if n == "verify")
        R["class_compare"]["methods_only_in_orig"] = sorted(f"{n}{d}" for (n, d) in so - ss)
        R["class_compare"]["methods_only_in_stub"] = sorted(f"{n}{d}" for (n, d) in ss - so)

        # ---- E/F: 链接兼容性
        def declared_ctors(inner: zipfile.ZipFile, path: str) -> dict | None:
            if path not in inner.namelist():
                return None
            cf = ClassFile(inner.read(path))
            return {
                "class": cf.name,
                "access": acc(cf.access),
                "ctors": [m.desc for m in cf.methods if m.name == "<init>"],
                "methods": [f"{m.name}{m.desc}" for m in cf.methods if m.name != "<init>"][:40],
                "fields": [f"{f[0]}:{f[1]}" for f in cf.fields][:60],
                "enum_constants": None,
            }

        link = {}
        for leaf, path in (("LicenseClaims", "com/YiYi/license/core/LicenseClaims.class"),
                           ("LicenseValidation", "com/YiYi/license/core/LicenseValidation.class"),
                           ("LicenseState", "com/YiYi/license/core/LicenseState.class")):
            link[leaf] = declared_ctors(inner_o, path)
        # LicenseState 枚举常量：静态字段名为常量
        if link["LicenseState"]:
            st = ClassFile(inner_o.read("com/YiYi/license/core/LicenseState.class"))
            link["LicenseState"]["enum_constants"] = [
                f[0] for f in st.fields if f[1].startswith("Lcom/YiYi/license/core/LicenseState;")]
        R["link_targets"] = link

        # 桩实际引用的描述符
        stub_scan = {}
        for m in stub_cls.methods:
            if m.code:
                stub_scan[m.name + m.desc] = scan(m.code, stub_cls.cp)
        R["stub_bytecode"] = {k: {"calls": v["calls"], "strings": v["strings"],
                                   "classes": v["classes"], "fields": v["fields"]}
                              for k, v in stub_scan.items()}

        checks = []

        def need(ok: bool, name: str, detail: str):
            checks.append({"check": name, "pass": bool(ok), "detail": detail})

        # verify 描述符
        need(R["class_compare"]["verify_desc_identical"], "stub verify() descriptor matches original",
             f"orig={R['class_compare']['verify_desc_orig']} stub={R['class_compare']['verify_desc_stub']}")

        # 桩调用的构造器是否真实存在
        claimed = {}
        for ref in stub_cls.cp.refs:
            i, tag, c, nt = ref
            owner = stub_cls.cp.class_name(c)
            nm, ds = stub_cls.cp.nat.get(nt, (0, 0))
            if nm == 0:
                continue
            claimed.setdefault(owner, set()).add(f"{stub_cls.cp.utf(nm)}{stub_cls.cp.utf(ds)}")
        R["stub_references"] = {k: sorted(v) for k, v in claimed.items()}

        for owner, needs in sorted(claimed.items()):
            key = owner.rsplit("/", 1)[-1]
            if key not in link or link[key] is None:
                continue
            have = set(link[key]["ctors"]) | set(link[key]["methods"])
            missing = {s for s in needs if s.startswith("<init>")} - \
                      {f"<init>{d}" for d in link[key]["ctors"]}
            ctor_need = {s for s in needs if s.startswith("<init>")}
            ctor_have = {f"<init>{d}" for d in link[key]["ctors"]}
            need(not missing, f"{key} referenced ctor exists",
                 f"referenced={sorted(ctor_need)} declared={sorted(ctor_have)}")

        # 枚举常量
        consts = link["LicenseState"]["enum_constants"] if link["LicenseState"] else []
        used = set()
        if R["class_compare"]["verify_desc_stub"]:
            _key = "verify" + R["class_compare"]["verify_desc_stub"][0]
            for _op, _f in R["stub_bytecode"].get(_key, {}).get("fields", []):
                used.add(_f.rsplit(":", 1)[0].rsplit(".", 1)[-1])
        need(bool(consts) and all(u in consts for u in used), "LicenseState.ACTIVE exists",
             f"declared={consts} used_by_stub={sorted(used)}")

        R["checks"] = checks

        # ---- G: 原始 verify 的调用链
        orig_scan = {}
        for m in orig_cls.methods:
            if m.code:
                orig_scan[m.name + m.desc] = scan(m.code, orig_cls.cp)
        R["orig_bytecode"] = {k: {"calls": v["calls"], "strings": v["strings"],
                                   "classes": v["classes"]} for k, v in orig_scan.items()}

        # 原始 class 引用的外部类（谁是真正做判定的）
        R["orig_referenced_classes"] = sorted(
            {orig_cls.cp.class_name(c) for (i, tag, c, nt) in orig_cls.cp.refs})

    print(json.dumps(R, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
