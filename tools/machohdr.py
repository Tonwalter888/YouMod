#!/usr/bin/env python3

import os
import sys
import json
import struct
import shutil
import subprocess
from pathlib import Path

HDR = 32
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_CODE_SIGNATURE = 0x1D

DYLIB_CMDS = (
    LC_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB
)

WORK = Path(".ci")
LOADER = "TweakLoader.dylib"

TWEAKLOADER_C = r'''
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include "tweaks.h"

__attribute__((constructor))
static void tweakloader_init(void) {
    Dl_info info;

    if (!dladdr((const void *)&tweakloader_init, &info)
        || !info.dli_fname)
        return;

    char dir[1024];
    strlcpy(dir, info.dli_fname, sizeof(dir));

    char *slash = strrchr(dir, '/');

    if (!slash)
        return;

    *slash = '\0';

    for (int i = 0; kTweaks[i]; i++) {
        char path[1400];

        snprintf(
            path,
            sizeof(path),
            "%s/%s",
            dir,
            kTweaks[i]
        );

        if (!dlopen(path, RTLD_NOW | RTLD_GLOBAL)) {
            fprintf(
                stderr,
                "[TweakLoader] %s: %s\n",
                kTweaks[i],
                dlerror()
            );
        }
    }
}
'''


def command_type(command):
    return struct.unpack_from("<I", command, 0)[0]


def parse(data):
    if len(data) < HDR:
        sys.exit("Invalid Mach-O header")

    magic, _, _, _, ncmds, sizeofcmds, _, _ = \
        struct.unpack_from("<IiiIIIII", data, 0)

    if magic != 0xFEEDFACF:
        sys.exit("Thin 64-bit Mach-O expected")

    end = HDR + sizeofcmds

    if end > len(data):
        sys.exit("Invalid Mach-O load command size")

    commands = []
    offset = HDR

    for _ in range(ncmds):
        if offset + 8 > end:
            sys.exit("Invalid Mach-O load command")

        _, size = struct.unpack_from("<II", data, offset)

        if size < 8 or size % 8 or offset + size > end:
            sys.exit("Invalid load command size")

        commands.append(bytes(data[offset:offset + size]))
        offset += size

    if offset != end:
        sys.exit("Mach-O load command size mismatch")

    return sizeofcmds, commands


def first_content(commands):
    offsets = []

    for command in commands:
        if command_type(command) != LC_SEGMENT_64:
            continue

        if len(command) < 72:
            sys.exit("Invalid LC_SEGMENT_64")

        nsects = struct.unpack_from("<I", command, 64)[0]

        if 72 + nsects * 80 > len(command):
            sys.exit("Invalid Mach-O section table")

        for i in range(nsects):
            offset = struct.unpack_from(
                "<I",
                command,
                72 + i * 80 + 48
            )[0]

            if offset:
                offsets.append(offset)

    if not offsets:
        sys.exit("Unable to locate Mach-O content")

    return min(offsets)


def dylib_name(command):
    if len(command) < 24:
        sys.exit("Invalid dylib load command")

    offset = struct.unpack_from("<I", command, 8)[0]

    if offset < 24 or offset >= len(command):
        sys.exit("Invalid dylib name offset")

    return command[offset:].split(b"\0", 1)[0].decode()


def build_load(name):
    raw = name.encode() + b"\0"
    size = (24 + len(raw) + 7) & ~7

    return struct.pack(
        "<IIIIII",
        LC_LOAD_DYLIB,
        size,
        24,
        2,
        0x10000,
        0x10000
    ) + raw.ljust(size - 24, b"\0")


def report(path):
    path = Path(path)

    sizeofcmds, commands = parse(path.read_bytes())

    first = first_content(commands)
    end = HDR + sizeofcmds
    room = first - end

    nlibs = sum(
        command_type(command) in DYLIB_CMDS
        for command in commands
    )

    print(
        f"  {path.name}: "
        f"load commands up to {end:#x}, "
        f"first content at {first:#x}, "
        f"room {room} bytes, "
        f"{nlibs} linked dylibs",
        flush=True
    )

    return room


def compact(orig_path, new_path, frameworks, loader, list_out):
    orig_path = Path(orig_path)
    new_path = Path(new_path)
    frameworks = Path(frameworks)
    list_out = Path(list_out)

    original = orig_path.read_bytes()
    new = bytearray(new_path.read_bytes())

    orig_size, orig_commands = parse(original)
    new_size, new_commands = parse(new)

    first = first_content(new_commands)
    old_end = HDR + new_size

    if first_content(orig_commands) != first:
        sys.exit("Original and injected Mach-O layouts differ")

    if HDR + orig_size > first:
        sys.exit("Original Mach-O header already overflows")

    pool = list(orig_commands)
    kept = []
    removed = []

    for command in new_commands:
        if command in pool:
            pool.remove(command)
            kept.append(command)
            continue

        if command_type(command) in DYLIB_CMDS:
            name = os.path.basename(dylib_name(command))

            if (
                name.endswith(".dylib")
                and name != loader
                and (frameworks / name).is_file()
            ):
                removed.append(name)
                continue

        kept.append(command)

    if not removed:
        sys.exit("No injected dylib to compact")

    loader_command = build_load("@rpath/" + loader)

    if (
        kept
        and command_type(kept[-1]) == LC_CODE_SIGNATURE
    ):
        kept.insert(len(kept) - 1, loader_command)
    else:
        kept.append(loader_command)

    body = b"".join(kept)

    if HDR + len(body) > first:
        sys.exit("Compacted load commands still overflow")

    if old_end > first:
        if old_end > len(original):
            sys.exit("Unable to restore overwritten content")

        new[first:old_end] = original[first:old_end]

    new[HDR:first] = (
        body + bytes(first - HDR - len(body))
    )

    struct.pack_into(
        "<II",
        new,
        16,
        len(kept),
        len(body)
    )

    new_path.write_bytes(new)

    list_out.parent.mkdir(parents=True, exist_ok=True)
    list_out.write_text("\n".join(removed) + "\n")

    print(
        f"  {len(removed)} dylibs removed "
        f"from the load commands, 1 loader added",
        flush=True
    )


