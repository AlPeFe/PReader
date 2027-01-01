#!/usr/bin/env python3
"""Package and verify ready-to-install PReader Kobo Clara Colour ZIP bundles.

Overlays ONLY PReader's explicit manifest of modified/added Lua files, bundled
plugins (`komga.koplugin`, `library.koplugin`), Kobo Clara Colour Kaleido 3
engine, security fixes, branding assets, NickelMenu config, and KFMon config
onto upstream KOReader v2026.07.1's prebuilt ARM Kobo binary zip
(`koreader-kobo-*.zip` or `koreader-kobov5-*.zip`) — leaving all untouched
upstream Lua files 100% ABI-matched to the bundled C/C++ libraries.
"""

import argparse
import hashlib
import os
import posixpath
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path, PurePosixPath
from typing import Optional


# Explicit manifest of PReader's modified/added individual files.
# Never blindly overwrite untouched upstream frontend/ files (preserves 100% ABI match with v2026.07.1 .so binaries).
PREADER_OVERLAY_FILES = [
    # Root files
    "reader.lua",
    "defaults.lua",
    "README.md",
    # Core frontend & security/i18n modules
    "frontend/gettext.lua",
    "frontend/httpasync.lua",
    "frontend/luasettings.lua",
    "frontend/pluginloader.lua",
    "frontend/socketutil.lua",
    "frontend/device/generic/device.lua",
    # Kaleido 3 & Manga / Webtoon engine
    "frontend/document/doccache.lua",
    "frontend/document/document.lua",
    "frontend/ui/kaleido_manga.lua",
    "frontend/ui/preader_i18n.lua",
    "frontend/ui/otamanager.lua",
    "frontend/ui/quickstart.lua",
    "frontend/ui/elements/common_exit_menu_table.lua",
    "frontend/ui/elements/common_info_menu_table.lua",
    "frontend/ui/elements/filemanager_menu_order.lua",
    "frontend/ui/elements/reader_menu_order.lua",
    # FileManager & Reader modules
    "frontend/apps/filemanager/filemanager.lua",
    "frontend/apps/filemanager/filemanagermenu.lua",
    "frontend/apps/filemanager/filemanagerutil.lua",
    "frontend/apps/reader/readerui.lua",
    "frontend/apps/reader/modules/readerback.lua",
    "frontend/apps/reader/modules/readerdictionary.lua",
    "frontend/apps/reader/modules/readerfooter.lua",
    "frontend/apps/reader/modules/readerhighlight.lua",
    "frontend/apps/reader/modules/readerhinting.lua",
    "frontend/apps/reader/modules/readermanga.lua",
    "frontend/apps/reader/modules/readerpaging.lua",
    "frontend/apps/reader/modules/readerview.lua",
    "frontend/apps/reader/modules/readerzooming.lua",
    # Hardened upstream plugins
    "plugins/archiveviewer.koplugin/main.lua",
    "plugins/cloudstorage.koplugin/cloudstorage.lua",
    "plugins/httpinspector.koplugin/main.lua",
    # PReader branding icons
    "resources/koreader.png",
    "resources/koreader.svg",
]

