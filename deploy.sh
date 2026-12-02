#!/usr/bin/env bash
# Push App.py import tree + startup scripts to the Ubuntu API host (same VPS as DoorStop).
# This machine is source of truth. No remote backup. Does not start uvicorn.
set -euo pipefail

SSH_USER="${SSH_USER:-ubuntu}"
SSH_HOST="${SSH_HOST:-149.56.131.141}"
REMOTE_DIR="${REMOTE_DIR:-/home/ubuntu/InstantDigits/Common/Apis}"
CTRL_SOCK="${TMPDIR:-/tmp}/instantdigits-deploy-$$.sock"
SSH_OPTS="${SSH_OPTS:--o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ControlMaster=auto -o ControlPath=${CTRL_SOCK} -o ControlPersist=30}"

DRY_RUN=0
DEPLOY_FILES=()
PYTHON_BIN=""

usage() {
  cat <<'EOF'
Usage: ./deploy.sh [--dry-run]

  (default)   Follow imports from App.py, copy those files + startup scripts,
              prune unused remote files, then check App.py imports.
              If that check passes, you are told to run ./startApis.sh.
  --dry-run   Show the copy list and unused remote files. No remote writes.

New folders are included automatically when App.py (or a file it imports) imports them.
Leaves venv, logs, .env, and the PublicFiles store (one level up) alone.

Password is asked once. Deploy does not start the API.

Override target with SSH_USER, SSH_HOST, REMOTE_DIR.
EOF
}

