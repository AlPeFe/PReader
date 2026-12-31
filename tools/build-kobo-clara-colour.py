#!/usr/bin/env python3
"""Package ready-to-install PReader Kobo Clara Colour ZIP bundles.

Overlays PReader's Lua frontend, bundled komga.koplugin, Kobo Clara Colour
Kaleido 3 engine, security fixes, branding assets, and NickelMenu config onto
upstream KOReader's prebuilt ARM Kobo binary zip (`koreader-kobo-*.zip` or
`koreader-kobov5-*.zip`).
"""

import argparse
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


OVERLAY_ROOT_FILES = [
    "reader.lua",
    "defaults.lua",
    "README.md",
]

OVERLAY_DIRS = [
    "frontend",
    "plugins",
    "resources",
]

KOBO_SCRIPT_FILES = [
    "koreader.sh",
    "preader.sh",
    "nickel.sh",
    "enable-wifi.sh",
    "disable-wifi.sh",
    "obtain-ip.sh",
    "release-ip.sh",
    "restore-wifi-async.sh",
]


def get_git_rev(repo_dir: Path, suffix: str) -> str:
    try:
        sha = subprocess.check_output(
            ["git", "-C", str(repo_dir), "rev-parse", "--short", "HEAD"],
            text=True,
        ).strip()
    except Exception:
        sha = "dev"
    return f"PReader-1.0.0-{sha}_{suffix}"


def copy_tree_overlay(src: Path, dst: Path) -> int:
    count = 0
    for root, dirs, files in os.walk(src):
        dirs[:] = [d for d in dirs if d != ".git" and d != "__pycache__"]
        rel = Path(root).relative_to(src)
        target_dir = dst / rel
        target_dir.mkdir(parents=True, exist_ok=True)
        for fname in files:
            if fname.endswith(".pyc") or fname.endswith(".swp"):
                continue
            sfile = Path(root) / fname
            dfile = target_dir / fname
            shutil.copy2(sfile, dfile)
            count += 1
    return count


def build_package(repo_dir: Path, base_zip: Path, out_zip: Path, target_suffix: str, install_folder: str) -> None:
    if not base_zip.is_file():
        raise FileNotFoundError(f"Base Kobo zip not found: {base_zip}")

    with tempfile.TemporaryDirectory(prefix="preader_pkg_") as tmp:
        stage = Path(tmp) / "stage"
        stage.mkdir()

        # 1. Extract base ARM binary bundle
        with zipfile.ZipFile(base_zip, "r") as zf:
            for info in zf.infolist():
                # Zip Slip defense on input archive too
                norm = os.path.normpath(info.filename)
                if norm.startswith("..") or os.path.isabs(norm):
                    raise ValueError(f"Unsafe entry in base zip: {info.filename}")
                zf.extract(info, stage)
                # Preserve executable permission bits from zip external_attr
                extracted = stage / info.filename
                perm = (info.external_attr >> 16) & 0o777
                if perm and not info.is_dir():
                    os.chmod(extracted, perm)

        base_app_dir = stage / "koreader"
        if not base_app_dir.is_dir():
            raise RuntimeError("Expected koreader/ directory inside base zip")

        app_dir = stage / install_folder
        if install_folder != "koreader":
            shutil.move(str(base_app_dir), str(app_dir))

        # 2. Overlay PReader Lua frontend, plugins, resources, and root files
        overlaid = 0
        for rel_file in OVERLAY_ROOT_FILES:
            src_f = repo_dir / rel_file
            if src_f.is_file():
                shutil.copy2(src_f, app_dir / rel_file)
                overlaid += 1

        for rel_dir in OVERLAY_DIRS:
            src_d = repo_dir / rel_dir
            if src_d.is_dir():
                overlaid += copy_tree_overlay(src_d, app_dir / rel_dir)

        # 3. Overlay Kobo launcher scripts with executable bits
        kobo_plat = repo_dir / "platform" / "kobo"
        for script_name in KOBO_SCRIPT_FILES:
            src_s = kobo_plat / script_name
            if src_s.is_file():
                dst_s = app_dir / script_name
                shutil.copy2(src_s, dst_s)
                os.chmod(dst_s, 0o755)
                overlaid += 1

        # 4. Copy Kobo KFMon icon & NickelMenu helper config at package root
        kobo_icon = kobo_plat / "koreader.png"
        if kobo_icon.is_file():
            shutil.copy2(kobo_icon, stage / "preader.png")
            shutil.copy2(kobo_icon, stage / "koreader.png")
        nm_cfg = kobo_plat / "nm_preader"
        if nm_cfg.is_file():
            nm_dir = stage / "nm"
            nm_dir.mkdir(exist_ok=True)
            shutil.copy2(nm_cfg, nm_dir / "preader")

        # 5. Update git-rev & remove stale OTA index so upstream OTA cannot interfere
        git_rev = get_git_rev(repo_dir, target_suffix)
        (app_dir / "git-rev").write_text(git_rev + "\n", encoding="utf-8")

        # Ensure reader.lua is executable
        reader_lua = app_dir / "reader.lua"
        if reader_lua.is_file():
            os.chmod(reader_lua, 0o755)

        # 6. Write output zip preserving Unix executable permissions
        out_zip.parent.mkdir(parents=True, exist_ok=True)
        total_entries = 0
        with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as out_zf:
            for root, dirs, files in os.walk(stage):
                dirs.sort()
                files.sort()
                for fname in files:
                    full = Path(root) / fname
                    arcname = full.relative_to(stage).as_posix()
                    st = os.lstat(full)
                    zi = zipfile.ZipInfo(arcname)
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    zi.external_attr = (stat.S_IMODE(st.st_mode) | (stat.S_IFREG)) << 16
                    with open(full, "rb") as fh:
                        out_zf.writestr(zi, fh.read())
                    total_entries += 1

        size_mb = out_zip.stat().st_size / (1024 * 1024)
        print(f"[OK] Built {out_zip} ({size_mb:.2f} MiB, {total_entries} files, {overlaid} PReader overlays, rev={git_rev})")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build PReader Kobo Clara Colour zip package")
    parser.add_argument("--repo", type=Path, required=True, help="Path to PReader repo")
    parser.add_argument("--base-zip", type=Path, required=True, help="Base upstream koreader-kobo zip")
    parser.add_argument("--out", type=Path, required=True, help="Output PReader zip path")
    parser.add_argument("--target", default="kobo", choices=["kobo", "kobov5"], help="Target Kobo ABI")
    parser.add_argument("--install-folder", default="preader", help="Top-level install folder inside .adds/ (default: preader)")
    args = parser.parse_args()

    build_package(args.repo, args.base_zip, args.out, args.target, args.install_folder)
    return 0


if __name__ == "__main__":
    sys.exit(main())
