#!/usr/bin/env python3
"""Static contract checks that do not need an Android SDK.

Verifies the manifest declares exactly the components and permissions the Kotlin
sources rely on, and that Flutter and Kotlin agree on the platform-channel method
names and argument keys. Run with: python3 scripts/verify-contracts.py
"""
from __future__ import annotations

import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ANDROID = "{http://schemas.android.com/apk/res/android}"
failures: list[str] = []


def check(condition: bool, message: str) -> None:
    if not condition:
        failures.append(message)


manifest = ET.parse(ROOT / "android/app/src/main/AndroidManifest.xml").getroot()
permissions = {node.get(ANDROID + "name") for node in manifest.findall("uses-permission")}
required = {
    "android.permission.INTERNET",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_SPECIAL_USE",
    "android.permission.POST_NOTIFICATIONS",
    "android.permission.WAKE_LOCK",
}
check(required <= permissions, f"manifest is missing {sorted(required - permissions)}")

application = manifest.find("application")
check(application is not None, "manifest has no <application>")
if application is not None:
    check(application.get(ANDROID + "extractNativeLibs") == "true",
          "extractNativeLibs must be true so the PIE .so entries are executable on disk")
    check(application.get(ANDROID + "allowBackup") == "false", "allowBackup must be false")
    check(application.get(ANDROID + "networkSecurityConfig") == "@xml/network_security_config",
          "loopback cleartext needs the explicit network security config")
    services = {s.get(ANDROID + "name"): s for s in application.findall("service")}
    service = services.get(".EngineService")
    check(service is not None, "EngineService is not declared")
    if service is not None:
        check(service.get(ANDROID + "exported") == "false", "EngineService must not be exported")
        check(service.get(ANDROID + "foregroundServiceType") == "specialUse",
              "EngineService must declare the specialUse foreground type")
        subtypes = [p.get(ANDROID + "value") for p in service.findall("property")
                    if p.get(ANDROID + "name") == "android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"]
        check(bool(subtypes) and bool(subtypes[0]), "specialUse services need a subtype property")
    activity = application.find("activity")
    check(activity is not None and activity.get(ANDROID + "exported") == "true",
          "launcher activity must be exported")

network = ET.parse(ROOT / "android/app/src/main/res/xml/network_security_config.xml").getroot()
base = network.find("base-config")
check(base is not None and base.get("cleartextTrafficPermitted") == "false",
      "cleartext must be disabled by default")

kotlin = "\n".join(p.read_text() for p in (ROOT / "android/app/src/main/kotlin/dev/orcamobile/app").glob("*.kt"))
dart = (ROOT / "lib/main.dart").read_text()

channel = re.search(r"MethodChannel\(['\"]([^'\"]+)['\"]\)", dart)
check(channel is not None, "Flutter does not create a MethodChannel")
if channel:
    check(f'"{channel.group(1)}"' in kotlin, f"Kotlin does not serve channel {channel.group(1)}")

dart_methods = set(re.findall(r"invoke(?:Map)?Method<[^>]*>\(\s*(?:'([A-Za-z]+)'|action)", dart))
dart_methods = {m for m in dart_methods if m}
kotlin_methods = set(re.findall(r'"([a-zA-Z]+)" ->', kotlin))
missing = dart_methods - kotlin_methods
check(not missing, f"Flutter calls methods Kotlin does not handle: {sorted(missing)}")
check("terminalStart" in kotlin_methods and "terminalRead" in kotlin_methods,
      "terminal channel methods are not wired")

arguments = {
    "task": 'argument<String>("task")',
    "bytes": 'argument<ByteArray>("bytes")',
    "after": 'argument<Number>("after")',
    "rows": 'call.int("rows")',
    "cols": 'call.int("cols")',
}
for key, needle in arguments.items():
    check(needle in kotlin, f"Kotlin does not read the '{key}' argument")

check('"specialUse"' not in dart, "unexpected platform type in Dart")
check("System.loadLibrary" not in kotlin, "the PIE executables must be launched, not loaded as JNI libraries")
for name in ("libproot.so", "liborca_pty.so"):
    check(f'"{name}"' in kotlin, f"Kotlin never launches {name}")

core = (ROOT / "lib/core/api.dart").read_text() + (ROOT / "lib/core/models.dart").read_text()
daemon = "".join(path.read_text() for path in (ROOT / "daemon").glob("*.ts"))
for route in ("/health", "/adapters", "/tasks", "/review", "/review-prompt", "/sessions", "/admit", "/started", "/finished", "/interrupt", "/events"):
    check(route in core, f"Dart client never calls {route}")
for key in ("revision", "files", "untracked", "seq", "prompt", "session", "exitCode"):
    check(f"'{key}'" in core, f"Dart client does not read '{key}'")
    check(f"{key}" in daemon, f"daemon never emits '{key}'")
check("/v1/adapters" in daemon and "review-prompt" in daemon, "daemon routes drifted from the Dart client")
check("package:flutter" not in core, "lib/core must stay Flutter-free for host tests")

gradle = (ROOT / "android/app/build.gradle.kts").read_text()
check('abiFilters.add("arm64-v8a")' in gradle, "only arm64-v8a is supported")
check("useLegacyPackaging = true" in gradle, "executable native entries need legacy packaging")
check("minSdk = 26" in gradle, "minSdk must stay at 26")

if failures:
    print("contract check failed:")
    for item in failures:
        print(f" - {item}")
    sys.exit(1)
print(f"contracts verified ({len(required)} permissions, {len(kotlin_methods)} channel methods)")