collect_deploy_files() {
  if command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN=python3
  elif command -v python >/dev/null 2>&1; then
    PYTHON_BIN=python
  else
    echo "python is required to scan App.py imports." >&2
    exit 1
  fi
  local py="$PYTHON_BIN"

  if [[ ! -f App.py ]]; then
    echo "Missing required file: App.py" >&2
    exit 1
  fi
  if [[ ! -f startApis.sh ]]; then
    echo "Missing required file: startApis.sh" >&2
    exit 1
  fi

  local file_list
  file_list=$("$py" - <<'PY'
import ast
from collections import deque
from pathlib import Path

root = Path(".").resolve()
seen = set()
queue = deque([root / "App.py"])

def module_files(dotted):
    if not dotted:
        return []
    parts = dotted.split(".")
    rel = Path(*parts)
    files = []
    for cand in (root / Path(*parts).with_suffix(".py"), root / rel / "__init__.py"):
        if cand.is_file():
            files.append(cand.resolve())
    return files

def local_imports(pyfile):
    files = []
    tree = ast.parse(pyfile.read_text(encoding="utf-8"))
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                files.extend(module_files(alias.name))
        elif isinstance(node, ast.ImportFrom):
            module = node.module or ""
            if node.level:
                pkg = pyfile.parent
                for _ in range(node.level - 1):
                    pkg = pkg.parent
                try:
                    prefix = pkg.resolve().relative_to(root).as_posix().replace("/", ".")
                except ValueError:
                    prefix = ""
                module = ".".join(part for part in (prefix, module) if part)
            files.extend(module_files(module))
            for alias in node.names:
                if alias.name != "*":
                    files.extend(module_files(f"{module}.{alias.name}" if module else alias.name))
    return files

while queue:
    pyfile = queue.popleft()
    if not pyfile.is_file():
        continue
    key = str(pyfile.resolve())
    if key in seen:
        continue
    seen.add(key)
    for imported in local_imports(pyfile):
        if str(imported) not in seen:
            queue.append(imported)

out = []
for path in seen:
    rel = Path(path).resolve().relative_to(root).as_posix()
    if rel.endswith(".py"):
        out.append(rel)
out.append("startApis.sh")
if Path("req.txt").is_file():
    out.append("req.txt")
if Path("requirements.txt").is_file():
    out.append("requirements.txt")
print("\n".join(sorted(set(out))))
PY
)
  mapfile -t DEPLOY_FILES <<< "$file_list"

  if [[ ${#DEPLOY_FILES[@]} -eq 0 ]]; then
    echo "No deploy files found from App.py." >&2
    exit 1
  fi
}

prune_remote_unused_files() {
  local dry_flag="$1"
  echo
  if [[ "$dry_flag" == "1" ]]; then
    echo "Unused remote files (not in current App.py tree):"
  else
    echo "Deleting remote files not used by current App.py..."
  fi

  "$PYTHON_BIN" - "$dry_flag" "$REMOTE_DIR" "${DEPLOY_FILES[@]}" <<'GEN' | ssh_cmd python3 -
import json
import sys

dry = sys.argv[1] == "1"
root = sys.argv[2]
keep = list(sys.argv[3:])
print("from pathlib import Path")
print(f"DRY = {dry!r}")
print(f"ROOT = Path({json.dumps(root)})")
print(f"KEEP = set({json.dumps(keep)})")
print(r'''
PROTECTED_DIRS = {
    "venv",
    ".venv",
    "env",
    ".git",
    "Temps",
    ".deploy-backups",
    "__pycache__",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    "outputs",
    "logs",
}
PROTECTED_FILES = {".env", "nohup.out"}

def is_protected(rel):
    if any(part in PROTECTED_DIRS for part in rel.parts):
        return True
    name = rel.name
    if name.endswith(".log") or name in PROTECTED_FILES or name.startswith(".env."):
        return True
    return False

if not ROOT.is_dir():
    raise SystemExit(f"missing remote dir: {ROOT}")

unused = []
for path in ROOT.rglob("*"):
    if not path.is_file():
        continue
    rel = path.relative_to(ROOT)
    if is_protected(rel):
        continue
    if rel.as_posix() in KEEP:
        continue
    unused.append(path)

for path in unused:
    rel = path.relative_to(ROOT).as_posix()
    if DRY:
        print("  would delete " + rel)
    else:
        path.unlink()
        print("  deleted " + rel)

if not DRY:
    dirs = [path for path in ROOT.rglob("*") if path.is_dir()]
    for path in sorted(dirs, key=lambda item: len(item.parts), reverse=True):
        rel = path.relative_to(ROOT)
        if is_protected(rel):
            continue
        try:
            path.rmdir()
        except OSError:
            pass

print("unused remote files: " + str(len(unused)))
''')
GEN
}

verify_local_syntax() {
  echo
  echo "Checking local Python syntax..."
  "$PYTHON_BIN" - "${DEPLOY_FILES[@]}" <<'PY'
import py_compile
import sys

errors = []
for rel in sys.argv[1:]:
    if not rel.endswith(".py"):
        continue
    try:
        py_compile.compile(rel, doraise=True)
    except Exception as error:
        errors.append(f"{rel}: {error}")

if errors:
    print("LOCAL SYNTAX FAILED")
    for error in errors:
        print("  " + error)
    sys.exit(1)
print("Local syntax OK")
PY
}

verify_remote_app_imports() {
  echo
  echo "Checking remote App.py imports..."
  if ! "$PYTHON_BIN" - "${DEPLOY_FILES[@]}" <<'GEN' | ssh_cmd "cd '$REMOTE_DIR' && if [ -x venv/bin/python ]; then venv/bin/python -; elif command -v python3 >/dev/null; then python3 -; else python -; fi"
import json
import sys

py_files = [name for name in sys.argv[1:] if name.endswith(".py")]
print("import ast")
print("import importlib")
print("import py_compile")
print("import sys")
print("from pathlib import Path")
print(f"PY_FILES = {json.dumps(py_files)}")
print(r'''
errors = []

for rel in PY_FILES:
    try:
        py_compile.compile(rel, doraise=True)
    except Exception as error:
        errors.append("syntax " + rel + ": " + str(error))

def top_level_imports(path):
    mods = []
    tree = ast.parse(Path(path).read_text(encoding="utf-8"))
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                mods.append(alias.name.split(".")[0])
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            mods.append(node.module.split(".")[0])
    return mods

checked = set()
for name in top_level_imports("App.py"):
    if name in checked:
        continue
    checked.add(name)
    try:
        importlib.import_module(name)
    except Exception as error:
        errors.append("import " + name + ": " + str(error))

for rel in PY_FILES:
    if rel == "App.py":
        continue
    dotted = Path(rel).with_suffix("").as_posix().replace("/", ".")
    if dotted in checked:
        continue
    checked.add(dotted)
    try:
        importlib.import_module(dotted)
    except Exception as error:
        errors.append("import " + dotted + ": " + str(error))

try:
    importlib.import_module("App")
except Exception as error:
    errors.append("import App: " + str(error))

if errors:
    print("REMOTE IMPORT CHECK FAILED")
    for error in errors:
        print("  " + error)
    sys.exit(1)
print("REMOTE IMPORT CHECK PASSED")
''')
GEN
  then
    echo
    echo "Remote App.py check failed. Do not run the startup script until imports succeed."
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
collect_deploy_files

REMOTE="${SSH_USER}@${SSH_HOST}"

cleanup() {
  # shellcheck disable=SC2086
  ssh -o ControlPath="$CTRL_SOCK" -O exit "$REMOTE" >/dev/null 2>&1 || true
  rm -f "$CTRL_SOCK"
}
trap cleanup EXIT

ssh_cmd() {
  # shellcheck disable=SC2086
  ssh $SSH_OPTS "$REMOTE" "$@"
}

echo "Local:  $SCRIPT_DIR"
echo "Remote: ${REMOTE}:${REMOTE_DIR}"
echo "Files:"
for file in "${DEPLOY_FILES[@]}"; do
  echo "  $file"
  if [[ ! -f "$file" ]]; then
    echo "Missing local file: $file" >&2
    exit 1
  fi
done

if ! command -v rsync >/dev/null 2>&1; then
  echo "rsync is required (WSL, Git rsync, macOS, or Linux)." >&2
  exit 1
fi

verify_local_syntax

echo "Checking remote directory..."
if ! ssh_cmd "test -d '$REMOTE_DIR'"; then
  echo "Remote directory does not exist: $REMOTE_DIR" >&2
  exit 1
fi

RSYNC_SSH="ssh ${SSH_OPTS}"
RSYNC_FLAGS=(
  -avz
  --checksum
  --human-readable
  --itemize-changes
  --relative
  -e "$RSYNC_SSH"
)

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo
  echo "Dry run only. Re-run without --dry-run to copy, prune, and check imports."
  rsync "${RSYNC_FLAGS[@]}" --dry-run "${DEPLOY_FILES[@]}" "${REMOTE}:${REMOTE_DIR}/"
  prune_remote_unused_files 1
  exit 0
fi

echo
echo "Copying..."
rsync "${RSYNC_FLAGS[@]}" "${DEPLOY_FILES[@]}" "${REMOTE}:${REMOTE_DIR}/"
prune_remote_unused_files 0
ssh_cmd "sed -i 's/\r$//' '$REMOTE_DIR/startApis.sh' && chmod +x '$REMOTE_DIR/startApis.sh'"
verify_remote_app_imports

echo
echo "Remote import check complete; server was not started."
