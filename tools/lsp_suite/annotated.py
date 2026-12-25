"""Inline-annotated Crystal fixture parser and executor.

Annotation syntax (lives inside Crystal `#` comments so files stay valid):

    user = User.new("Ada")
    #      ^ def:src/models/user.cr:3 hover:User
    # ^ hover:User typedef:src/models/user.cr:3

Stacked `# ... ^ ...` lines all target the nearest preceding non-annotation
Crystal line, at the 0-based column of `^`.

Post-edit / explicit-position directives:

    # @edit line=12 text=  y = user.name
    # @insert line=1 text=require "./extra"
    # @at line=12 col=2 hover:String

Supported assertion tokens (parsed via shlex.split):
  hover:<Type>               normalized Crystal type match (Stage 1 / Stage 2 UNSURE)
  hover~:<substr>            substring match in hover text
  hover!:none                asserts empty/null hover
  def:<file:line|file|line>  textDocument/definition
  decl:<file:line|file|line> textDocument/declaration
  typedef:<target>           textDocument/typeDefinition
  impl:<target>              textDocument/implementation
  refs:<l1,l2,...>           textDocument/references lines (1-based)
  refs+:<min>                textDocument/references minimum count
  hl:<l1,l2,...>             textDocument/documentHighlight lines
  hl+:<min>                  textDocument/documentHighlight minimum count
  comp:<a,b,...>             textDocument/completion includes
  comp!:<a,b,...>            textDocument/completion excludes
  comp_top<K>:<a,b,...>      textDocument/completion top-K ranking
  sig:<substr>               textDocument/signatureHelp contains
  sig_param:<idx>            textDocument/signatureHelp activeParameter
  prep_rename:<name|deny>    textDocument/prepareRename
  rename:<new>:<min_edits>   textDocument/rename
  in:<name1,name2>           callHierarchy/incomingCalls
  out:<name1,name2>          callHierarchy/outgoingCalls
  sub:<Name1,Name2>          typeHierarchy/subtypes
  super:<Name1,Name2>        typeHierarchy/supertypes
  hint:<substr>              textDocument/inlayHint on that line
  sym:<Name1,Name2>          textDocument/documentSymbol includes
  link:<target1,target2>     textDocument/documentLink targets
  fold+:<min>                textDocument/foldingRange minimum count
  sel+:<depth>               textDocument/selectionRange minimum parent depth
"""
from dataclasses import dataclass
import re
import shlex
from typing import Any

from lsp_suite.assertions import SuiteSession

_CARET_RE = re.compile(r"^\s*#\s*\^\s+(.+)$")
_EDIT_RE = re.compile(r"^\s*#\s*@edit\s+line=(\d+)\s+text=(.*)$")
_INSERT_RE = re.compile(r"^\s*#\s*@insert\s+line=(\d+)\s+text=(.*)$")
_AT_RE = re.compile(r"^\s*#\s*@at\s+line=(\d+)\s+col=(\d+)\s+(.+)$")
_COMP_TOP_RE = re.compile(r"^comp_top(\d+):(.+)$")


@dataclass
class MarkerAssertion:
    line_0: int
    col_0: int
    directives: list[str]
    source_line_1: int


@dataclass
class EditDirective:
    kind: str  # "edit" or "insert"
    line_0: int
    text: str
    source_line_1: int


AnnotatedStep = MarkerAssertion | EditDirective


