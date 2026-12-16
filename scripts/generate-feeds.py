#!/usr/bin/env python3
"""Generate QNQ feeds and the update manifest only from a validated unsigned device IPA."""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import plistlib
import re
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "com.ooiua.hongguo.ios"
MIRRORS = {"gh-proxy": "https://gh-proxy.com/", "ghfast": "https://ghfast.top/"}
GENERATED = ("update.json", "source.json")
SOURCE_NAME = "红果独立版"


def announcement(repository: str) -> str:
    return (f"软件开源地址：https://github.com/{repository}，如在使用中遇到问题/建议需求，请提交issue，"
            "本仓库不提供签名功能，请自行使用签名安装")


class ValidationError(ValueError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValidationError(message)


def read_config(path: Path, tag: str | None = None) -> dict:
    config = json.loads(path.read_text(encoding="utf-8"))
    require(isinstance(config, dict), "Release.json must be an object")
    require(isinstance(config.get("version"), str) and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", config["version"]) is not None,
            "version must be a stable numeric X.Y.Z version")
    require(type(config.get("build")) is int and config["build"] > 0, "build must be a positive integer")
    require(isinstance(config.get("repository"), str) and re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", config["repository"]) is not None,
            "repository must be owner/name")
    require(isinstance(config.get("minimumOSVersion"), str) and re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", config["minimumOSVersion"]) is not None,
            "minimumOSVersion must be a numeric OS version")
    require(isinstance(config.get("releaseNotes"), list) and bool(config["releaseNotes"]) and
            all(isinstance(item, str) and item.strip() for item in config["releaseNotes"]), "releaseNotes must contain nonempty strings")
    if tag is not None:
        base_tag = "v" + config["version"]
        require(tag == base_tag or re.fullmatch(re.escape(base_tag) + r"-beta\.[1-9][0-9]*", tag) is not None,
                "Expected vX.Y.Z or vX.Y.Z-beta.N matching Configuration/Release.json (N >= 1)")
    return config


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def inspect_macho(binary: bytes, expected_minimum: str) -> None:
    require(len(binary) >= 32, "Missing/truncated Mach-O header")
    magic, cpu, _, file_type, commands, command_bytes, _, _ = struct.unpack_from("<8I", binary)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C and file_type == 2, "Expected a thin arm64 device executable")
    require(commands <= 4096 and command_bytes <= len(binary) - 32, "Invalid Mach-O load-command table")
    position, device_platform = 32, False
    expected = tuple(int(item) for item in expected_minimum.split("."))
    expected = (expected + (0, 0))[:3]
    for _ in range(commands):
        require(position + 8 <= 32 + command_bytes, "Truncated Mach-O command")
        command, size = struct.unpack_from("<II", binary, position)
        require(size >= 8 and size % 4 == 0 and size <= 32 + command_bytes - position, "Invalid Mach-O command length")
        require(command != 0x1D, "Signed IPA rejected: LC_CODE_SIGNATURE is present")
        if command == 0x32:  # LC_BUILD_VERSION
            require(size >= 24, "Truncated LC_BUILD_VERSION")
            platform, minimum = struct.unpack_from("<II", binary, position + 8)
            require(platform == 2, "Simulator/non-iOS executable rejected")
            actual = ((minimum >> 16) & 0xFFFF, (minimum >> 8) & 0xFF, minimum & 0xFF)
            require(actual == expected, "Mach-O deployment target disagrees with Release.json")
            device_platform = True
        position += size
    require(position == 32 + command_bytes and device_platform, "Missing/invalid device build-version command")


def ipa_filename(config: dict, tag: str | None = None) -> str:
    version = tag.removeprefix("v") if tag else config["version"]
    return f"Hongguo-iOS-{version}-unsigned.ipa"


