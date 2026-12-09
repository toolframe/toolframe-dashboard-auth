#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python_version=3.14.7

# Run the shell checks inside an owned, disposable workspace. The wrapper saves
# diagnostics before cleanup and retains failed or active environments.
python_path="$(uv python find --system "$python_version")"
if [[ -z "${TOOLFRAME_TEST_WORKSPACE:-}" ]]; then
  exec "$python_path" "$project_root/scripts/verification_workspace.py" \
    --prefix dashboard-auth-ci- -- bash "$project_root/scripts/ci.sh" "$@"
fi
work_dir="$TOOLFRAME_TEST_WORKSPACE"
artifacts_dir="${TOOLFRAME_TEST_ARTIFACTS:?Run validation through the workspace wrapper}"
printf 'Validation workspace: %s\n' "$work_dir"
source_dir="$work_dir/toolframe-dashboard-auth"
mkdir -p "$source_dir" \
  "$work_dir/dist" "$work_dir/empty-cwd"
tar --exclude='.git' --exclude='.venv' --exclude='dist' \
  --exclude='.local' --exclude='.issues' --exclude='.worktrees' --exclude='build' \
  --exclude='__pycache__' --exclude='.pytest_cache' --exclude='.ruff_cache' \
  -cf - -C "$project_root" . | tar -xf - -C "$source_dir"
unset PYTHONPATH PYTHONHOME VIRTUAL_ENV
export PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1 UV_NO_PROGRESS=1
export UV_CACHE_DIR="$work_dir/uv-cache"
"$python_path" --version
uv --version
cd "$source_dir"

# Keep the locked development tools; install the selected SDK wheel explicitly.
uv export --locked --no-hashes --no-emit-project --no-emit-package toolframe-sdk \
  --output-file "$work_dir/test-requirements.txt" > /dev/null
# With no format flags, uv builds an sdist and then a wheel from that sdist.
uv build --no-sources --python "$python_path" --out-dir "$work_dir/dist"

project_wheels=("$work_dir"/dist/*.whl)
selection="$artifacts_dir/sdk-selection"
"$python_path" -I "$source_dir/scripts/pypi_selection.py" resolve \
  --candidate-wheel "${project_wheels[0]}" --output "$selection"
"$python_path" -I "$source_dir/scripts/pypi_selection.py" verify \
  --directory "$selection" --candidate-wheel "${project_wheels[0]}" \
  --wheel-constraints "$work_dir/selected-wheels.txt"
export UV_CONSTRAINT="$work_dir/selected-wheels.txt"
sdk_wheels=("$selection"/wheels/toolframe_sdk-*.whl)
test_python="$work_dir/test-venv/bin/python"
uv venv --python "$python_path" "$work_dir/test-venv"
# Compile pure-Python dependency bytecode during setup to reduce first-import work.
uv pip install --python "$test_python" --no-sources --strict --compile-bytecode \
  -r "$work_dir/test-requirements.txt" \
  "${sdk_wheels[0]}" "${project_wheels[0]}[ui]" 'twine==7.0.0'
uv pip check --python "$test_python"
if [[ "${TOOLFRAME_LINT_IN_QUALITY:-0}" != 1 ]]; then
  "$test_python" -m ruff check src tests scripts
fi
(
  cd "$work_dir/empty-cwd"
  "$test_python" -I -m pytest -q -p no:cacheprovider --durations=5 "$source_dir/tests"
)
"$test_python" -m twine check --strict "$work_dir"/dist/*.whl "$work_dir"/dist/*.tar.gz

# A separate environment receives only the actual runtime dependencies, no dev tools.
runtime_python="$work_dir/runtime-venv/bin/python"
uv venv --python "$python_path" "$work_dir/runtime-venv"
uv pip install --python "$runtime_python" --no-sources --strict \
  "${sdk_wheels[0]}" "${project_wheels[0]}"
uv pip check --python "$runtime_python"
cd "$work_dir/empty-cwd"
"$runtime_python" -I "$source_dir/scripts/wheel_smoke.py" "$selection/selection.json"

dist_dir="$artifacts_dir/dist"
mkdir "$dist_dir"
cp "$work_dir"/dist/*.whl "$work_dir"/dist/*.tar.gz "$dist_dir/"
(cd "$dist_dir" && shasum -a 256 -- *.whl *.tar.gz) > "$selection/distributions.sha256"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'sdk-selection=%s\n' "$selection" >> "$GITHUB_OUTPUT"
  printf 'dist-dir=%s\n' "$dist_dir" >> "$GITHUB_OUTPUT"
fi
printf 'All validation passed. Distributions: %s\n' "$dist_dir"
