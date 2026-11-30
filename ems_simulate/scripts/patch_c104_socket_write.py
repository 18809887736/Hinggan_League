#!/usr/bin/env python3
"""本地补丁⑬：给 PyPI c104 2.2.1 的 `_c104.cp312-win_amd64.pyd` 补上空套接字守卫。

为什么要打这个补丁
    2.2.1 所带 lib60870 的 `Socket_write()` 一上来就取 `self->fd`。IEC104 客户端连接"接受连接后马上断开"
    的对端时，lib60870 的连接线程在收尾里执行 `Socket_destroy(self->socket); self->socket = NULL;`，之后才
    通知 c104 更新连接状态；c104 Client 任务线程此时正执行"连接打开后自动发 STARTDT"的任务（`Connection::unmute()`
    → `CS104_Connection_sendStartDT`），它拿到的套接字已经是 NULL，进程以 `0xc0000005` 访问地址 0 崩溃。
    fork 2.2.2 所带的新版 lib60870 在 `writeToSocket()` 里加了
    `if (self->socket == NULL || self->conState == STATE_IDLE) return 0;`，这个竞态在 fork 里不存在。
    本机没有 MSVC，编不出 fork 的 Windows 版，所以对官方轮子里的 pyd 做等价的最小修补。

改了什么
    只改 `Socket_write` 一个函数（RVA 0xdef60，共 0x29 字节），在序言之后插入
    `test rcx, rcx` / `jz`：套接字为 NULL 时不再取 `self->fd`，直接落到结尾的 `sbb eax, eax`，返回 0
    （与 fork 里 `return 0` 的语义一致；该函数的返回值在 2.2.1 里没有被任何调用方使用）。
    其余指令原样后移 5 字节，两条 `call [rip+disp32]` 的位移相应减 5；函数结尾地址从 0xdef89 变为 0xdef8e，
    `.pdata` 条目的 EndAddress 同步改掉。函数占用的填充槽（到下一个函数 0xdef90 之前）够放，不越界；
    序言和展开信息不变。全文件其余字节不动，PE 校验和原本就是 0，保持为 0。

源码层面的等价修改（将来用 MSVC 重编时用这个，或直接换 fork 2.2.2）
    depends/lib60870/lib60870-C/src/iec60870/cs104/cs104_connection.c，`writeToSocket()`：
        if (self->socket == NULL || self->conState == STATE_IDLE)
            return 0;

用法:
    python scripts/patch_c104_socket_write.py <pyd 路径> [<pyd 路径> ...]
    python scripts/patch_c104_socket_write.py            # 默认: dist\\ems_simulate_backend\\_internal\\c104\\

退出码: 0 = 目标全部是补丁版（新打上的或原本就是）；1 = 文件不是已知的官方版也不是补丁版；2 = 补丁点字节不符
"""

from __future__ import annotations

import hashlib
import os
import struct
import sys
from pathlib import Path

ORIGINAL_SHA256 = "4b843437c0d9cbc3b4587b503cfd673c2ae905adbc9b7f6a90cb6ea6bda1f438"
PATCHED_SHA256 = "70dff89ca38e0e78271930143c9cc79b2f26c6d58c30cc037e119934404b877e"

FUNC_RVA = 0xDEF60
NEXT_FUNC_RVA = 0xDEF90
ORIGINAL_BODY = bytes.fromhex(
    "48 83 ec 28"  # sub rsp, 28h                         ; 序言
    "48 8b 09"  # mov rcx, [rcx]                        ; rcx = self->fd（self 为 NULL 时在这里崩）
    "45 33 c9"  # xor r9d, r9d
    "ff 15 80 95 07 00"  # call [rip+79580h]             ; send
    "83 f8 ff"  # cmp eax, -1
    "75 0f"  # jne done
    "ff 15 3d 95 07 00"  # call [rip+7953dh]             ; WSAGetLastError
    "2d 33 27 00 00"  # sub eax, 2733h                  ; WSAEWOULDBLOCK
    "f7 d8"  # neg eax
    "1b c0"  # sbb eax, eax
    "48 83 c4 28"  # done: add rsp, 28h
    "c3"  # ret
)
PATCHED_BODY = bytes.fromhex(
    "48 83 ec 28"  # sub rsp, 28h                         ; 序言（不变，展开信息沿用）
    "48 85 c9"  # test rcx, rcx                         ; 本地补丁⑬
    "74 1e"  # jz sbb_eax_eax                         ; 套接字为 NULL：CF=0，落到 sbb eax,eax 得 0
    "48 8b 09"  # mov rcx, [rcx]
    "45 33 c9"  # xor r9d, r9d
    "ff 15 7b 95 07 00"  # call [rip+7957bh]             ; send
    "83 f8 ff"  # cmp eax, -1
    "75 0f"  # jne done
    "ff 15 38 95 07 00"  # call [rip+79538h]             ; WSAGetLastError
    "2d 33 27 00 00"  # sub eax, 2733h
    "f7 d8"  # neg eax
    "1b c0"  # sbb eax, eax
    "48 83 c4 28"  # done: add rsp, 28h
    "c3"  # ret
)
OLD_END_RVA = FUNC_RVA + len(ORIGINAL_BODY)
NEW_END_RVA = FUNC_RVA + len(PATCHED_BODY)
PADDING = b"\xcc"
DEFAULT_NAME = "_c104.cp312-win_amd64.pyd"


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sections(data: bytes) -> list[tuple[bytes, int, int, int, int]]:
    """返回 PE 节表：(名称, VirtualAddress, VirtualSize, SizeOfRawData, PointerToRawData)。"""
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if data[:2] != b"MZ" or data[e_lfanew:e_lfanew + 4] != b"PE\0\0":
        raise ValueError("不是 PE 文件")
    num_sections = struct.unpack_from("<H", data, e_lfanew + 6)[0]
    opt_size = struct.unpack_from("<H", data, e_lfanew + 20)[0]
    table = e_lfanew + 24 + opt_size
    out = []
    for i in range(num_sections):
        name, vsize, va, rsize, rptr = struct.unpack_from("<8sIIII", data, table + i * 40)
        out.append((name.rstrip(b"\0"), va, vsize, rsize, rptr))
    return out