def validate_ipa(path: Path, config: dict, *, tag: str | None = None, use_codesign: bool = True) -> dict:
    require(path.is_file(), "IPA file does not exist")
    require(path.name == ipa_filename(config, tag), "IPA filename disagrees with release version")
    require(path.stat().st_size > 0, "IPA is empty")
    try:
        with zipfile.ZipFile(path) as archive:
            entries = archive.infolist()
            names = [entry.filename for entry in entries]
            require(len(names) == len(set(names)), "Duplicate archive paths rejected")
            require(len(names) <= 20000 and sum(entry.file_size for entry in entries) <= 1024 * 1024 * 1024, "IPA archive exceeds validation limits")
            for entry in entries:
                item = PurePosixPath(entry.filename)
                require(not item.is_absolute() and ".." not in item.parts and "\\" not in entry.filename, "Unsafe archive path")
                require(not stat.S_ISLNK(entry.external_attr >> 16), "Archive symlinks rejected")
                require("_CodeSignature" not in item.parts and item.name != "embedded.mobileprovision", "Signed/provisioned bundle rejected")
            require(archive.testzip() is None, "IPA archive CRC verification failed")
            info_names = [name for name in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name)]
            require(info_names == ["Payload/Hongguo.app/Info.plist"], "Expected exactly Payload/Hongguo.app")
            prefix = "Payload/Hongguo.app/"
            info = plistlib.loads(archive.read(prefix + "Info.plist"))
            require(info.get("CFBundleIdentifier") == BUNDLE_ID, "Unexpected bundle identifier")
            require(info.get("CFBundleShortVersionString") == config["version"], "IPA version disagrees with Release.json")
            require(info.get("CFBundleVersion") == str(config["build"]), "IPA build disagrees with Release.json")
            require(info.get("MinimumOSVersion") == config["minimumOSVersion"], "IPA minimum OS disagrees with Release.json")
            require(info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"], "Expected iPhoneOS package")
            executable = info.get("CFBundleExecutable")
            require(isinstance(executable, str) and re.fullmatch(r"[A-Za-z0-9_.-]+", executable) is not None, "Invalid bundle executable")
            for resource in ("PureSign.js", "BufferRuntime.js", "Assets.car"):
                require(prefix + resource in names, f"Required packaged resource missing: {resource}")
            inspect_macho(archive.read(prefix + executable), config["minimumOSVersion"])
            if use_codesign and sys.platform == "darwin":
                with tempfile.TemporaryDirectory(prefix="hongguo-feed-verify-") as folder:
                    archive.extractall(folder)
                    command = subprocess.run(["/usr/bin/codesign", "-dv", str(Path(folder) / prefix)], capture_output=True, text=True, check=False)
                    require(command.returncode != 0 and "not signed at all" in command.stderr,
                            "codesign did not confirm an unsigned app")
    except (zipfile.BadZipFile, KeyError, plistlib.InvalidFileException, struct.error, OSError) as error:
        raise ValidationError("Invalid IPA: " + type(error).__name__) from error
    return {"version": config["version"], "build": config["build"], "minimumOSVersion": config["minimumOSVersion"],
            "bundleIdentifier": BUNDLE_ID, "sha256": file_sha256(path), "size": path.stat().st_size, "unsigned": True}


def timestamp(value: str | None = None) -> str:
    if value is None:
        return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValidationError("publishedAt must be an ISO8601 timestamp") from error
    require(parsed.utcoffset() is not None, "publishedAt must include a timezone")
    return parsed.astimezone(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def make_documents(config: dict, actual: dict, published_at: str, tag: str | None = None) -> dict[str, dict]:
    version, repository = config["version"], config["repository"]
    release_tag = tag or f"v{version}"
    beta = release_tag != f"v{version}"
    assets = f"https://github.com/{repository}/releases/download/{release_tag}/"
    download = assets + ipa_filename(config, release_tag)
    source_base = assets if beta else f"https://raw.githubusercontent.com/{repository}/main/distribution/"
    icon_url = f"https://raw.githubusercontent.com/{repository}/{release_tag}/distribution/icon.png"
    mirrors = {name: prefix + download for name, prefix in MIRRORS.items()}
    update = {"version": version, "build": config["build"], "minimumOSVersion": config["minimumOSVersion"],
              "releaseNotes": config["releaseNotes"], "publishedAt": published_at, "downloadURL": download,
              "sha256": actual["sha256"], "size": actual["size"], "mirrors": mirrors}
    if beta:
        update["channel"] = "beta"
    documents = {"update.json": update}
    app_name = f"{SOURCE_NAME}（测试版 {release_tag}）" if beta else SOURCE_NAME
    beta_notice = f"测试版 {release_tag}，供手动安装验证。\n" if beta else ""
    identifier = repository.lower().replace("/", ".") + (f".{release_tag}" if beta else "")
    app = {"name": app_name, "type": "1", "bundleIdentifier": BUNDLE_ID,
           "version": release_tag[1:], "build": config["build"], "minimumOSVersion": config["minimumOSVersion"],
           "versionDate": published_at, "versionDescription": beta_notice + "\n".join(config["releaseNotes"]) + "\n未签名 IPA，需使用本人的证书签名后安装。",
           "lock": "0", "downloadURL": download, "isLanZouCloud": "0", "iconURL": icon_url,
           "tintColor": "E8463F", "size": str(actual["size"]), "sha256": actual["sha256"]}
    documents["source.json"] = {"name": SOURCE_NAME, "message": announcement(repository),
                                "identifier": identifier + ".source", "sourceURL": source_base + "source.json",
                                "sourceicon": icon_url, "apps": [app]}
    return documents


def subscription_tags(stable: str, releases: list[dict]) -> list[str]:
    """Load stable metadata first. Display order is determined by the verified builds."""
    require(re.fullmatch(r"v\d+\.\d+\.\d+", stable) is not None, "Invalid stable tag")
    base = tuple(map(int, stable[1:].split(".")))
    pending = {}
    for release in releases:
        tag = release["tag_name"]
        match = re.fullmatch(r"v(\d+)\.(\d+)\.(\d+)-beta\.([1-9]\d*)", tag)
        if not match or release["draft"] or not release["prerelease"]:
            continue
        order = tuple(map(int, match.groups()))
        if order[:3] > base:
            pending[tag] = order
    return [stable, *sorted(pending, key=pending.get, reverse=True)]


def published_documents(repository: str, tag: str) -> dict:
    """Recheck the actual published IPA against its own tag, including its build and checksum."""
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        config_path = directory / "Release.json"
        config_path.write_bytes(subprocess.check_output(["git", "show", f"refs/tags/{tag}:Configuration/Release.json"]))
        config = read_config(config_path, tag)
        require(config["repository"] == repository, "Repository mismatch: " + tag)
        ipa = directory / ipa_filename(config, tag)
        subprocess.run(["gh", "release", "download", tag, "--repo", repository, "--dir", temp,
                        "--pattern", "update.json", "--pattern", ipa.name], check=True)
        manifest = json.loads((directory / "update.json").read_text())
        actual = validate_ipa(ipa, config, tag=tag)
        documents = make_documents(config, actual, timestamp(manifest["publishedAt"]), tag)
        require(documents["update.json"] == manifest, f"{tag} manifest disagrees with IPA or release config")
        return documents


def subscriptions(repository: str, expected_tag: str, output: Path, *, check: bool = False) -> None:
    """Refresh only the public QNQ list. In-app updates retain the stable manifest."""
    stable = json.loads((output / "update.json").read_text())
    latest = json.loads(subprocess.check_output(["gh", "api", f"repos/{repository}/releases/latest"]))
    require(latest["tag_name"] == "v" + stable["version"], "Synchronize the latest stable update.json first")
    pages = json.loads(subprocess.check_output(["gh", "api", "--paginate", "--slurp",
                                               f"repos/{repository}/releases?per_page=100"]))
    tags = subscription_tags(latest["tag_name"], [entry for page in pages for entry in page])
    require(expected_tag in tags, "Release is not public or already superseded: " + expected_tag)
    docs = published_documents(repository, tags[0])
    require(docs["update.json"] == stable, "Stable update.json does not match the published package")
    source = docs["source.json"]
    for tag in tags[1:]:
        beta = published_documents(repository, tag)
        source["apps"].extend(beta["source.json"]["apps"])
    # read_config requires positive integer builds, and each one was checked against its own IPA.
    source["apps"].sort(key=lambda app: app["build"], reverse=True)
    write_documents(output, {"source.json": source}, check)
    print("Verified subscription entries:", ", ".join("v" + app["version"] for app in source["apps"]))


def generate(config_path: Path, ipa: Path, output: Path, *, tag: str | None = None, published_at: str | None = None,
             check: bool = False, use_codesign: bool = True) -> dict:
    config = read_config(config_path, tag)
    beta = tag is not None and tag != "v" + config["version"]
    if beta:
        stable_output = ROOT / "distribution"
        resolved = output.resolve()
        require(not resolved.is_relative_to(stable_output.resolve()) and
                not any(parent.exists() and parent.samefile(stable_output) for parent in (resolved, *resolved.parents)),
                "Beta feeds require a separate --output staging directory outside distribution")
    actual = validate_ipa(ipa, config, tag=tag, use_codesign=use_codesign)
    icon = (ROOT / "distribution" if beta else output) / "icon.png"
    require(icon.is_file() and icon.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"), "distribution/icon.png must be a PNG")
    if check and published_at is None:
        published_at = json.loads((output / "update.json").read_text(encoding="utf-8"))["publishedAt"]
    documents = make_documents(config, actual, timestamp(published_at), tag)
    write_documents(output, documents, check)
    return actual


def write_documents(output: Path, documents: dict, check: bool) -> None:
    if check:
        for name, expected in documents.items():
            require(json.loads((output / name).read_text(encoding="utf-8")) == expected, "Generated metadata differs from validated IPA/config: " + name)
    else:
        output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=output) as staging:
            for name, document in documents.items():
                data = json.dumps(document, ensure_ascii=False, indent=2) + "\n"
                (Path(staging) / name).write_text(data, encoding="utf-8")
            for name in documents:
                os.replace(Path(staging) / name, output / name)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, default=ROOT / "Configuration/Release.json")
    parser.add_argument("--ipa", type=Path)
    parser.add_argument("--output", type=Path, help="Output directory (required for beta feeds, defaults to distribution for stable)")
    parser.add_argument("--tag")
    parser.add_argument("--published-at")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--config-only", action="store_true")
    parser.add_argument("--subscriptions", action="store_true", help="Rebuild the shared source.json from public releases")
    args = parser.parse_args()
    try:
        if args.subscriptions:
            require(args.tag is not None, "Expected the tag being synchronized")
            subscriptions(read_config(args.config)["repository"], args.tag, args.output or ROOT / "distribution", check=args.check)
            return
        config = read_config(args.config, args.tag)
        if args.config_only:
            print(json.dumps(config, ensure_ascii=False)); return
        if args.tag is not None and args.tag != "v" + config["version"]:
            require(args.output is not None, "Beta feeds require an explicit --output staging directory")
        ipa = args.ipa or ROOT / "dist" / ipa_filename(config, args.tag)
        actual = generate(args.config, ipa, args.output or ROOT / "distribution", tag=args.tag, published_at=args.published_at, check=args.check)
        print(json.dumps(actual, ensure_ascii=False, indent=2))
    except (ValidationError, ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Feed validation failed: {error}\n")


if __name__ == "__main__":
    main()
