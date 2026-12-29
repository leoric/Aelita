"""Packs and checks the keys declared in Secrets.xcconfig.template.

pack writes IntegrationKeys.bin: a version byte (1), a random 32-byte mask, then a JSON object XORed
with that mask. This is obfuscation, not protection.

check fails if a key name is in the built app's Info.plist, or a value is readable in its Info.plist,
executable or IntegrationKeys.bin.

Usage: python3 -I integration-keys.py pack <Secrets.xcconfig.template> <Secrets.xcconfig> <output>
       python3 -I integration-keys.py check <App.app> <Secrets.xcconfig>
"""

import json
import os
import plistlib
import sys


def read_assignments(path):
    values = {}
    with open(path, encoding="utf-8") as config:
        for number, line in enumerate(config, 1):
            # As in xcconfig, `//` starts a comment anywhere on a line.
            line = line.split("//", 1)[0].strip()
            if not line:
                continue
            name, separator, value = (part.strip() for part in line.partition("="))
            if not separator or not name.isidentifier():
                # Never echo the line: it may hold a key, and build logs get shared.
                sys.exit(f"error: {path}:{number}: expected a plain NAME = value line")
            values[name] = value
    return values


def pack(template, secrets, output):
    configured = read_assignments(secrets)
    values = {name: configured.get(name, "") for name in read_assignments(template)}

    mask = os.urandom(32)
    body = json.dumps(values, separators=(",", ":")).encode("utf-8")
    with open(output, "wb") as out:
        out.write(bytes([1]) + mask + bytes(b ^ mask[i % len(mask)] for i, b in enumerate(body)))


def read_bytes(path):
    with open(path, "rb") as file:
        return file.read()


def check(app, secrets):
    names = read_assignments(secrets + ".template")
    configured = read_assignments(secrets)

    contents = os.path.join(app, "Contents")
    with open(os.path.join(contents, "Info.plist"), "rb") as file:
        info = plistlib.load(file)
    plist = plistlib.dumps(info, fmt=plistlib.FMT_XML)
    executable = read_bytes(os.path.join(contents, "MacOS", info["CFBundleExecutable"]))
    packed = read_bytes(os.path.join(contents, "Resources", "IntegrationKeys.bin"))

    failures = []
    for name in names:
        if name.encode() in plist:
            failures.append(f"{name} appears in Info.plist")
        value = configured.get(name, "")
        # info is searched too, as XML escapes characters such as `&`.
        if value and (value in repr(info) or any(value.encode() in data for data in (plist, executable, packed))):
            failures.append(f"the value of {name} is readable in the app")

    if failures:
        sys.exit("\n".join(f"FAIL: {failure}" for failure in failures))
    print("OK: no readable secrets")


def main():
    commands = {"pack": (pack, 3), "check": (check, 2)}
    command, count = commands.get(sys.argv[1] if len(sys.argv) > 1 else "", (None, 0))
    if command is None or len(sys.argv) != count + 2:
        sys.exit(__doc__)
    command(*sys.argv[2:])


if __name__ == "__main__":
    main()
