#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
workdir="$(mktemp -d)"

cleanup() {
    rm -rf "$workdir"
}
trap cleanup EXIT

fail() {
    echo "[ERROR] $*" >&2
    exit 1
}

copy_runtime() {
    local target="$1"
    mkdir -p "$target"
    cp "$repo_root/run_transparent_singularity.sh" "$target/"
    cp "$repo_root/container_runtime.sh" "$target/"
    cp "$repo_root/ts_deactivate_" "$target/"
    cp "$repo_root/ts_binaryFinder.sh" "$target/"
    cp "$repo_root/ts_binaryFinderExcludes.txt" "$target/"
}

assert_no_modulefile() {
    local root="$1"
    local modulefile="$root/containers/modules/brainvisa/6.0.36.lua"
    if [[ -e "$modulefile" ]]; then
        echo "[ERROR] Unexpected modulefile content:" >&2
        cat "$modulefile" >&2
        exit 1
    fi
}

invalid_root="$workdir/invalid"
invalid_container_dir="$invalid_root/containers/brainvisa_6.0.36_"
copy_runtime "$invalid_container_dir"

set +e
invalid_output="$(cd "$invalid_container_dir" && bash run_transparent_singularity.sh --container brainvisa_6.0.36_.simg 2>&1)"
invalid_status=$?
set -e

if [[ "$invalid_status" -eq 0 ]]; then
    echo "$invalid_output" >&2
    fail "Malformed container name unexpectedly succeeded."
fi
if [[ "$invalid_output" != *"Container name must match name_version_YYYYMMDD"* ]]; then
    echo "$invalid_output" >&2
    fail "Malformed container name did not report the validation error."
fi
assert_no_modulefile "$invalid_root"

binary_finder_root="$workdir/binary-finder"
binary_finder_bin="$binary_finder_root/bin"
mkdir -p "$binary_finder_bin"
copy_runtime "$binary_finder_root"
cat > "$binary_finder_bin/itksnap" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$binary_finder_bin/itksnap"

set +e
binary_finder_output="$(
    cd "$binary_finder_root" &&
    env -i PATH="/usr/bin:/bin" DEPLOY_PATH="$binary_finder_bin" DEPLOY_BINS="" bash ./ts_binaryFinder.sh 2>&1
)"
binary_finder_status=$?
set -e

if [[ "$binary_finder_status" -ne 0 ]]; then
    echo "$binary_finder_output" >&2
    fail "Binary finder failed when no DEPLOY_ENV variables were present."
fi
if [[ "$(cat "$binary_finder_root/commands.txt")" != "itksnap" ]]; then
    echo "$binary_finder_output" >&2
    cat "$binary_finder_root/commands.txt" >&2
    fail "Binary finder did not write the expected command."
fi
if [[ -s "$binary_finder_root/env.txt" ]]; then
    cat "$binary_finder_root/env.txt" >&2
    fail "Binary finder should write an empty env.txt when no DEPLOY_ENV variables are present."
fi

introspection_root="$workdir/introspection"
introspection_container_dir="$introspection_root/containers/brainvisa_6.0.36_20260613"
copy_runtime "$introspection_container_dir"

fake_bin="$workdir/fake-bin"
mkdir -p "$fake_bin"
cat > "$fake_bin/singularity" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --silent ]]; then
    shift
fi
case "$1" in
    pull)
        touch "$3"
        exit 0
        ;;
    exec)
        if [[ "$*" == *" /bin/true" ]]; then
            exit 0
        fi
        if [[ "$*" == *" cat /README.md" ]]; then
            exit 1
        fi
        if [[ "$*" == *"ts_binaryFinder.sh"* ]]; then
            exit 98
        fi
        exit 0
        ;;
    version)
        echo "3.10.0"
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
cat > "$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 22
EOF
ln -s singularity "$fake_bin/apptainer"
chmod +x "$fake_bin/singularity" "$fake_bin/curl"

set +e
introspection_output="$(
    cd "$introspection_container_dir" &&
    PATH="$fake_bin:$PATH" bash run_transparent_singularity.sh --container brainvisa_6.0.36_20260613.simg 2>&1
)"
introspection_status=$?
set -e

if [[ "$introspection_status" -eq 0 ]]; then
    echo "$introspection_output" >&2
    fail "Failed container introspection unexpectedly succeeded."
fi
if [[ "$introspection_output" != *"Could not inspect executables"* ]]; then
    echo "$introspection_output" >&2
    fail "Failed container introspection did not report the executable discovery error."
fi
assert_no_modulefile "$introspection_root"