# Full PReader-owned plugin directories overlaid cleanly as a tree
PREADER_OVERLAY_PLUGIN_DIRS = [
    "plugins/komga.koplugin",
    "plugins/library.koplugin",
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

REQUIRED_EXEC_ENTRIES = [
    "koreader.sh",
    "preader.sh",
    "reader.lua",
]

REQUIRED_APP_FILES = [
    "reader.lua",
    "koreader.sh",
    "preader.sh",
    "git-rev",
    "data/ca-bundle.crt",
    "frontend/ui/kaleido_manga.lua",
    "frontend/ui/preader_i18n.lua",
    "frontend/socketutil.lua",
    "frontend/httpasync.lua",
    "frontend/luasettings.lua",
    "plugins/komga.koplugin/main.lua",
    "plugins/komga.koplugin/_meta.lua",
    "plugins/library.koplugin/main.lua",
    "plugins/library.koplugin/_meta.lua",
]

REQUIRED_ROOT_FILES = [
    "nm/preader",
    "kfmon/config/preader.ini",
    "preader.png",
]


def get_git_rev(repo_dir: Path, suffix: str) -> str:
    try:
        sha = subprocess.check_output(
            ["git", "rev-parse", "--short", "HEAD"],
            cwd=str(repo_dir),
            text=True,
        ).strip()
    except Exception:
        sha = "0000000"
    # Must match KOReader's frontend/version.lua regex:
    #   v(%d%d%d%d)%.(%d%d)%.?(%d?%d?)-?(%d*)  and  -%d*-g(%x*)[%d_%-]*  and  _([a-z][^_]*)
    # so Version:getShortVersion(), getNormalizedVersion(), and getCurrentPlatform() never return nil/crash.
    return f"v2026.07.3-PReader-0-g{sha}_{suffix}"


def compute_sha256(file_path: Path) -> str:
    h = hashlib.sha256()
    with open(file_path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def is_safe_zip_member(info: zipfile.ZipInfo) -> bool:
    name = info.filename
    if not name or "\x00" in name:
        return False
    # Reject Windows separators or drive letters
    if "\\" in name:
        return False
    if len(name) >= 2 and name[1] == ":":
        return False
    # Reject absolute paths
    if name.startswith("/") or os.path.isabs(name):
        return False
    # Reject any '..' traversal segment (raw or normalized)
    parts = PurePosixPath(name).parts
    if ".." in parts:
        return False
    norm = posixpath.normpath(name)
    if norm == ".." or norm.startswith("../") or norm.startswith("/"):
        return False
    # Reject symlinks inside zip archives (prevents symlink-based Zip Slip)
    mode = info.external_attr >> 16
    if stat.S_ISLNK(mode):
        return False
    return True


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


def apply_preader_overlay(repo_dir: Path, app_dir: Path, include_kobo_scripts: bool = True) -> int:
    """Apply ONLY PReader's explicit manifest of modified/added files onto an extracted KOReader dir."""
    overlaid = 0
    for rel_file in PREADER_OVERLAY_FILES:
        src_f = repo_dir / rel_file
        if not src_f.is_file():
            raise FileNotFoundError(f"Expected PReader overlay file missing: {src_f}")
        dst_f = app_dir / rel_file
        dst_f.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_f, dst_f)
        overlaid += 1

    for rel_dir in PREADER_OVERLAY_PLUGIN_DIRS:
        src_d = repo_dir / rel_dir
        if not src_d.is_dir():
            raise FileNotFoundError(f"Expected PReader plugin directory missing: {src_d}")
        overlaid += copy_tree_overlay(src_d, app_dir / rel_dir)

    if include_kobo_scripts:
        kobo_plat = repo_dir / "platform" / "kobo"
        for script_name in KOBO_SCRIPT_FILES:
            src_s = kobo_plat / script_name
            if src_s.is_file():
                dst_s = app_dir / script_name
                shutil.copy2(src_s, dst_s)
                os.chmod(dst_s, 0o755)
                overlaid += 1

    reader_lua = app_dir / "reader.lua"
    if reader_lua.is_file():
        os.chmod(reader_lua, 0o755)

    return overlaid


def adapt_launcher_config(text: str, install_folder: str) -> str:
    if install_folder == "preader":
        return text
    return text.replace(
        "/mnt/onboard/.adds/preader/preader.sh",
        f"/mnt/onboard/.adds/{install_folder}/preader.sh",
    )


def verify_package(zip_path: Path, install_folder: Optional[str] = None) -> dict:
    if not zip_path.is_file():
        raise FileNotFoundError(f"Package zip not found: {zip_path}")

    with zipfile.ZipFile(zip_path, "r") as zf:
        bad_crc = zf.testzip()
        if bad_crc is not None:
            raise RuntimeError(f"Corrupt ZIP entry (CRC mismatch): {bad_crc}")

        infos = zf.infolist()
        if not infos:
            raise RuntimeError("ZIP archive is empty")

        entries = {}
        for info in infos:
            if not is_safe_zip_member(info):
                raise ValueError(f"Unsafe Zip Slip entry detected: {info.filename}")
            entries[info.filename] = info

        # Auto-detect install folder if not provided
        if install_folder is None:
            if "preader/reader.lua" in entries:
                install_folder = "preader"
            elif "koreader/reader.lua" in entries:
                install_folder = "koreader"
            else:
                raise RuntimeError("Could not detect install folder (missing preader/reader.lua or koreader/reader.lua)")

        missing = []
        for rel in REQUIRED_APP_FILES:
            full_key = f"{install_folder}/{rel}"
            if full_key not in entries:
                missing.append(full_key)
        for rel in REQUIRED_ROOT_FILES:
            if rel not in entries:
                missing.append(rel)
        if missing:
            raise RuntimeError(f"Missing required files in {zip_path.name}: {', '.join(missing)}")

        bad_exec = []
        for rel in REQUIRED_EXEC_ENTRIES:
            full_key = f"{install_folder}/{rel}"
            mode = (entries[full_key].external_attr >> 16) & 0o777
            if (mode & 0o111) == 0:
                bad_exec.append(f"{full_key} (mode={oct(mode)})")
        if bad_exec:
            raise RuntimeError(f"Missing executable permissions in {zip_path.name}: {', '.join(bad_exec)}")

        # Check launcher configs reference the expected install folder
        expected_launcher = f"/mnt/onboard/.adds/{install_folder}/preader.sh"
        nm_text = zf.read("nm/preader").decode("utf-8", errors="replace")
        kfmon_text = zf.read("kfmon/config/preader.ini").decode("utf-8", errors="replace")
        if expected_launcher not in nm_text:
            raise RuntimeError(f"nm/preader does not reference {expected_launcher}")
        if expected_launcher not in kfmon_text:
            raise RuntimeError(f"kfmon/config/preader.ini does not reference {expected_launcher}")
        if "reboot_on_exit=false" not in kfmon_text:
            raise RuntimeError("kfmon/config/preader.ini is missing reboot_on_exit=false")

        # Ensure git-rev matches KOReader frontend/version.lua vYYYY.MM parser
        git_rev_text = zf.read(f"{install_folder}/git-rev").decode("utf-8", errors="replace").strip()
        if not (len(git_rev_text) >= 8 and git_rev_text[0] == "v" and git_rev_text[1:5].isdigit() and git_rev_text[5] == "." and git_rev_text[6:8].isdigit()):
            raise RuntimeError(f"git-rev '{git_rev_text}' does not match KOReader vYYYY.MM format required by frontend/version.lua")

    digest = compute_sha256(zip_path)
    return {
        "zip_path": str(zip_path),
        "install_folder": install_folder,
        "entries": len(entries),
        "sha256": digest,
    }


def write_sha256_file(sha_path: Path, digest: str, target_filename: str, update_existing: bool = False) -> None:
    line = f"{digest}  {target_filename}\n"
    if update_existing and sha_path.is_file():
        lines = [
            existing
            for existing in sha_path.read_text(encoding="utf-8").splitlines(keepends=True)
            if not existing.rstrip().endswith(f"  {target_filename}")
        ]
        lines.append(line)
        sha_path.write_text("".join(lines), encoding="utf-8")
    else:
        sha_path.parent.mkdir(parents=True, exist_ok=True)
        sha_path.write_text(line, encoding="utf-8")


def build_package(
    repo_dir: Path,
    base_zip: Path,
    out_zip: Path,
    target_suffix: str,
    install_folder: str,
    sha256_out: Optional[Path] = None,
) -> dict:
    if not base_zip.is_file():
        raise FileNotFoundError(f"Base Kobo zip not found: {base_zip}")

    with tempfile.TemporaryDirectory(prefix="preader_pkg_") as tmp:
        stage = Path(tmp) / "stage"
        stage.mkdir()

        # 1. Extract base ARM binary bundle with strict Zip Slip defense
        with zipfile.ZipFile(base_zip, "r") as zf:
            for info in zf.infolist():
                if not is_safe_zip_member(info):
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

        # 2. Overlay ONLY PReader's explicit manifest + bundled plugins + Kobo scripts
        overlaid = apply_preader_overlay(repo_dir, app_dir, include_kobo_scripts=True)

        # 3. Copy Kobo KFMon icon, NickelMenu config, and KFMon config at package root
        kobo_plat = repo_dir / "platform" / "kobo"
        kobo_icon = kobo_plat / "koreader.png"
        if kobo_icon.is_file():
            shutil.copy2(kobo_icon, stage / "preader.png")
            shutil.copy2(kobo_icon, stage / "koreader.png")
        nm_cfg = kobo_plat / "nm_preader"
        if nm_cfg.is_file():
            nm_dir = stage / "nm"
            nm_dir.mkdir(exist_ok=True)
            nm_text = adapt_launcher_config(nm_cfg.read_text(encoding="utf-8"), install_folder)
            (nm_dir / "preader").write_text(nm_text, encoding="utf-8")
        kfmon_cfg = kobo_plat / "kfmon_preader.ini"
        if kfmon_cfg.is_file():
            kfmon_dir = stage / "kfmon" / "config"
            kfmon_dir.mkdir(parents=True, exist_ok=True)
            kfmon_text = adapt_launcher_config(kfmon_cfg.read_text(encoding="utf-8"), install_folder)
            (kfmon_dir / "preader.ini").write_text(kfmon_text, encoding="utf-8")

        # 4. Update git-rev (KOReader vYYYY.MM compatible)
        git_rev = get_git_rev(repo_dir, target_suffix)
        (app_dir / "git-rev").write_text(git_rev + "\n", encoding="utf-8")

        # 5. Write output zip preserving Unix executable permissions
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

    # 6. Built-in post-build integrity self-check & SHA256 output
    result = verify_package(out_zip, install_folder=install_folder)
    digest = result["sha256"]

    sidecar_sha = Path(f"{out_zip}.sha256")
    write_sha256_file(sidecar_sha, digest, out_zip.name, update_existing=False)
    if sha256_out is not None:
        write_sha256_file(sha256_out, digest, out_zip.name, update_existing=True)

    size_mb = out_zip.stat().st_size / (1024 * 1024)
    print(f"[OK] Built {out_zip} ({size_mb:.2f} MiB, {total_entries} files, {overlaid} PReader overlays, rev={git_rev})")
    print(f"[SHA256] {digest}  {out_zip.name}")
    print(f"[VERIFY] Integrity check passed (folder={install_folder}, entries={result['entries']}, 0 Zip Slip entries)")
    return result


def run_repo_self_test(repo_dir: Path) -> None:
    """Synthetic CI self-test: verifies side-by-side build, drop-in build, untouched-file preservation, and Zip Slip rejection."""
    with tempfile.TemporaryDirectory(prefix="preader_selftest_") as tmp:
        tmp_path = Path(tmp)

        # Create minimal valid base Kobo zip including an untouched upstream file sentinel
        sentinel_content = b"-- UPSTREAM_V2026_07_1_CREDOCUMENT_SENTINEL\nreturn {}\n"
        base_zip = tmp_path / "base-kobo.zip"
        with zipfile.ZipFile(base_zip, "w") as zf:
            zf.writestr("koreader/data/ca-bundle.crt", "-----BEGIN CERTIFICATE-----\nDUMMY\n-----END CERTIFICATE-----\n")
            zf.writestr("koreader/frontend/document/credocument.lua", sentinel_content)
            zi = zipfile.ZipInfo("koreader/luajit")
            zi.external_attr = (0o755 | stat.S_IFREG) << 16
            zf.writestr(zi, b"ELF_STUB")

        # 1. Build & verify side-by-side mode (and verify untouched upstream credocument.lua was NOT overwritten!)
        out_sbs = tmp_path / "preader-sbs.zip"
        res_sbs = build_package(repo_dir, base_zip, out_sbs, "kobo", "preader")
        assert res_sbs["install_folder"] == "preader"
        assert Path(f"{out_sbs}.sha256").is_file()
        with zipfile.ZipFile(out_sbs, "r") as zf:
            assert zf.read("preader/frontend/document/credocument.lua") == sentinel_content, (
                "Untouched upstream file credocument.lua must NOT be overwritten by manifest overlay!"
            )

        # 2. Build & verify drop-in mode
        out_drop = tmp_path / "preader-dropin.zip"
        res_drop = build_package(repo_dir, base_zip, out_drop, "kobov5", "koreader")
        assert res_drop["install_folder"] == "koreader"

        # 3. Verify Zip Slip rejection on malicious base zips
        for label, bad_name in [
            ("dotdot", "../evil.sh"),
            ("nested-dotdot", "koreader/../../evil.sh"),
            ("absolute", "/etc/evil.sh"),
            ("backslash", "koreader\\..\\evil.sh"),
        ]:
            bad_zip = tmp_path / f"bad-{label}.zip"
            with zipfile.ZipFile(bad_zip, "w") as zf:
                zf.writestr(bad_name, "pwned")
            rejected = False
            try:
                build_package(repo_dir, bad_zip, tmp_path / f"out-{label}.zip", "kobo", "preader")
            except ValueError:
                rejected = True
            if not rejected:
                raise AssertionError(f"Zip Slip payload was NOT rejected: {bad_name}")

        print("[VERIFY] Packaging self-test passed (manifest-only overlay, side-by-side, drop-in, SHA256, and 4 Zip Slip payloads rejected)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build and verify PReader Kobo Clara Colour zip packages")
    parser.add_argument("--repo", type=Path, help="Path to PReader repo")
    parser.add_argument("--base-zip", type=Path, help="Base upstream koreader-kobo zip")
    parser.add_argument("--out", type=Path, help="Output PReader zip path")
    parser.add_argument("--target", default="kobo", choices=["kobo", "kobov5", "linux"], help="Target ABI suffix")
    parser.add_argument(
        "--mode",
        default="side-by-side",
        choices=["side-by-side", "drop-in"],
        help="Install layout mode: side-by-side (preader/) or drop-in (koreader/)",
    )
    parser.add_argument(
        "--install-folder",
        default=None,
        help="Override top-level install folder inside .adds/ (defaults to mode: preader or koreader)",
    )
    parser.add_argument(
        "--sha256-out",
        type=Path,
        default=None,
        help="Optional combined SHA256SUMS file to create/update alongside <out>.sha256",
    )
    parser.add_argument(
        "--apply-to-dir",
        type=Path,
        default=None,
        help="Apply PReader manifest overlay directly onto an extracted KOReader runtime dir (e.g. Linux x86_64 test runtime)",
    )
    parser.add_argument(
        "--verify-only",
        nargs="?",
        const="__SELF_TEST__",
        default=None,
        help="Verify an existing ZIP package (pass ZIP path), or omit path with --repo to run CI self-test",
    )
    args = parser.parse_args()

    if args.apply_to_dir is not None:
        if not args.repo:
            parser.error("--apply-to-dir requires --repo")
        overlaid = apply_preader_overlay(
            args.repo,
            args.apply_to_dir,
            include_kobo_scripts=(args.target != "linux"),
        )
        git_rev = get_git_rev(args.repo, args.target)
        (args.apply_to_dir / "git-rev").write_text(git_rev + "\n", encoding="utf-8")
        print(f"[OK] Applied {overlaid} PReader overlays to {args.apply_to_dir} (rev={git_rev})")
        return 0

    if args.verify_only is not None:
        if args.verify_only == "__SELF_TEST__":
            if not args.repo:
                parser.error("--verify-only without a ZIP path requires --repo for CI self-test")
            run_repo_self_test(args.repo)
            return 0
        zip_target = Path(args.verify_only)
        res = verify_package(zip_target, install_folder=args.install_folder)
        print(f"[VERIFY] OK: {zip_target} (folder={res['install_folder']}, entries={res['entries']}, sha256={res['sha256']})")
        return 0

    if not args.repo or not args.base_zip or not args.out:
        parser.error("--repo, --base-zip, and --out are required unless --verify-only or --apply-to-dir is used")

    install_folder = args.install_folder or ("preader" if args.mode == "side-by-side" else "koreader")
    build_package(
        args.repo,
        args.base_zip,
        args.out,
        args.target,
        install_folder,
        sha256_out=args.sha256_out,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
