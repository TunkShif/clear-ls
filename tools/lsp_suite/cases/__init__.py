"""Built-in stdio test suites (Python + auto-discovered TOML scenarios)."""
from pathlib import Path

from lsp_suite.cases import audit, clear_ls_lifecycle, conformance, core, semantics  # noqa: F401
from lsp_suite.scenarios import register_toml_dir

register_toml_dir(Path(__file__).resolve().parents[1] / "scenarios")
