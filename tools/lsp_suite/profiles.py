"""Server profile loader for Crystal LSP targets (supports .toml and .json)."""
from dataclasses import dataclass, field
import json
import os
import shutil
import tomllib
from typing import Any

SUITE_DIR = os.path.dirname(os.path.abspath(__file__))
PROFILES_DIR = os.path.join(SUITE_DIR, "profiles")
TOOLS_DIR = os.path.dirname(SUITE_DIR)
REPO_ROOT = os.path.dirname(TOOLS_DIR)


@dataclass
class ServerProfile:
    name: str
    cmd: list[str]
    env_bin_var: str | None = None
    log_args: list[str] = field(default_factory=list)
    cache_env_var: str | None = None
    init_options: dict[str, Any] = field(default_factory=dict)
    readiness: str = "documentSymbol"
    nvim_cmd: list[str] = field(default_factory=list)
    extra_env: dict[str, str] = field(default_factory=dict)

    def build_cmd(self, *, log_path: str | None = None, extra_args: list[str] | None = None) -> list[str]:
        subs = {"repo": REPO_ROOT, "log": log_path or ""}
        cmd = [part.format(**subs) for part in self.cmd]
        if self.env_bin_var and os.environ.get(self.env_bin_var):
            cmd[0] = os.environ[self.env_bin_var]
        if log_path and self.log_args:
            cmd.extend(part.format(**subs) for part in self.log_args)
        if extra_args:
            cmd.extend(extra_args)
        return cmd

    def build_nvim_cmd(self, *, log_path: str | None = None) -> list[str]:
        base = self.nvim_cmd or self.cmd
        subs = {"repo": REPO_ROOT, "log": log_path or ""}
        cmd = [part.format(**subs) for part in base]
        if self.env_bin_var and os.environ.get(self.env_bin_var):
            cmd[0] = os.environ[self.env_bin_var]
        return cmd

    def build_env(self, *, cache_dir: str | None = None, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = dict(self.extra_env)
        if cache_dir and self.cache_env_var:
            env[self.cache_env_var] = cache_dir
        if extra:
            env.update(extra)
        return env

    def resolve_binary(self) -> str | None:
        exe = self.build_cmd()[0]
        if os.path.isabs(exe) or os.sep in exe:
            return exe if os.path.isfile(exe) and os.access(exe, os.X_OK) else None
        return shutil.which(exe)


def list_profiles() -> list[str]:
    if not os.path.isdir(PROFILES_DIR):
        return []
    names = {
        os.path.splitext(f)[0]
        for f in os.listdir(PROFILES_DIR)
        if f.endswith((".json", ".toml"))
    }
    return sorted(names)


def load_profile(name_or_path: str) -> ServerProfile:
    if os.path.isfile(name_or_path):
        path = name_or_path
    else:
        path = ""
        for ext in (".toml", ".json"):
            cand = os.path.join(PROFILES_DIR, f"{name_or_path}{ext}")
            if os.path.isfile(cand):
                path = cand
                break
    if not path or not os.path.isfile(path):
        avail = ", ".join(list_profiles())
        raise FileNotFoundError(
            f"Unknown server profile {name_or_path!r} (available: {avail})"
        )
    if path.endswith(".toml"):
        with open(path, "rb") as f:
            data = tomllib.load(f)
    else:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    return ServerProfile(
        name=data["name"],
        cmd=list(data["cmd"]),
        env_bin_var=data.get("env_bin_var"),
        log_args=list(data.get("log_args", [])),
        cache_env_var=data.get("cache_env_var"),
        init_options=dict(data.get("init_options", {})),
        readiness=data.get("readiness", "documentSymbol"),
        nvim_cmd=list(data.get("nvim_cmd", [])),
        extra_env=dict(data.get("extra_env", {})),
    )