def write_tweaks_header(list_path, header_path):
    names = Path(list_path).read_text().splitlines()

    with Path(header_path).open("w") as out:
        out.write("static const char *const kTweaks[] = {\n")

        for name in names:
            if name:
                out.write(f"    {json.dumps(name)},\n")

        out.write("    0\n};\n")


def sdk_version(path):
    version = path.name.removeprefix(
        "iPhoneOS"
    ).removesuffix(".sdk")

    try:
        return tuple(int(part) for part in version.split("."))
    except ValueError:
        return (0,)


def get_toolchain():
    theos_env = os.environ.get("THEOS")

    if not theos_env:
        sys.exit("THEOS environment variable is not set")

    theos = Path(theos_env).expanduser().resolve()

    toolchain = (
        theos / "toolchain" / "linux" / "iphone" / "bin"
    )

    clang = toolchain / "clang"

    if not clang.is_file():
        sys.exit(f"Clang not found: {clang}")

    sdk_root = theos / "sdks"

    sdks = [
        sdk for sdk in sdk_root.glob("iPhoneOS*.sdk")
        if sdk.is_dir()
    ]

    if not sdks:
        sys.exit(f"No iPhoneOS SDK found in {sdk_root}")

    sdk = max(sdks, key=sdk_version)

    return clang, sdk, toolchain


def build_loader(frameworks):
    frameworks = Path(frameworks).resolve()

    clang, sdk, toolchain = get_toolchain()

    source = (WORK / "TweakLoader.c").resolve()
    output = frameworks / LOADER

    source.write_text(TWEAKLOADER_C)

    env = os.environ.copy()

    env["PATH"] = (
        str(toolchain)
        + os.pathsep
        + env.get("PATH", "")
    )

    env["SDKROOT"] = str(sdk)

    print(f"  Clang: {clang}", flush=True)
    print(f"  SDK: {sdk.name}", flush=True)
    print("  Building TweakLoader.dylib...", flush=True)

    subprocess.run([
        str(clang),
        "-target", "arm64-apple-ios14.0",
        "-isysroot", str(sdk),
        "-B" + str(toolchain),
        "-dynamiclib",
        "-O2",
        "-install_name", "@rpath/" + LOADER,
        "-I", str(WORK.resolve()),
        "-o", str(output),
        str(source)
    ], env=env, check=True)

    if not output.is_file():
        sys.exit("Failed to build TweakLoader.dylib")

    data = output.read_bytes()

    if len(data) < HDR:
        sys.exit("Invalid TweakLoader binary")

    magic, cpu, _, filetype = struct.unpack_from(
        "<IiiI", data, 0
    )

    if (
        magic != 0xFEEDFACF
        or cpu != 0x0100000C
        or filetype != 0x6
    ):
        sys.exit("TweakLoader is not an ARM64 Mach-O dylib")

    print(f"  Built {output.name}", flush=True)


def check(orig_path, stage_ipa, out_ipa):
    orig_path = Path(orig_path).resolve()
    stage_ipa = Path(stage_ipa).resolve()
    out_ipa = Path(out_ipa).resolve()

    WORK.mkdir(parents=True, exist_ok=True)

    staged = Path("staged").resolve()

    shutil.rmtree(staged, ignore_errors=True)

    subprocess.run([
        "unzip",
        "-q",
        str(stage_ipa),
        "-d",
        str(staged)
    ], check=True)

    app = staged / "Payload" / "YouTube.app"
    exe = app / "YouTube"
    frameworks = app / "Frameworks"

    print(
        "Mach-O header room (before, then after injection):",
        flush=True
    )

    if report(orig_path) < 0:
        sys.exit(1)

    if report(exe) >= 0:
        print("Enough room: no compaction needed.")

    else:
        print(
            "::warning::The load commands overflow "
            "into the code: compacting the injected dylibs.",
            flush=True
        )

        removed_txt = WORK / "removed.txt"

        compact(
            orig_path,
            exe,
            frameworks,
            LOADER,
            removed_txt
        )

        write_tweaks_header(
            removed_txt,
            WORK / "tweaks.h"
        )

        build_loader(frameworks)

        print("Mach-O header room after compaction:")

        if report(exe) < 0:
            sys.exit(1)

    out_ipa.parent.mkdir(parents=True, exist_ok=True)
    out_ipa.unlink(missing_ok=True)

    subprocess.run([
        "zip",
        "-qry",
        str(out_ipa),
        "."
    ], cwd=staged, check=True)

    print(f"Output IPA: {out_ipa}", flush=True)


def main():
    args = sys.argv[1:]

    if len(args) == 2 and args[0] == "margin":
        return 0 if report(args[1]) >= 0 else 1

    if len(args) == 6 and args[0] == "compact":
        compact(*args[1:])
        return 0

    if len(args) == 4 and args[0] == "check":
        check(*args[1:])
        return 0

    print(
        "Usage:\n"
        "  machohdr.py margin <exe>\n"
        "  machohdr.py compact <orig_exe> <cyan_exe> "
        "<Frameworks> <loader.dylib> <output_list>\n"
        "  machohdr.py check <orig_exe> <stage_ipa> <out_ipa>",
        file=sys.stderr
    )

    return 1


if __name__ == "__main__":
    sys.exit(main())
