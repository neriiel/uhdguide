#!/usr/bin/env python3
"""Patch a2xhost-mac.unsigned so objc_msgSend cache-miss and objc_msgSendSuper2
try the direct guest-to-guest GSEND fast path (preserving ARM64 x8) before
falling back to libffi."""

from __future__ import annotations

import argparse
import os
import struct
import sys

VM_BASE = 0x400000000

SITE1_VA = 0x400248A3C
SITE1_ORIG = bytes.fromhex("4c89fee820bc02004989c54c8bb530f7ffffe9fa020000")

SITE2_VA = 0x400248D25
SITE2_ORIG = bytes.fromhex("4c89ada8f7ffff4c89ef4c89fee82db902004989c5eb0e")

T1_VA = 0x4002D8600
T2_VA = 0x4002D8680
SLACK_END_VA = 0x4002D8780

# Known targets in a2xhost-mac.unsigned
ADDR_GSEND_OFF = 0x400339A90
ADDR_ENV_NAME = 0x4002D4C4D  # "A2X_GSEND_OFF"
ADDR_GETENV = 0x400274760
ADDR_CLASS_GET_IMP = 0x400274670
ADDR_OBJC_IMP_TARGET = 0x4002672B0
ADDR_CLASS_GET_METHOD = 0x400274664
ADDR_EPILOGUE_GSEND = 0x400248AB2
ADDR_CACHE_MISS_CONT = 0x400248D4D
ADDR_SUPER2_CONT = 0x400248D4A


class AsmBuilder:
    def __init__(self, base_va: int) -> None:
        self.base_va = base_va
        self.buf = bytearray()
        self.labels: dict[str, int] = {}
        self.fixups: list[tuple[int, str, str, int]] = []

    @property
    def pc(self) -> int:
        return self.base_va + len(self.buf)

    def label(self, name: str) -> None:
        assert name not in self.labels, f"duplicate label {name}"
        self.labels[name] = self.pc

    def emit(self, raw: bytes) -> None:
        self.buf.extend(raw)

    def _rel32(self, next_pc: int, target_va: int) -> bytes:
        rel = target_va - next_pc
        assert -0x80000000 <= rel <= 0x7FFFFFFF, f"rel32 out of range: {rel}"
        return struct.pack("<i", rel)

    def _rel8(self, next_pc: int, target_va: int) -> bytes:
        rel = target_va - next_pc
        assert -128 <= rel <= 127, f"rel8 out of range: {rel}"
        return struct.pack("<b", rel)

    def mov_ecx_rip(self, target_va: int) -> None:
        # 8b 0d <disp32> : movl disp32(%rip), %ecx
        self.emit(b"\x8b\x0d" + self._rel32(self.pc + 6, target_va))

    def mov_rip_ecx(self, target_va: int) -> None:
        # 89 0d <disp32> : movl %ecx, disp32(%rip)
        self.emit(b"\x89\x0d" + self._rel32(self.pc + 6, target_va))

    def lea_rdi_rip(self, target_va: int) -> None:
        # 48 8d 3d <disp32> : leaq disp32(%rip), %rdi
        self.emit(b"\x48\x8d\x3d" + self._rel32(self.pc + 7, target_va))

    def call_abs(self, target_va: int) -> None:
        # e8 <rel32> : callq target
        self.emit(b"\xe8" + self._rel32(self.pc + 5, target_va))

    def jmp_abs(self, target_va: int) -> None:
        # e9 <rel32> : jmp target
        self.emit(b"\xe9" + self._rel32(self.pc + 5, target_va))

    def jcc_label(self, opcode: bytes, label: str) -> None:
        self.emit(opcode)
        self.fixups.append((len(self.buf), label, "rel8", self.pc + 1))
        self.emit(b"\x00")

    def finalize(self) -> bytes:
        for pos, label, kind, next_pc in self.fixups:
            assert label in self.labels, f"missing label {label}"
            target = self.labels[label]
            if kind == "rel8":
                self.buf[pos : pos + 1] = self._rel8(next_pc, target)
            else:
                raise ValueError(kind)
        return bytes(self.buf)