def parse_annotated_text(text: str) -> list[AnnotatedStep]:
    """Parses all inline `# ^ ...`, `# @edit`, `# @insert`, and `# @at` steps."""
    steps: list[AnnotatedStep] = []
    last_code_line_0: int | None = None

    for idx, raw_line in enumerate(text.splitlines()):
        m_edit = _EDIT_RE.match(raw_line)
        if m_edit:
            steps.append(EditDirective("edit", int(m_edit.group(1)) - 1, m_edit.group(2), idx + 1))
            continue

        m_ins = _INSERT_RE.match(raw_line)
        if m_ins:
            steps.append(EditDirective("insert", int(m_ins.group(1)) - 1, m_ins.group(2), idx + 1))
            continue

        m_at = _AT_RE.match(raw_line)
        if m_at:
            tokens = shlex.split(m_at.group(3))
            steps.append(MarkerAssertion(int(m_at.group(1)) - 1, int(m_at.group(2)), tokens, idx + 1))
            continue

        m_caret = _CARET_RE.match(raw_line)
        if m_caret:
            if last_code_line_0 is None:
                raise ValueError(f"Line {idx + 1}: caret annotation has no preceding code line")
            col_0 = raw_line.index("^")
            tokens = shlex.split(m_caret.group(1))
            steps.append(MarkerAssertion(last_code_line_0, col_0, tokens, idx + 1))
            continue

        # Any other line counts as a code line (unless it's a pure comment-only divider
        # immediately between code and a caret? Only `# ^` / `# @...` are skipped so
        # stacked carets attach to the same code line).
        last_code_line_0 = idx

    return steps


def _parse_location_target(target: str, default_file: str) -> dict[str, Any]:
    if target.isdigit():
        return {"expect_file": default_file, "expect_line": int(target)}
    if ":" in target:
        file_part, line_part = target.rsplit(":", 1)
        if line_part.isdigit():
            return {"expect_file": file_part, "expect_line": int(line_part)}
    return {"expect_file": target}