def _file_offset(sections, rva: int) -> int:
    for name, va, vsize, rsize, rptr in sections:
        if va <= rva < va + max(vsize, rsize):
            return rva - va + rptr
    raise ValueError(f"RVA 0x{rva:x} 不在任何节里")


def patch_bytes(data: bytes) -> bytes:
    """返回打过补丁的文件内容；补丁点与预期不符时抛 ValueError。"""
    sections = _sections(data)
    buf = bytearray(data)

    func_off = _file_offset(sections, FUNC_RVA)
    slot_len = NEXT_FUNC_RVA - FUNC_RVA
    slot = bytes(buf[func_off:func_off + slot_len])
    if slot == ORIGINAL_BODY + PADDING * (slot_len - len(ORIGINAL_BODY)):
        pass
    elif slot == PATCHED_BODY + PADDING * (slot_len - len(PATCHED_BODY)):
        return data
    else:
        raise ValueError(f"RVA 0x{FUNC_RVA:x} 处不是已知的 Socket_write 代码：{slot.hex(' ')}")

    pdata = next(s for s in sections if s[0] == b".pdata")
    pdata_off = _file_offset(sections, pdata[1])
    pdata_size = pdata[2] - pdata[2] % 12
    hit = 0
    for i in range(0, pdata_size, 12):
        entry = pdata_off + i
        begin, end, _unwind = struct.unpack_from("<III", buf, entry)
        if begin == FUNC_RVA:
            if end != OLD_END_RVA:
                raise ValueError(f".pdata 条目 EndAddress 是 0x{end:x}，预期 0x{OLD_END_RVA:x}")
            struct.pack_into("<I", buf, entry + 4, NEW_END_RVA)
            hit += 1
    if hit != 1:
        raise ValueError(f".pdata 里以 0x{FUNC_RVA:x} 开头的条目有 {hit} 个，预期 1 个")

    buf[func_off:func_off + slot_len] = PATCHED_BODY + PADDING * (slot_len - len(PATCHED_BODY))
    return bytes(buf)


def patch_file(path: Path) -> str:
    """给一个 pyd 打补丁。返回描述；文件不是已知版本时抛 ValueError。"""
    data = path.read_bytes()
    digest = _sha256(data)
    if digest == PATCHED_SHA256:
        return "已是补丁版"
    if digest != ORIGINAL_SHA256:
        raise ValueError(f"sha256 {digest} 既不是官方版 {ORIGINAL_SHA256} 也不是补丁版 {PATCHED_SHA256}，拒绝修改")
    patched = patch_bytes(data)
    if _sha256(patched) != PATCHED_SHA256:
        raise ValueError(f"补丁结果 sha256 {_sha256(patched)} 与预期 {PATCHED_SHA256} 不符，拒绝写盘")
    tmp = path.with_name(path.name + ".patched.tmp")
    tmp.write_bytes(patched)
    os.replace(tmp, path)
    return "已打补丁"


def main(argv: list[str]) -> int:
    targets = [Path(a) for a in argv] or [
        Path(__file__).resolve().parent.parent / "dist" / "ems_simulate_backend" / "_internal" / "c104" / DEFAULT_NAME
    ]
    failed = False
    for target in targets:
        try:
            state = patch_file(target)
        except (OSError, ValueError) as exc:
            failed = True
            print(f"[失败] {target}: {exc}")
        else:
            print(f"[{state}] {target}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