def build_trampoline1(va: int) -> bytes:
    a = AsmBuilder(va)
    # Check g_gsend_off at 0x400339a90
    a.mov_ecx_rip(ADDR_GSEND_OFF)
    a.emit(b"\x85\xc9")  # testl %ecx, %ecx
    a.jcc_label(b"\x79", "t1_checked")  # jns t1_checked
    a.lea_rdi_rip(ADDR_ENV_NAME)  # leaq "A2X_GSEND_OFF"(%rip), %rdi
    a.call_abs(ADDR_GETENV)  # callq _getenv
    a.emit(b"\x31\xc9")  # xorl %ecx, %ecx
    a.emit(b"\x48\x85\xc0")  # testq %rax, %rax
    a.emit(b"\x0f\x95\xc1")  # setne %cl
    a.mov_rip_ecx(ADDR_GSEND_OFF)  # movl %ecx, g_gsend_off(%rip)
    a.label("t1_checked")
    a.emit(b"\x85\xc9")  # testl %ecx, %ecx
    a.jcc_label(b"\x75", "t1_fallback")  # jne t1_fallback

    # Try GSEND: class_getMethodImplementation(cls, sel) -> ___arm2x86_objc_imp_target
    a.emit(b"\x48\x8b\xbd\xa8\xf7\xff\xff")  # movq -0x858(%rbp), %rdi
    a.emit(b"\x48\x85\xff")  # testq %rdi, %rdi
    a.jcc_label(b"\x74", "t1_fallback")  # je t1_fallback
    a.emit(b"\x4c\x89\xfe")  # movq %r15, %rsi
    a.call_abs(ADDR_CLASS_GET_IMP)  # callq _class_getMethodImplementation
    a.emit(b"\x48\x89\xc7")  # movq %rax, %rdi
    a.call_abs(ADDR_OBJC_IMP_TARGET)  # callq ___arm2x86_objc_imp_target
    a.emit(b"\x48\x85\xc0")  # testq %rax, %rax
    a.jcc_label(b"\x74", "t1_fallback")  # je t1_fallback
    a.jmp_abs(ADDR_EPILOGUE_GSEND)  # jmp 0x400248ab2

    a.label("t1_fallback")
    a.emit(b"\x48\x8b\xbd\xa8\xf7\xff\xff")  # movq -0x858(%rbp), %rdi
    a.emit(b"\x4c\x89\xfe")  # movq %r15, %rsi
    a.call_abs(ADDR_CLASS_GET_METHOD)  # callq _class_getInstanceMethod
    a.emit(b"\x49\x89\xc5")  # movq %rax, %r13
    a.emit(b"\x4c\x8b\xb5\x30\xf7\xff\xff")  # movq -0x8d0(%rbp), %r14
    a.jmp_abs(ADDR_CACHE_MISS_CONT)  # jmp 0x400248d4d
    return a.finalize()


def build_trampoline2(va: int) -> bytes:
    a = AsmBuilder(va)
    # Save super_cls in -0x858(%rbp)
    a.emit(b"\x4c\x89\xad\xa8\xf7\xff\xff")  # movq %r13, -0x858(%rbp)
    # If super->receiver == nil, skip GSEND
    a.emit(b"\x48\x83\xbd\x00\xf7\xff\xff\x00")  # cmpq $0, -0x900(%rbp)
    a.jcc_label(b"\x74", "t2_fallback")  # je t2_fallback

    # Check g_gsend_off at 0x400339a90
    a.mov_ecx_rip(ADDR_GSEND_OFF)
    a.emit(b"\x85\xc9")  # testl %ecx, %ecx
    a.jcc_label(b"\x79", "t2_checked")  # jns t2_checked
    a.lea_rdi_rip(ADDR_ENV_NAME)  # leaq "A2X_GSEND_OFF"(%rip), %rdi
    a.call_abs(ADDR_GETENV)  # callq _getenv
    a.emit(b"\x31\xc9")  # xorl %ecx, %ecx
    a.emit(b"\x48\x85\xc0")  # testq %rax, %rax
    a.emit(b"\x0f\x95\xc1")  # setne %cl
    a.mov_rip_ecx(ADDR_GSEND_OFF)  # movl %ecx, g_gsend_off(%rip)
    a.label("t2_checked")
    a.emit(b"\x85\xc9")  # testl %ecx, %ecx
    a.jcc_label(b"\x75", "t2_fallback")  # jne t2_fallback

    # Try GSEND with super_cls (%r13) and sel (%r15)
    a.emit(b"\x4c\x89\xef")  # movq %r13, %rdi
    a.emit(b"\x4c\x89\xfe")  # movq %r15, %rsi
    a.call_abs(ADDR_CLASS_GET_IMP)  # callq _class_getMethodImplementation
    a.emit(b"\x48\x89\xc7")  # movq %rax, %rdi
    a.call_abs(ADDR_OBJC_IMP_TARGET)  # callq ___arm2x86_objc_imp_target
    a.emit(b"\x48\x85\xc0")  # testq %rax, %rax
    a.jcc_label(b"\x74", "t2_fallback")  # je t2_fallback

    # Update rf->x[0] = super->receiver
    a.emit(b"\x48\x8b\x8d\x00\xf7\xff\xff")  # movq -0x900(%rbp), %rcx
    a.emit(b"\x48\x8b\x95\x80\xf7\xff\xff")  # movq -0x880(%rbp), %rdx
    a.emit(b"\x48\x89\x0a")  # movq %rcx, (%rdx)
    a.jmp_abs(ADDR_EPILOGUE_GSEND)  # jmp 0x400248ab2

    a.label("t2_fallback")
    a.emit(b"\x4c\x89\xef")  # movq %r13, %rdi
    a.emit(b"\x4c\x89\xfe")  # movq %r15, %rsi
    a.call_abs(ADDR_CLASS_GET_METHOD)  # callq _class_getInstanceMethod
    a.emit(b"\x49\x89\xc5")  # movq %rax, %r13
    a.jmp_abs(ADDR_SUPER2_CONT)  # jmp 0x400248d4a
    return a.finalize()