# Test literal matching in ts_binaryFinder.sh for tool names containing '.' and '+'
literal_root="$workdir/binary-finder-literal"
literal_bin="$literal_root/bin"
mkdir -p "$literal_bin"
copy_runtime "$literal_root"
for tool in "c++" "foo.bar" "python3X10" "python3.10" "h5c++"; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$literal_bin/$tool"
    chmod +x "$literal_bin/$tool"
done
ln -s "foo.bar" "$literal_bin/link.tool"
printf 'foo+bar\n' >> "$literal_root/ts_binaryFinderExcludes.txt"
printf '#!/usr/bin/env bash\nexit 0\n' > "$literal_bin/foooobar"
chmod +x "$literal_bin/foooobar"

(
    cd "$literal_root"
    env -i PATH="/usr/bin:/bin" DEPLOY_PATH="$literal_bin" DEPLOY_BINS="" bash ./ts_binaryFinder.sh
)
sorted_cmds="$(LC_ALL=C sort "$literal_root/commands.txt")"
expected_cmds="$(printf '%s\n' "c++" "foo.bar" "foooobar" "link.tool" "python3X10")"
if [[ "$sorted_cmds" != "$expected_cmds" ]]; then
    echo "Unexpected commands.txt:" >&2
    echo "$sorted_cmds" >&2
    fail "ts_binaryFinder.sh did not perform literal exclusion matching."
fi

# Test atomic curl download (failure cleans partial and never creates final container; success moves into place)
curl_dl_bin="$workdir/curl-dl-bin"
mkdir -p "$curl_dl_bin"
for tool in awk bash bc cat chmod cut dirname find grep head jq ln mkdir mv python3 readlink rm sed sort touch tr; do
    if command -v "$tool" >/dev/null 2>&1; then
        ln -s "$(command -v "$tool")" "$curl_dl_bin/$tool"
    fi
done
cat > "$curl_dl_bin/singularity" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --silent ]]; then
    shift
fi
case "$1" in
    --version) echo "singularity-ce version 3.10.0" ;;
    version) echo "3.10.0" ;;
    exec)
        if [[ "$*" == *"ts_binaryFinder.sh"* ]]; then
            echo "example_tool" > commands.txt
            : > env.txt
        fi
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
cat > "$curl_dl_bin/curl" <<'EOF'
#!/usr/bin/env bash
# Fail registry probes; succeed HEAD only for standard AWS S3 object storage.
args="$*"
if [[ "$args" == *"--head"* ]]; then
    if [[ "$args" == *"https://neurocontainers.s3.us-east-2.amazonaws.com/"* && "$args" != *"temporary-builds-new"* ]]; then
        exit 0
    fi
    exit 22
fi
if [[ "$args" == *"%{time_total}"* ]]; then
    echo "0.01"
    exit 0
fi
if [[ "$args" == *"quay.io"* || "$args" == *"ghcr.io"* ]]; then
    exit 22
fi
printf '%s\n' "$args" >> "${MOCK_LOG:?}"
out=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-o" || "$1" == "--output" ]]; then
        out="$2"
        shift 2
        continue
    fi
    shift
done
if [[ -z "$out" ]]; then
    exit 99
fi
printf 'partial-data' > "$out"
if [[ "${MOCK_CURL_FAIL:-0}" == "1" ]]; then
    exit 22
fi
exit 0
EOF
chmod +x "$curl_dl_bin/singularity" "$curl_dl_bin/curl"

curl_fail_dir="$workdir/curl-fail/containers/demo_1.0_20260613"
copy_runtime "$curl_fail_dir"
cp "$repo_root"/{ts_render_artifacts.sh,artifact_renderer.py,ts_command_metadata.sh,wrapper_legacy.py,ts_sanitize_lua_help.sh,ts_uninstall.sh} "$curl_fail_dir/"
curl_log="$workdir/curl-calls.log"
: > "$curl_log"

set +e
(
    cd "$curl_fail_dir"
    PATH="$curl_dl_bin" CVMFS_DISABLE=1 MOCK_CURL_FAIL=1 MOCK_LOG="$curl_log" \
        bash ./run_transparent_singularity.sh --container demo_1.0_20260613.simg >/dev/null 2>&1
)
curl_fail_status=$?
set -e
[[ "$curl_fail_status" -ne 0 ]] || fail "Failed curl download unexpectedly succeeded."
[[ ! -e "$curl_fail_dir/demo_1.0_20260613.simg" ]] || fail "Failed curl download left final .simg behind."
[[ ! -e "$curl_fail_dir/demo_1.0_20260613.simg.partial" ]] || fail "Failed curl download left .partial file behind."
grep -Fq -- "--fail --location --retry 5 --retry-delay 2 -o demo_1.0_20260613.simg.partial" "$curl_log" || fail "curl did not use expected atomic/retry flags: $(cat "$curl_log")"

