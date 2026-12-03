# -*- coding: utf-8 -*-
"""Regression tests for desktop packaging workflows."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tomllib

from packaging.specifiers import SpecifierSet
from packaging.version import Version
import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[3]

RELEASE_HELPERS = (
    "scripts/pack/download_desktop_artifacts.sh",
    "scripts/pack/verify_github_release_assets.sh",
    "scripts/pack/oss_copy_with_readback.sh",
    "scripts/pack/generate_oss_metadata.py",
    "scripts/pack-tauri/generate_update_manifest.py",
)


def _load_workflow(name: str) -> dict:
    return yaml.safe_load(
        (REPO_ROOT / ".github" / "workflows" / name).read_text(
            encoding="utf-8",
        ),
    )


def test_fork_desktop_build_uses_supported_python() -> None:
    """Both platform builders must bootstrap a project-supported Python."""
    project = tomllib.loads(
        (REPO_ROOT / "pyproject.toml").read_text(encoding="utf-8"),
    )
    supported = SpecifierSet(project["project"]["requires-python"])
    workflow = _load_workflow("fork-verify-desktop.yml")

    for job_name in ("electron-macos", "electron-windows"):
        steps = workflow["jobs"][job_name]["steps"]
        setup_python = next(
            step
            for step in steps
            if step.get("uses", "").startswith("actions/setup-python@")
        )
        version = Version(str(setup_python["with"]["python-version"]))
        assert version in supported, (
            f"{job_name} bootstraps unsupported Python {version}; "
            f"project requires {supported}"
        )


@pytest.mark.parametrize(
    ("workflow_name", "job_name"),
    [
        ("desktop-publish.yml", "upload-release"),
        ("desktop-publish.yml", "upload-oss"),
        ("desktop-promote.yml", "promote-oss"),
        ("desktop-release.yml", "upload-release"),
        ("desktop-release.yml", "upload-oss"),
    ],
)
def test_publish_jobs_load_infrastructure_from_workflow_revision(
    workflow_name: str,
    job_name: str,
) -> None:
    """Old release targets must not provide the active workflow's helpers."""
    job = _load_workflow(workflow_name)["jobs"][job_name]
    steps = job["steps"]
    infrastructure_checkout = next(
        step
        for step in steps
        if step.get("name") == "Checkout release infrastructure"
    )

    assert infrastructure_checkout["uses"].startswith("actions/checkout@")
    assert infrastructure_checkout["with"] == {
        "ref": "${{ github.workflow_sha }}",
        "path": ".release-infra",
        "sparse-checkout": "scripts\nsrc/qwenpaw/security\n",
        "persist-credentials": False,
    }
    assert job["env"]["RELEASE_INFRA"] == (
        "${{ github.workspace }}/.release-infra"
    )

    target_checkout_index = next(
        index
        for index, step in enumerate(steps)
        if step.get("name") == "Checkout release target"
    )
    infrastructure_checkout_index = steps.index(infrastructure_checkout)
    assert target_checkout_index < infrastructure_checkout_index

    helper_lines = [
        line
        for step in steps
        for line in step.get("run", "").splitlines()
        if any(helper in line for helper in RELEASE_HELPERS)
    ]
    assert helper_lines
    assert all("$RELEASE_INFRA/" in line for line in helper_lines)


def test_download_helper_resolves_verifier_from_its_own_checkout() -> None:
    """The helper must still work when the product checkout has no scripts."""
    script = (
        REPO_ROOT / "scripts/pack/download_desktop_artifacts.sh"
    ).read_text(encoding="utf-8")

    assert 'script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")"' in script
    assert 'python3 "$script_dir/verify_desktop_artifacts.py"' in script


@pytest.mark.skipif(sys.platform == "win32", reason="Runs on Ubuntu in CI")
@pytest.mark.parametrize(
    ("source_id", "expected_id"),
    [("", "123"), ("456", "456"), ("invalid", None)],
)
def test_desktop_artifact_query_selects_source_run(
    tmp_path,
    source_id,
    expected_id,
):
    gh = tmp_path / "gh"
    gh.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > query\n')
    gh.chmod(0o755)
    result = subprocess.run(
        ["bash", str(REPO_ROOT / RELEASE_HELPERS[0]), "--attempts", "1"],
        cwd=tmp_path,
        env={
            **os.environ,
            "PATH": str(tmp_path) + os.pathsep + os.environ["PATH"],
            "GITHUB_RUN_ID": "123",
            "GITHUB_REPOSITORY": "owner/repo",
            "DESKTOP_SOURCE_RUN_ID": source_id,
            "GH_TOKEN": "test",
        },
        capture_output=True,
    )
    query = tmp_path / "query"
    if expected_id is None:
        assert result.returncode == 2
        assert not query.exists()
    else:
        assert result.returncode == 1  # The fake API returned no artifacts.
        assert f"repos/owner/repo/actions/runs/{expected_id}/artifacts" in (
            query.read_text().splitlines()
        )


def test_windows_installer_avoids_solid_compression() -> None:
    """The Windows payload must not be unpacked from a solid-compressed block.

    The Tauri build carried a vendored copy of the CLI's installer script, so
    the assertion used to read that file directly. The Electron shell has no
    such template -- electron-builder ships its own and we stay on the default
    -- so what is left to guard is the configuration: the Windows target must
    stay NSIS-based, and no custom installer script may turn solid compression
    back on.
    """
    config = yaml.safe_load(
        (REPO_ROOT / "console" / "electron-builder.yml").read_text(
            encoding="utf-8",
        ),
    )

    assert "nsis" in config["win"]["target"], config["win"]["target"]

    nsis = config["win"].get("nsis") or {}
    template = nsis.get("template")
    if template is None:
        return
    script = (REPO_ROOT / "console" / template).read_text(encoding="utf-8")
    assert "SetCompressor /SOLID" not in script