def make_jmp_patch(from_va: int, to_va: int, total_len: int) -> bytes:
    rel = to_va - (from_va + 5)
    assert -0x80000000 <= rel <= 0x7FFFFFFF
    patch = b"\xe9" + struct.pack("<i", rel)
    assert len(patch) <= total_len
    return patch + b"\x90" * (total_len - len(patch))


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Patch a2xhost-mac.unsigned so objc_msgSend cache-miss and "
            "objc_msgSendSuper2 try direct GSEND before falling back to libffi "
            "(fixes Finder window and .dmg copy crashes)."
        )
    )
    parser.add_argument("input", help="Path to stock a2xhost-mac.unsigned")
    parser.add_argument("output", help="Path to write a2xhost-mac.patched.unsigned")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    src_path = args.input
    dst_path = args.output

    with open(src_path, "rb") as f:
        data = bytearray(f.read())

    s1_off = SITE1_VA - VM_BASE
    s2_off = SITE2_VA - VM_BASE
    t1_off = T1_VA - VM_BASE
    t2_off = T2_VA - VM_BASE
    slack_end_off = SLACK_END_VA - VM_BASE

    assert bytes(data[s1_off : s1_off + len(SITE1_ORIG)]) == SITE1_ORIG, "Site 1 bytes mismatch!"
    assert bytes(data[s2_off : s2_off + len(SITE2_ORIG)]) == SITE2_ORIG, "Site 2 bytes mismatch!"
    assert all(b == 0 for b in data[t1_off:slack_end_off]), "Slack space is not all zeros!"

    t1 = build_trampoline1(T1_VA)
    t2 = build_trampoline2(T2_VA)
    print(f"Trampoline 1 size: {len(t1)} bytes (0x{T1_VA:x}..0x{T1_VA + len(t1):x})")
    print(f"Trampoline 2 size: {len(t2)} bytes (0x{T2_VA:x}..0x{T2_VA + len(t2):x})")
    assert T1_VA + len(t1) <= T2_VA, "Trampoline 1 overlaps Trampoline 2!"
    assert T2_VA + len(t2) <= SLACK_END_VA, "Trampoline 2 overflows slack!"

    p1 = make_jmp_patch(SITE1_VA, T1_VA, len(SITE1_ORIG))
    p2 = make_jmp_patch(SITE2_VA, T2_VA, len(SITE2_ORIG))

    data[s1_off : s1_off + len(p1)] = p1
    data[s2_off : s2_off + len(p2)] = p2
    data[t1_off : t1_off + len(t1)] = t1
    data[t2_off : t2_off + len(t2)] = t2

    os.makedirs(os.path.dirname(os.path.abspath(dst_path)), exist_ok=True)
    with open(dst_path, "wb") as f:
        f.write(data)
    os.chmod(dst_path, 0o755)
    print(f"Wrote patched unsigned binary: {dst_path} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