def run_annotated_file(session: SuiteSession, rel_path: str) -> int:
    """Opens *rel_path* (if needed) and runs every parsed annotation step. Returns check count."""
    if rel_path not in session.texts:
        session.open(rel_path)
    text = session.read_text(rel_path)
    steps = parse_annotated_text(text)
    before = len(session.records)

    for step in steps:
        if isinstance(step, EditDirective):
            if step.kind == "edit":
                session.set_line(rel_path, step.line_0, step.text)
            else:
                session.insert_line(rel_path, step.line_0, step.text)
            continue

        pos = (step.line_0, step.col_0)
        tag = f"{rel_path}:{step.line_0 + 1}:{step.col_0}"

        # Group paired sig: and sig_param: directives on the same marker.
        sig_contains: list[str] = []
        sig_param: int | None = None

        for tok in step.directives:
            if tok == "hover!:none":
                session.check_hover(f"{tag} hover none", rel_path, pos, expect_none=True)
            elif tok.startswith("hover~:"):
                sub = tok[len("hover~:"):]
                session.check_hover(f"{tag} hover~ {sub}", rel_path, pos, expect_contains=[sub])
            elif tok.startswith("hover:"):
                typ = tok[len("hover:"):]
                session.check_hover(f"{tag} hover {typ}", rel_path, pos, expect_type=typ)
            elif tok.startswith("def:"):
                tgt = tok[len("def:"):]
                session.check_definition(f"{tag} def {tgt}", rel_path, pos, **_parse_location_target(tgt, rel_path))
            elif tok.startswith("decl:"):
                tgt = tok[len("decl:"):]
                session.check_definition(
                    f"{tag} decl {tgt}",
                    rel_path,
                    pos,
                    method="textDocument/declaration",
                    **_parse_location_target(tgt, rel_path),
                )
            elif tok.startswith("typedef:"):
                tgt = tok[len("typedef:"):]
                session.check_definition(
                    f"{tag} typedef {tgt}",
                    rel_path,
                    pos,
                    method="textDocument/typeDefinition",
                    **_parse_location_target(tgt, rel_path),
                )
            elif tok.startswith("impl:"):
                tgt = tok[len("impl:"):]
                session.check_definition(
                    f"{tag} impl {tgt}",
                    rel_path,
                    pos,
                    method="textDocument/implementation",
                    **_parse_location_target(tgt, rel_path),
                )
            elif tok.startswith("refs+:"):
                mn = int(tok[len("refs+:"):])
                session.check_references(f"{tag} refs>={mn}", rel_path, pos, expect_min_count=mn)
            elif tok.startswith("refs:"):
                lines = [int(x) for x in tok[len("refs:"):].split(",") if x]
                session.check_references(f"{tag} refs {lines}", rel_path, pos, expect_lines=lines)
            elif tok.startswith("hl+:"):
                mn = int(tok[len("hl+:"):])
                session.check_highlights(f"{tag} hl>={mn}", rel_path, pos, expect_min_count=mn)
            elif tok.startswith("hl:"):
                lines = [int(x) for x in tok[len("hl:"):].split(",") if x]
                session.check_highlights(f"{tag} hl {lines}", rel_path, pos, expect_lines=lines)
            elif tok.startswith("comp!:"):
                items = [x for x in tok[len("comp!:"):].split(",") if x]
                session.check_completion(f"{tag} comp! {items}", rel_path, pos, expect_excludes=items)
            elif tok.startswith("comp:"):
                items = [x for x in tok[len("comp:"):].split(",") if x]
                session.check_completion(f"{tag} comp {items}", rel_path, pos, expect_includes=items)
            elif m_top := _COMP_TOP_RE.match(tok):
                k = int(m_top.group(1))
                items = [x for x in m_top.group(2).split(",") if x]
                session.check_completion(f"{tag} comp_top{k} {items}", rel_path, pos, expect_top_k=(items, k))
            elif tok.startswith("sig:"):
                sig_contains.append(tok[len("sig:"):])
            elif tok.startswith("sig_param:"):
                sig_param = int(tok[len("sig_param:"):])
            elif tok.startswith("prep_rename:"):
                val = tok[len("prep_rename:"):]
                if val == "deny":
                    session.check_prepare_rename(f"{tag} prep_rename deny", rel_path, pos, expect_allowed=False)
                else:
                    session.check_prepare_rename(f"{tag} prep_rename {val}", rel_path, pos, expect_allowed=True, expect_placeholder=val)
            elif tok.startswith("rename:"):
                rest = tok[len("rename:"):]
                new_name, min_str = rest.split(":", 1)
                session.check_rename(f"{tag} rename->{new_name}", rel_path, pos, new_name, expect_min_edits=int(min_str))
            elif tok.startswith("in:"):
                names = [x for x in tok[len("in:"):].split(",") if x]
                session.check_call_hierarchy(f"{tag} incoming {names}", rel_path, pos, "incoming", expect_names=names)
            elif tok.startswith("out:"):
                names = [x for x in tok[len("out:"):].split(",") if x]
                session.check_call_hierarchy(f"{tag} outgoing {names}", rel_path, pos, "outgoing", expect_names=names)
            elif tok.startswith("sub:"):
                names = [x for x in tok[len("sub:"):].split(",") if x]
                session.check_type_hierarchy(f"{tag} subtypes {names}", rel_path, pos, "subtypes", expect_names=names)
            elif tok.startswith("super:"):
                names = [x for x in tok[len("super:"):].split(",") if x]
                session.check_type_hierarchy(f"{tag} supertypes {names}", rel_path, pos, "supertypes", expect_names=names)
            elif tok.startswith("hint:"):
                sub = tok[len("hint:"):]
                session.check_inlay_hints(f"{tag} hint {sub}", rel_path, step.line_0, step.line_0 + 1, expect_contains=[sub], expect_min_count=1)
            elif tok.startswith("sym:"):
                names = [x for x in tok[len("sym:"):].split(",") if x]
                session.check_document_symbols(f"{tag} sym {names}", rel_path, expect_names=names)
            elif tok.startswith("link:"):
                targets = [x for x in tok[len("link:"):].split(",") if x]
                session.check_document_links(f"{tag} link {targets}", rel_path, expect_targets=targets)
            elif tok.startswith("fold+:"):
                mn = int(tok[len("fold+:"):])
                session.check_folding_range(f"{tag} fold>={mn}", rel_path, expect_min_count=mn)
            elif tok.startswith("sel+:"):
                depth = int(tok[len("sel+:"):])
                session.check_selection_range(f"{tag} sel>={depth}", rel_path, [pos], expect_min_depth=depth)
            else:
                raise ValueError(f"Unknown annotation directive {tok!r} at {rel_path}:{step.source_line_1}")

        if sig_contains or sig_param is not None:
            session.check_signature_help(
                f"{tag} sig",
                rel_path,
                pos,
                expect_contains=sig_contains or None,
                expect_active_param=sig_param,
            )

    return len(session.records) - before
