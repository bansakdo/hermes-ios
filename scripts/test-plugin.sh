#!/usr/bin/env bash
# Run plugin tests under Hermes' bundled Python with Hermes importable.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HERMES_SRC="${HERMES_SRC:-$HOME/.hermes/hermes-agent}"
# Hermes' bundled Python: HPY wins; otherwise the newest one under ~/.hermes/tools.
if [ -z "${HPY:-}" ]; then
  HPY="$(ls -d "$HOME"/.hermes/tools/python-*/bin/python3 2>/dev/null | sort -V | tail -n 1)"
  [ -n "$HPY" ] || { echo "Hermes Python not found: set HPY=/path/to/python3" >&2; exit 2; }
fi
exec "$HPY" -I -c "
import sys, unittest
sys.path.insert(0, '$HERMES_SRC')
sys._hermes_pin_default_home = True
import hermes_bootstrap
sys.path.insert(0, '$ROOT/plugin')
import glob, importlib.util
# psutil (abi3 build) lives only in the gateway venv: load just that package, not the whole venv site-packages.
for _d in glob.glob('$HERMES_SRC/venv/lib/python3*/site-packages/psutil'):
    _spec = importlib.util.spec_from_file_location('psutil', _d + '/__init__.py', submodule_search_locations=[_d])
    _mod = importlib.util.module_from_spec(_spec)
    sys.modules['psutil'] = _mod
    try:
        _spec.loader.exec_module(_mod)
    except Exception:
        del sys.modules['psutil']
    else:
        break
suite = unittest.defaultTestLoader.discover('$ROOT/plugin/tests', pattern='test_*.py', top_level_dir='$ROOT/plugin')
result = unittest.TextTestRunner(verbosity=1).run(suite)
sys.exit(0 if result.wasSuccessful() else 1)
" "$@"
