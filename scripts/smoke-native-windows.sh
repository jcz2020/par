#!/usr/bin/env bash
# Native Windows smoke gate used by CI, nightly, release, and PyPI workflows.
set -euo pipefail

if [[ "${RUNNER_OS:-}" != "Windows" && "${OSTYPE:-}" != msys* && "${OSTYPE:-}" != cygwin* ]]; then
  echo "smoke-native-windows.sh must run on native Windows" >&2
  exit 2
fi

export PAR_VEC_EXTENSION_PATH="${PAR_VEC_EXTENSION_PATH:-$(pwd)/vendor/sqlite-vec/windows-x86_64/vec0.dll}"

run_timed() {
  local limit="$1"
  shift
  echo "::group::$*"
  timeout "$limit" "$@"
  echo "::endgroup::"
}

run_timed 180 opam exec -- dune exec test/test_capability.exe
run_timed 180 opam exec -- dune exec test/test_invoke_lease.exe
run_timed 180 opam exec -- dune exec test/test_native_process.exe
run_timed 180 opam exec -- dune exec test/test_mcp_transport_stdio.exe
run_timed 240 opam exec -- dune exec test/test_mcp_server.exe
run_timed 240 opam exec -- dune exec test/test_mcp_client.exe
run_timed 180 opam exec -- dune exec test/test_workspace_paths.exe
run_timed 240 opam exec -- dune exec test/test_memory_embedding.exe

venv_dir_win="$(python -c 'import tempfile; print(tempfile.mkdtemp(prefix="par-win-venv-"))')"
venv_dir="$(cygpath -u "$venv_dir_win")"
python -m venv "$venv_dir_win"

venv_python="$venv_dir/Scripts/python.exe"
venv_wheel="$venv_dir/Scripts/wheel.exe"

"$venv_python" -m pip install --upgrade pip setuptools wheel pytest

mkdir -p bindings/python/par_runtime/lib
cp -f _build/default/lib/ffi/par_capi.dll bindings/python/par_runtime/lib/
for dll in \
  libgcc_s_seh-1.dll \
  libgmp-10.dll \
  libsqlite3-0.dll \
  libwinpthread-1.dll \
  libz-1.dll; do
  copied=false
  for root in /cygdrive/c /c; do
    if [[ -f "$root/msys64/mingw64/bin/$dll" ]]; then
      cp -f "$root/msys64/mingw64/bin/$dll" bindings/python/par_runtime/lib/
      copied=true
      break
    fi
  done
  if [[ "$copied" != true ]]; then
    echo "smoke-native-windows: missing MinGW runtime DLL $dll" >&2
    exit 1
  fi
done
cp -f vendor/sqlite-vec/windows-x86_64/vec0.dll bindings/python/par_runtime/lib/

(
  cd bindings/python
  PAR_LOG_WARNINGS=1 "$venv_python" -m pytest -vv --durations=10 \
    tests/test_mcp.py \
    tests/test_invoke_durability.py \
    tests/test_models.py \
    tests/test_runtime.py -q
)

wheel_dir_win="$(python -c 'import tempfile; print(tempfile.mkdtemp(prefix="par-win-wheel-"))')"
wheel_dir="$(cygpath -u "$wheel_dir_win")"
"$venv_python" -m pip wheel bindings/python \
  --no-build-isolation --no-deps -w "$wheel_dir_win"

find_built_wheel() {
  local found=""
  for candidate in "$wheel_dir"/par_runtime-*.whl; do
    [[ -f "$candidate" ]] || continue
    if [[ -n "$found" ]]; then
      echo "smoke-native-windows: multiple wheels found in $wheel_dir" >&2
      exit 1
    fi
    found="$candidate"
  done
  printf '%s' "$found"
}

wheel_file="$(find_built_wheel)"
if [[ -z "$wheel_file" ]]; then
  echo "smoke-native-windows: built wheel not found" >&2
  exit 1
fi
wheel_file_win="$(cygpath -w "$wheel_file")"
"$venv_wheel" tags --remove --platform-tag win_amd64 "$wheel_file_win"

# [wheel tags] rewrites the filename (py3-none-any -> py3-none-win_amd64),
# so re-scan before passing the artifact to the acceptance test.
wheel_file="$(find_built_wheel)"
if [[ -z "$wheel_file" || "$wheel_file" != *-win_amd64.whl ]]; then
  echo "smoke-native-windows: platform-tagged wheel not found" >&2
  exit 1
fi
wheel_file_win="$(cygpath -w "$wheel_file")"

version="$(sed -n 's/^(version "\([^"]*\)").*/\1/p' dune-project)"
python scripts/release-acceptance-test.py "$wheel_file_win" "$version"
