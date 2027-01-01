#!/usr/bin/env python3
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]

def fail(message: str) -> None:
    print(f"::error::{message}")
    raise SystemExit(1)

def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")

cargo = re.search(r'^version = "([^"]+)"', read("Cargo.toml"), re.M)
pub = re.search(r'^version: ([0-9.]+)\+', read("flutter/pubspec.yaml"), re.M)
workflow = re.search(r'^  VERSION: "([^"]+)"', read(".github/workflows/flutter-build.yml"), re.M)
pkg = re.search(r'^pkgver=([^\s]+)', read("res/PKGBUILD"), re.M)
versions = {
    "Cargo.toml": cargo.group(1) if cargo else None,
    "flutter/pubspec.yaml": pub.group(1) if pub else None,
    "flutter-build.yml": workflow.group(1) if workflow else None,
    "res/PKGBUILD": pkg.group(1) if pkg else None,
}
if None in versions.values():
    fail(f"MirvDesk version metadata is missing: {versions}")
# From 1.7.1 releases use normal X.Y.Z everywhere.
# Historical 1.7.0-N tags needed a base X.Y.Z in Flutter and Arch.
base = versions["Cargo.toml"].split("-", 1)[0]
if (versions["flutter-build.yml"] != versions["Cargo.toml"]
        or versions["flutter/pubspec.yaml"] != base
        or versions["res/PKGBUILD"] != base):
    fail(f"MirvDesk version metadata is inconsistent: {versions}")

locked = re.search(
    r'\[\[package\]\]\nname = "rustdesk"\nversion = "([^"]+)"',
    read("Cargo.lock"),
)
if not locked or locked.group(1) != versions["Cargo.toml"]:
    fail("Cargo.lock version metadata is inconsistent with Cargo.toml")

for spec in [
    "res/rpm.spec",
    "res/rpm-suse.spec",
    "res/rpm-flutter.spec",
    "res/rpm-flutter-suse.spec",
]:
    match = re.search(r'^Version:\s+([^\s]+)', read(spec), re.M)
    if not match or match.group(1) != base:
        fail(f"RPM version metadata is inconsistent in {spec}")

for recipe in [
    "appimage/AppImageBuilder-x86_64.yml",
    "appimage/AppImageBuilder-aarch64.yml",
]:
    match = re.search(r'^    version:\s+([^\s]+)$', read(recipe), re.M)
    if not match or match.group(1) != base:
        fail(f"AppImage version metadata is inconsistent in {recipe}")

if f"**{base}**:" not in read(".github/workflows/flutter-tag.yml"):
    fail(f"Release notes in flutter-tag.yml are missing the {base} entry")

build_rs = read("build.rs")
if 'MIRVDESK_SERVER_URL' not in build_rs or 'must not be empty' not in build_rs:
    fail("build.rs no longer enforces MIRVDESK_SERVER_URL")

for workflow_path in [
    ".github/workflows/flutter-build.yml",
    ".github/workflows/flutter-build-win_lin_and.yml",
]:
    text = read(workflow_path)
    arch_jobs = text.count("rustdesk-org/run-on-arch-action@")
    propagated = text.count("--env MIRVDESK_SERVER_URL")
    if arch_jobs != propagated:
        fail(f"{workflow_path}: MIRVDESK_SERVER_URL reaches {propagated}/{arch_jobs} run-on-arch containers")

for path in ROOT.rglob("*"):
    if not path.is_file() or ".git" in path.parts or "target" in path.parts:
        continue
    if path.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp", ".ico", ".dll", ".so", ".a"}:
        continue
    try:
        text = path.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        continue
    project_server = "desk" + ".mirv.top"
    if project_server in text:
        fail(f"hard-coded project server found in {path.relative_to(ROOT)}")

print(f"MirvDesk repository invariants OK (version {next(iter(versions.values()))})")