curl_ok_dir="$workdir/curl-ok/containers/demo_1.0_20260613"
copy_runtime "$curl_ok_dir"
cp "$repo_root"/{ts_render_artifacts.sh,artifact_renderer.py,ts_command_metadata.sh,wrapper_legacy.py,ts_sanitize_lua_help.sh,ts_uninstall.sh} "$curl_ok_dir/"
(
    cd "$curl_ok_dir"
    PATH="$curl_dl_bin" CVMFS_DISABLE=1 MOCK_CURL_FAIL=0 MOCK_LOG="$curl_log" \
        bash ./run_transparent_singularity.sh --container demo_1.0_20260613.simg >/dev/null
)
[[ -f "$curl_ok_dir/demo_1.0_20260613.simg" ]] || fail "Successful curl download did not produce final .simg."
[[ ! -e "$curl_ok_dir/demo_1.0_20260613.simg.partial" ]] || fail "Successful curl download left .partial file behind."

# Test atomic aria2c download with -x8 -s8 -c flags
cat > "$curl_dl_bin/aria2c" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_LOG:?}"
out=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "-o" ]]; then
        out="$2"
        shift 2
        continue
    fi
    shift
done
[[ -n "$out" ]] || exit 99
printf 'aria-data' > "$out"
if [[ "${MOCK_ARIA_FAIL:-0}" == "1" ]]; then
    printf 'ctrl' > "${out}.aria2"
    exit 1
fi
exit 0
EOF
chmod +x "$curl_dl_bin/aria2c"

aria_log="$workdir/aria-calls.log"
: > "$aria_log"
aria_fail_dir="$workdir/aria-fail/containers/demo_1.0_20260613"
copy_runtime "$aria_fail_dir"
cp "$repo_root"/{ts_render_artifacts.sh,artifact_renderer.py,ts_command_metadata.sh,wrapper_legacy.py,ts_sanitize_lua_help.sh,ts_uninstall.sh} "$aria_fail_dir/"
set +e
(
    cd "$aria_fail_dir"
    PATH="$curl_dl_bin" CVMFS_DISABLE=1 MOCK_ARIA_FAIL=1 MOCK_LOG="$aria_log" \
        bash ./run_transparent_singularity.sh --container demo_1.0_20260613.simg >/dev/null 2>&1
)
aria_fail_status=$?
set -e
[[ "$aria_fail_status" -ne 0 ]] || fail "Failed aria2c download unexpectedly succeeded."
[[ ! -e "$aria_fail_dir/demo_1.0_20260613.simg" ]] || fail "Failed aria2c download left final .simg behind."
[[ ! -e "$aria_fail_dir/demo_1.0_20260613.simg.partial" ]] || fail "Failed aria2c download left .partial file behind."
[[ ! -e "$aria_fail_dir/demo_1.0_20260613.simg.partial.aria2" ]] || fail "Failed aria2c download left .aria2 control file behind."
grep -Fq -- "-x8 -s8 -c -o demo_1.0_20260613.simg.partial" "$aria_log" || fail "aria2c did not use expected flags: $(cat "$aria_log")"

aria_ok_dir="$workdir/aria-ok/containers/demo_1.0_20260613"
copy_runtime "$aria_ok_dir"
cp "$repo_root"/{ts_render_artifacts.sh,artifact_renderer.py,ts_command_metadata.sh,wrapper_legacy.py,ts_sanitize_lua_help.sh,ts_uninstall.sh} "$aria_ok_dir/"
(
    cd "$aria_ok_dir"
    PATH="$curl_dl_bin" CVMFS_DISABLE=1 MOCK_ARIA_FAIL=0 MOCK_LOG="$aria_log" \
        bash ./run_transparent_singularity.sh --container demo_1.0_20260613.simg >/dev/null
)
[[ -f "$aria_ok_dir/demo_1.0_20260613.simg" ]] || fail "Successful aria2c download did not produce final .simg."
[[ ! -e "$aria_ok_dir/demo_1.0_20260613.simg.partial" ]] || fail "Successful aria2c download left .partial file behind."

# Test wrapper_legacy.py recognizes neurodesk-retired-v1 wrappers as DISABLED
python3 - "$repo_root" <<'PYEOF'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import wrapper_legacy

retired = (
    b"#!/usr/bin/env bash\n"
    b"# neurodesk-retired-v1\n"
    b"echo 'Container retired. Pull manually with apptainer pull docker://vnmd/demo:1.0'\n"
    b"exit 1\n"
)
state, replacement = wrapper_legacy._classify_wrapper(
    Path("/cvmfs/containers/demo_1.0_20260613"), "demo", retired
)
assert state is wrapper_legacy.WrapperState.DISABLED, f"expected DISABLED, got {state}"
assert replacement is None, f"expected None replacement, got {replacement}"
PYEOF

echo "[INFO] Invalid container metadata tests passed."
