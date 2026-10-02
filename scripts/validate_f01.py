#!/usr/bin/env python3

import json
import pathlib
import re
import subprocess
import sys


ROOT = pathlib.Path(__file__).resolve().parent.parent


def load_json(path: pathlib.Path):
    with path.open("r", encoding="utf-8") as handle:
        return json.load(handle)


def version_tuple(value: str):
    match = re.match(r"^(\d+)\.(\d+)(?:\.(\d+))?", value)
    if not match:
        raise ValueError(f"unrecognized version: {value}")
    return tuple(int(part or 0) for part in match.groups())


def command_output(*arguments: str):
    return subprocess.run(arguments, check=True, text=True, capture_output=True).stdout.strip()


def validate_files():
    toolchains = load_json(ROOT / "config" / "toolchains.json")
    dependencies = load_json(ROOT / "config" / "dependencies.lock.json")
    if toolchains["schemaVersion"] != 1 or dependencies["schemaVersion"] != 1:
        raise ValueError("unsupported lock schema")
    if toolchains["host"]["architecture"] != "arm64":
        raise ValueError("F01 host architecture must remain arm64")
    for dependency in dependencies["runtimeCandidates"]:
        if not re.fullmatch(r"[0-9a-f]{40}", dependency["commit"]):
            raise ValueError(f"dependency commit is not immutable: {dependency['name']}")
        if dependency["license"] not in {"Apache-2.0", "MIT"}:
            raise ValueError(f"unreviewed license: {dependency['name']}")
    for action in dependencies["ciActions"]:
        if not re.fullmatch(r"[0-9a-f]{40}", action["commit"]):
            raise ValueError(f"CI action is not pinned: {action['name']}")
    return toolchains


def validate_go_and_python(toolchains):
    go_version = command_output("go", "version").split()[2].removeprefix("go")
    if go_version != toolchains["go"]["version"]:
        raise ValueError(f"Go {toolchains['go']['version']} required, found {go_version}")

    python_version = version_tuple(command_output("python3", "--version").split()[1])
    minimum_python = version_tuple(toolchains["python"]["minimumVersion"])
    if python_version < minimum_python:
        raise ValueError(f"Python {minimum_python} or newer required")


def validate_installed_tools(toolchains):
    validate_go_and_python(toolchains)

    swift_output = command_output("xcrun", "swift", "--version")
    expected_swift = f"Apple Swift version {toolchains['swift']['version']}"
    if expected_swift not in swift_output:
        raise ValueError(f"Swift {toolchains['swift']['version']} required")

    xcode_output = command_output("xcodebuild", "-version")
    expected_xcode = f"Xcode {toolchains['swift']['xcodeVersion']}"
    expected_build = f"Build version {toolchains['swift']['xcodeBuild']}"
    if expected_xcode not in xcode_output or expected_build not in xcode_output:
        raise ValueError("installed Xcode does not match the pinned baseline")


def main():
    toolchains = validate_files()
    if "--installed-go" in sys.argv[1:]:
        validate_go_and_python(toolchains)
    if "--installed-tools" in sys.argv[1:]:
        validate_installed_tools(toolchains)
    print("F01 configuration validation passed")


if __name__ == "__main__":
    main()
