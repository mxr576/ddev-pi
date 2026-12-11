#!/usr/bin/env bats

# Bats is a testing framework for Bash
# Documentation https://bats-core.readthedocs.io/en/stable/
# Bats libraries documentation https://github.com/ztombol/bats-docs

# For local tests, install bats-core, bats-assert, bats-file, bats-support
# And run this in the add-on root directory:
#   bats ./tests/test.bats
# To exclude release tests:
#   bats ./tests/test.bats --filter-tags '!release'
# For debugging:
#   bats ./tests/test.bats --show-output-of-passing-tests --verbose-run --print-output-on-failure

setup_file() {
  set -eu -o pipefail

  # Override this variable for your add-on:
  export GITHUB_REPO=mxr576/ddev-pi

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  export SHARED_PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p "${HOME}/tmp"
  export SHARED_TESTDIR="$(mktemp -d "${HOME}/tmp/${SHARED_PROJNAME}.XXXXXX")"
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
}

teardown_file() {
  set -eu -o pipefail
  if [ -f "${SHARED_TESTDIR}/.shared_pi_started" ]; then
    ddev delete -Oy "${SHARED_PROJNAME}" >/dev/null 2>&1 || true
  fi
  # Persist TESTDIR if running inside GitHub Actions. Useful for uploading test result artifacts
  # See example at https://github.com/ddev/github-action-add-on-test#preserving-artifacts
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${SHARED_TESTDIR}" >> "${GITHUB_ENV}"
  else
    [ -n "${SHARED_TESTDIR:-}" ] && rm -rf "${SHARED_TESTDIR}"
  fi
}

setup() {
  set -eu -o pipefail

  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support

  export PROJNAME="${SHARED_PROJNAME}"
  export TESTDIR="${SHARED_TESTDIR}"
  cd "${TESTDIR}"
}

teardown() {
  set -eu -o pipefail
  if [ -f "${BATS_TEST_TMPDIR}/cleanup_custom_web_tools" ]; then
    rm -f "${TESTDIR}/.ddev/pi/web-tools"
    rm -f "${TESTDIR}/.ddev/pi/entrypoint.d/50-custom-web-tools.sh"
    rm -rf "${TESTDIR}/vendor/bin"
    ddev exec --service pi rm -f /home/pi/.local/bin/custom-vendor-tool /home/pi/.local/bin/custom-path-tool >/dev/null 2>&1 || true
    ddev exec --service web sudo rm -f /usr/local/bin/custom-path-tool >/dev/null 2>&1 || true
  fi
  if [ -f "${BATS_TEST_TMPDIR}/iso_projname" ]; then
    local iso_proj
    iso_proj="$(cat "${BATS_TEST_TMPDIR}/iso_projname")"
    ddev delete -Oy "${iso_proj}" >/dev/null 2>&1 || true
  fi
  if [ -f "${BATS_TEST_TMPDIR}/iso_testdir" ] && [ -z "${GITHUB_ENV:-}" ]; then
    local iso_dir
    iso_dir="$(cat "${BATS_TEST_TMPDIR}/iso_testdir")"
    [ -n "${iso_dir}" ] && rm -rf "${iso_dir}"
  fi
}

# Lazily initializes a single shared DDEV + pi project for runtime and hook tests.
ensure_shared_pi() {
  export PROJNAME="${SHARED_PROJNAME}"
  export TESTDIR="${SHARED_TESTDIR}"
  cd "${TESTDIR}"

  if [ -f "${TESTDIR}/.shared_pi_ready" ]; then
    return 0
  fi

  touch "${TESTDIR}/.shared_pi_started"
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site
  assert_success
  run ddev add-on get "${DIR}"
  assert_success
  run ddev start -y --profiles=pi
  assert_success
  touch "${TESTDIR}/.shared_pi_ready"
}

# Restarts only the pi container (~2-3s) instead of the entire DDEV stack,
# and waits for entrypoint.sh to finish.
restart_pi() {
  docker restart "ddev-${PROJNAME}-pi" >/dev/null
  for _ in $(seq 1 30); do
    if ddev exec --service pi test -f /tmp/.entrypoint_finished >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "Timed out waiting for /tmp/.entrypoint_finished after restarting pi" >&2
  return 1
}

# Creates an isolated DDEV project for fresh-install or image-rebuild tests.
setup_isolated_project() {
  export PROJNAME="test-$(basename "${GITHUB_REPO}")-iso-${BATS_TEST_NUMBER}"
  export TESTDIR="$(mktemp -d "${HOME}/tmp/${PROJNAME}.XXXXXX")"
  echo "${PROJNAME}" > "${BATS_TEST_TMPDIR}/iso_projname"
  echo "${TESTDIR}" > "${BATS_TEST_TMPDIR}/iso_testdir"

  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site
  assert_success
}

health_checks() {
  DDEV_DEBUG=true run ddev launch
  assert_success
  assert_output --partial "FULLURL https://${PROJNAME}.ddev.site"
}

# ==============================================================================
# Host-only tests (no DDEV containers required)
# ==============================================================================

@test "clipboard: host command falls back to OSC 52 when python3 is unavailable" {
  set -eu -o pipefail
  echo "# Testing clipboard host command fallback" >&3

  HOST_TEST_DIR="$(mktemp -d "${HOME}/tmp/host-test.XXXXXX")"
  mkdir -p "${HOST_TEST_DIR}/.ddev/pi"

  FAKE_BIN="$(mktemp -d "${HOME}/tmp/fakebin.XXXXXX")"
  ln -s "$(command -v bash)" "${FAKE_BIN}/bash"
  ln -s "$(command -v dirname)" "${FAKE_BIN}/dirname"
  ln -s "$(command -v rm)" "${FAKE_BIN}/rm"

  cat <<'EOF' > "${FAKE_BIN}/ddev"
#!/usr/bin/env bash
echo "MOCK_DDEV_ARGS: $@"
exit 0
EOF
  chmod +x "${FAKE_BIN}/ddev"

  run env -i HOME="${HOME}" DDEV_APPROOT="${HOST_TEST_DIR}" PATH="${FAKE_BIN}" bash "${DIR}/commands/host/pi" --version
  rm -rf "${FAKE_BIN}" "${HOST_TEST_DIR}"

  assert_output --partial "Falling back to terminal OSC 52 clipboard sync"
  assert_output --partial "PI_CLIPBOARD_OSC52=1"
}

# ==============================================================================
# Shared DDEV + pi runtime tests (no container restart needed)
# ==============================================================================

@test "web toolchain proxies: multiplexed SSH connection is established and handles concurrent calls" {
  set -eu -o pipefail
  echo "# Testing tool proxy SSH multiplexing and concurrency" >&3

  ensure_shared_pi

  # Ensure any pre-existing SSH ControlMaster is closed before verifying initial state.
  ddev exec --service pi ssh -O exit web >/dev/null 2>&1 || true

  # 1. Before running any tool, verify 0 persistent SSH connections exist to port 22 (:0016).
  run ddev exec --service pi bash -c "grep -c ':0016 01 ' /proc/net/tcp || true"
  assert_output "0"

  # 2. Invoke a proxied tool (php) to establish initial connection and trigger control master.
  run ddev exec --service pi php -v
  assert_success
  assert_output --partial "PHP"

  # 3. Behavioral proof: verify that exactly 1 persistent TCP connection to port 22 (:0016)
  # is maintained in ESTABLISHED state (01) by ControlPersist.
  # If ControlMaster/ControlPersist is disabled, the connection closes immediately and this outputs "0".
  run ddev exec --service pi bash -c "grep -c ':0016 01 ' /proc/net/tcp || true"
  assert_output "1"

  # 4. Verify that the SSH control socket was created in /tmp and the master daemon responds.
  run ddev exec --service pi bash -c "find /tmp -maxdepth 1 -name 'ssh-*' -type s | grep -q 'ssh-'"
  assert_success
  run ddev exec --service pi ssh -O check web
  assert_success

  # 5. Verify that concurrent tool proxy invocations complete successfully over
  # the multiplexed connection without connection resets or socket contention.
  run ddev exec --service pi bash << 'EOF'
    set -eu
    for i in $(seq 1 8); do
      php -r "echo \"concurrent-$i\n\";" &
    done
    wait
EOF
  assert_success
  for i in $(seq 1 8); do
    assert_output --partial "concurrent-$i"
  done

  # 6. Verify that even after running concurrent proxy calls, all traffic was multiplexed
  # through that single persistent TCP connection (still exactly 1).
  run ddev exec --service pi bash -c "grep -c ':0016 01 ' /proc/net/tcp || true"
  assert_output "1"
}

@test "entrypoint.d: empty directory does not cause errors" {
  set -eu -o pipefail
  ensure_shared_pi
  run ddev exec --service pi echo "container is up"
  assert_success
  assert_output --partial "container is up"
}

@test "entrypoint readiness flag is created after startup" {
  set -eu -o pipefail
  ensure_shared_pi
  run ddev exec --service pi test -f /tmp/.entrypoint_finished
  assert_success
}

@test "clipboard: container interceptor and host helper work in tandem" {
  set -eu -o pipefail
  echo "# Testing clipboard integration with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Verify PI_CLIPBOARD_OSC52 defaults to 0 in the container
  run ddev exec --service pi bash -c 'echo "${PI_CLIPBOARD_OSC52:-}"'
  assert_success
  assert_output "0"

  # 1. Test Container-side Interceptor
  # xclip, xsel, wl-copy should write to the shared volume file bridge.
  run ddev exec --service pi bash -c "echo 'interceptor-test-content' | xclip"
  assert_success

  # Verify the pending file exists and contains the correct data.
  assert_file_exists "${TESTDIR}/.ddev/pi/.clipboard_pending"
  run cat "${TESTDIR}/.ddev/pi/.clipboard_pending"
  assert_output --partial "interceptor-test-content"

  # 2. Test Host-side Python Helper
  # Start the helper on the host pointing to the pending file.
  python3 "${TESTDIR}/.ddev/pi/clipboard-helper.py" "${TESTDIR}/.ddev/pi/.clipboard_pending" > "${TESTDIR}/.ddev/clipboard-test.log" 2>&1 &
  HELPER_PID=$!

  # Wait a moment for the helper to process and delete the file.
  for i in $(seq 1 20); do
    [ ! -f "${TESTDIR}/.ddev/pi/.clipboard_pending" ] && break
    sleep 0.1
  done

  # Terminate helper
  kill "${HELPER_PID}" || true
  wait "${HELPER_PID}" 2>/dev/null || true

  # The pending file should have been deleted by the helper.
  assert_file_not_exists "${TESTDIR}/.ddev/pi/.clipboard_pending"

  # Verify in logs that the helper started and attempted copying.
  run cat "${TESTDIR}/.ddev/clipboard-test.log"
  assert_output --partial "Starting clipboard helper"

  rm -f "${TESTDIR}/.ddev/clipboard-test.log"
}

@test "web toolchain proxies: transparently forward commands to web container" {
  set -eu -o pipefail
  echo "# Testing web toolchain proxy shims with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Verify shims are installed and executable on $PATH
  run ddev exec --service pi which php composer drush phpunit behat yarn npm
  assert_success

  # Verify vendor/bin tool rewriting and execution via shim
  mkdir -p "${TESTDIR}/vendor/bin"
  cat << 'EOF' > "${TESTDIR}/vendor/bin/behat"
#!/usr/bin/env bash
echo "behat-mock-executed: $@"
EOF
  chmod +x "${TESTDIR}/vendor/bin/behat"

  run ddev exec --service pi behat --version
  assert_success
  assert_output --partial "behat-mock-executed: --version"

  rm -rf "${TESTDIR}/vendor/bin"

  # Verify direct invocation works and reaches web container
  run ddev exec --service pi php -v
  assert_success
  assert_output --partial "PHP"

  run ddev exec --service pi composer --version
  assert_success
  assert_output --partial "Composer"

  run ddev exec --service pi yarn --version
  assert_success

  run ddev exec --service pi npm --version
  assert_success
}

@test "make: executes targets calling proxied web tools" {
  set -eu -o pipefail
  echo "# Testing make calling proxied web tools with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Verify make is installed in the PI container
  run ddev exec --service pi which make
  assert_success

  # Execute a Makefile target that invokes a proxied tool (php).
  # Under the old bash alias approach, make subshells (/bin/sh) could not resolve
  # bash functions. The /usr/local/bin proxy shim resolves seamlessly.
  run ddev exec --service pi bash -c '
    cat << "EOF" > /var/www/html/Makefile.test
test:
	php -r "echo \"make-proxy-works\n\";"
EOF
    make -f /var/www/html/Makefile.test test
    rm -f /var/www/html/Makefile.test
  '
  assert_success
  assert_output --partial "make-proxy-works"
}

@test "extension management: pi install and list extensions work end-to-end" {
  set -eu -o pipefail
  echo "# Testing extension installation e2e with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Create a local extension fixture inside the project directory
  mkdir -p "${TESTDIR}/pi-test-extension"
  cat << 'EOF' > "${TESTDIR}/pi-test-extension/package.json"
{
  "name": "pi-test-extension",
  "version": "1.0.0",
  "type": "module",
  "main": "index.js"
}
EOF
  cat << 'EOF' > "${TESTDIR}/pi-test-extension/index.js"
export default function (pi) {}
EOF

  # 1. Test global scope install
  run ddev exec --service pi pi install /var/www/html/pi-test-extension
  assert_success

  # Verify extension appears in pi list
  run ddev exec --service pi pi list
  assert_success
  assert_output --partial "pi-test-extension"

  # Clean up global extension
  run ddev exec --service pi pi remove /var/www/html/pi-test-extension
  assert_success

  # 2. Test project scope install (-l)
  run ddev exec --service pi pi install -l /var/www/html/pi-test-extension
  assert_success

  # Verify extension appears in pi list
  run ddev exec --service pi pi list
  assert_success
  assert_output --partial "pi-test-extension"

  # Clean up project extension
  run ddev exec --service pi pi remove -l /var/www/html/pi-test-extension
  assert_success

  rm -rf "${TESTDIR}/pi-test-extension"
}

@test "web-service-commands extension and proxy: unit and E2E tests" {
  set -eu -o pipefail
  echo "# Testing web-service-commands extension and ddev-web-proxy with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Stage unit and E2E tests in the project root (mounted at /var/www/html)
  mkdir -p "${TESTDIR}/_pi_test/tests" "${TESTDIR}/_pi_test/pi"
  cp "${DIR}/pi/ddev-web-proxy" "${TESTDIR}/_pi_test/pi/"
  cp "${DIR}/tests/ddev-web-proxy.test.ts" "${TESTDIR}/_pi_test/tests/"
  cp "${DIR}/tests/web-service-commands.test.ts" "${TESTDIR}/_pi_test/tests/"
  cp "${DIR}/tests/web-service-commands.e2e.test.ts" "${TESTDIR}/_pi_test/tests/"

  # Run proxy unit tests and extension unit + E2E tests inside the pi container
  run ddev exec --service pi node /var/www/html/_pi_test/tests/ddev-web-proxy.test.ts
  assert_success

  run ddev exec --service pi bash -c 'PI_WEB_SERVICE_COMMANDS_EXTENSION_PATH=/home/pi/.pi/agent/extensions/web-service-commands.ts node /var/www/html/_pi_test/tests/web-service-commands.test.ts'
  assert_success

  run ddev exec --service pi bash -c 'PI_WEB_SERVICE_COMMANDS_EXTENSION_PATH=/home/pi/.pi/agent/extensions/web-service-commands.ts node /var/www/html/_pi_test/tests/web-service-commands.e2e.test.ts'
  assert_success

  # Clean up staged test files
  rm -rf "${TESTDIR}/_pi_test"
}

@test "bashrc.d: contributed script defines alias available in interactive shell" {
  set -eu -o pipefail
  echo "# Testing bashrc.d/ seam with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Copy the fixture bashrc.d script into .ddev/pi/bashrc.d/ so it is
  # mounted into the container at /home/pi/.bashrc.d and sourced by ~/.bashrc.
  BASHRC_D_DIR="${TESTDIR}/.ddev/pi/bashrc.d"
  mkdir -p "${BASHRC_D_DIR}"
  cp "${DIR}/tests/testdata/bashrc.d/50-test-alias.sh" "${BASHRC_D_DIR}/50-test-alias.sh"
  chmod +x "${BASHRC_D_DIR}/50-test-alias.sh"

  # Open an interactive shell so ~/.bashrc is sourced, then check
  # that the alias defined in the fixture is available.
  run ddev exec --service pi bash -i -c 'type pi-test-alias'
  rm -f "${BASHRC_D_DIR}/50-test-alias.sh"

  assert_success
  assert_output --partial "pi-test-alias"
}

# ==============================================================================
# Shared DDEV + pi hook/config restart tests (fast pi-only restarts)
# ==============================================================================

@test "terminal suspension: Ctrl+Z is disabled in keybindings and container wrapper" {
  set -eu -o pipefail
  echo "# Testing Ctrl+Z terminal suspension disabling with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # 1. Verify keybindings.json initializes app.suspend as an empty array
  run ddev exec --service pi node -e "
    const fs = require('fs');
    const path = process.env.HOME + '/.pi/agent/keybindings.json';
    const kb = JSON.parse(fs.readFileSync(path, 'utf8'));
    if (!Array.isArray(kb['app.suspend']) || kb['app.suspend'].length !== 0) {
      console.error('Expected app.suspend to be [], got:', kb['app.suspend']);
      process.exit(1);
    }
  "
  assert_success

  # 2. Verify KeybindingsManager resolves app.suspend to [] and does not match Ctrl+Z (\x1a)
  run ddev exec --service pi node --input-type=module -e "
    import { KeybindingsManager } from '/home/pi/.npm-global/pi/node_modules/@earendil-works/pi-coding-agent/dist/core/keybindings.js';
    const km = KeybindingsManager.create(process.env.HOME + '/.pi/agent');
    const effective = km.getEffectiveConfig();
    if (!Array.isArray(effective['app.suspend']) || effective['app.suspend'].length !== 0) {
      console.error('Expected effective app.suspend to be [], got:', effective['app.suspend']);
      process.exit(1);
    }
    if (km.matches('\x1a', 'app.suspend')) {
      console.error('Ctrl+Z unexpectedly matched app.suspend');
      process.exit(1);
    }
  "
  assert_success

  # 3. Verify container wrapper (~/.pi/agent/bin/pi) disables TTY suspension via stty
  run ddev exec --service pi grep -q "stty susp undef" /home/pi/.pi/agent/bin/pi
  assert_success

  # 4. Verify existing legacy/broken app.suspend value (empty string) is migrated to [] on restart
  run ddev exec --service pi bash -c "
    echo '{\"app.suspend\": \"\"}' > \${HOME}/.pi/agent/keybindings.json
  "
  assert_success

  restart_pi

  run ddev exec --service pi node -e "
    const fs = require('fs');
    const path = process.env.HOME + '/.pi/agent/keybindings.json';
    const kb = JSON.parse(fs.readFileSync(path, 'utf8'));
    if (!Array.isArray(kb['app.suspend']) || kb['app.suspend'].length !== 0) {
      console.error('Expected app.suspend to be migrated to [], got:', kb['app.suspend']);
      process.exit(1);
    }
  "
  assert_success
}

@test "entrypoint.d: hooks run in lexicographic order" {
  set -eu -o pipefail
  ensure_shared_pi

  HOOK_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${HOOK_DIR}"

  cat > "${HOOK_DIR}/10-first.sh" <<'EOF'
#!/usr/bin/env bash
echo "10-first" >> /tmp/hook-order.log
EOF
  chmod +x "${HOOK_DIR}/10-first.sh"

  cat > "${HOOK_DIR}/50-second.sh" <<'EOF'
#!/usr/bin/env bash
echo "50-second" >> /tmp/hook-order.log
EOF
  chmod +x "${HOOK_DIR}/50-second.sh"

  restart_pi

  run ddev exec --service pi cat /tmp/hook-order.log
  assert_success
  assert_output --partial "10-first"
  assert_output --partial "50-second"

  # Verify 10-first appears before 50-second in the file.
  run ddev exec --service pi bash -c 'grep -n "10-first" /tmp/hook-order.log | cut -d: -f1'
  assert_success
  FIRST_LINE="${output}"

  run ddev exec --service pi bash -c 'grep -n "50-second" /tmp/hook-order.log | cut -d: -f1'
  assert_success
  SECOND_LINE="${output}"

  rm -f "${HOOK_DIR}/10-first.sh" "${HOOK_DIR}/50-second.sh"
  [ "${FIRST_LINE}" -lt "${SECOND_LINE}" ]
}

@test "entrypoint.d: failing hook emits warning but container keeps running" {
  set -eu -o pipefail
  ensure_shared_pi

  HOOK_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${HOOK_DIR}"

  cat > "${HOOK_DIR}/10-failing.sh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "${HOOK_DIR}/10-failing.sh"

  cat > "${HOOK_DIR}/20-after-failure.sh" <<'EOF'
#!/usr/bin/env bash
echo "still-running" >> /tmp/post-failure.log
EOF
  chmod +x "${HOOK_DIR}/20-after-failure.sh"

  restart_pi

  # Container must still be reachable.
  run ddev exec --service pi echo "alive"
  assert_success
  assert_output --partial "alive"

  # The hook that follows the failing one must still have run.
  run ddev exec --service pi cat /tmp/post-failure.log
  assert_success
  assert_output --partial "still-running"

  # Verify the warning was emitted in the container logs.
  run ddev logs -s pi
  rm -f "${HOOK_DIR}/10-failing.sh" "${HOOK_DIR}/20-after-failure.sh"
  assert_success
  assert_output --partial "WARNING: 10-failing.sh exited with a non-zero status"
}

@test "entrypoint.d: successful hook produces observable side effects" {
  set -eu -o pipefail
  ensure_shared_pi

  HOOK_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${HOOK_DIR}"

  cat > "${HOOK_DIR}/50-side-effect.sh" <<'EOF'
#!/usr/bin/env bash
touch /tmp/hook-ran.marker
EOF
  chmod +x "${HOOK_DIR}/50-side-effect.sh"

  restart_pi

  run ddev exec --service pi test -f /tmp/hook-ran.marker
  rm -f "${HOOK_DIR}/50-side-effect.sh"
  assert_success
}

@test "entrypoint.d: fixture sentinel script writes marker file on startup" {
  set -eu -o pipefail
  echo "# Testing entrypoint.d/ sentinel fixture with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Copy the fixture sentinel script into .ddev/pi/entrypoint.d/ so it is
  # mounted and executed by entrypoint.sh on container startup.
  ENTRYPOINT_D_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${ENTRYPOINT_D_DIR}"
  cp "${DIR}/tests/testdata/entrypoint.d/50-sentinel.sh" "${ENTRYPOINT_D_DIR}/50-sentinel.sh"
  chmod +x "${ENTRYPOINT_D_DIR}/50-sentinel.sh"

  restart_pi

  # The sentinel file must exist, proving the hook ran during startup.
  run ddev exec --service pi test -f /tmp/entrypoint-sentinel.marker
  rm -f "${ENTRYPOINT_D_DIR}/50-sentinel.sh"
  assert_success
}

@test "entrypoint.d: failing fixture script does not crash the container" {
  set -eu -o pipefail
  echo "# Testing entrypoint.d/ warning-not-crash behavior with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  # Copy the fixture failing script into .ddev/pi/entrypoint.d/.
  ENTRYPOINT_D_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${ENTRYPOINT_D_DIR}"
  cp "${DIR}/tests/testdata/entrypoint.d/60-failing.sh" "${ENTRYPOINT_D_DIR}/60-failing.sh"
  chmod +x "${ENTRYPOINT_D_DIR}/60-failing.sh"

  restart_pi

  # The container must still be reachable and healthy despite the failing hook.
  run ddev exec --service pi echo "still-healthy"
  assert_success
  assert_output --partial "still-healthy"

  # Verify the warning was emitted in the container logs.
  run ddev logs -s pi
  rm -f "${ENTRYPOINT_D_DIR}/60-failing.sh"
  assert_success
  assert_output --partial "WARNING: 60-failing.sh exited with a non-zero status"
}

@test "custom web tools: declarative registration via .ddev/pi/web-tools and entrypoint.d/" {
  set -eu -o pipefail
  echo "# Testing declarative custom web tool registration with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  touch "${BATS_TEST_TMPDIR}/cleanup_custom_web_tools"

  # 1. Declare custom tools in .ddev/pi/web-tools (including comments, blank lines, and whitespace).
  cat << 'EOF' > "${TESTDIR}/.ddev/pi/web-tools"
# Custom project web tools
custom-vendor-tool

  custom-path-tool
EOF

  # 2. Provision shims in pi via .ddev/pi/entrypoint.d/.
  ENTRYPOINT_D_DIR="${TESTDIR}/.ddev/pi/entrypoint.d"
  mkdir -p "${ENTRYPOINT_D_DIR}"
  cat << 'EOF' > "${ENTRYPOINT_D_DIR}/50-custom-web-tools.sh"
#!/usr/bin/env bash
mkdir -p "${HOME}/.local/bin"
ln -sf /usr/local/bin/ddev-web-proxy "${HOME}/.local/bin/custom-vendor-tool"
ln -sf /usr/local/bin/ddev-web-proxy "${HOME}/.local/bin/custom-path-tool"
EOF
  chmod +x "${ENTRYPOINT_D_DIR}/50-custom-web-tools.sh"

  write_custom_tool_stub() {
    local prefix="$1"
    local exit_code="$2"
    cat <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "--fail" ]; then
  echo "${prefix}-fail-stderr" >&2
  exit ${exit_code}
fi
echo "${prefix}-stdout:\${1:-}:env=\${CUSTOM_TOOL_VAR:-unset}:host=\$(hostname)"
echo "${prefix}-stderr-msg" >&2
EOF
  }

  # 3a. Provision a vendor/bin/<tool> binary in the shared project directory.
  mkdir -p "${TESTDIR}/vendor/bin"
  write_custom_tool_stub "vendor" 42 > "${TESTDIR}/vendor/bin/custom-vendor-tool"
  chmod +x "${TESTDIR}/vendor/bin/custom-vendor-tool"

  # 3b. Provision a system $PATH binary inside the web container.
  write_custom_tool_stub "path" 7 | ddev exec --service web bash -c '
    sudo tee /usr/local/bin/custom-path-tool >/dev/null && sudo chmod +x /usr/local/bin/custom-path-tool
  '

  # 4. Restart pi so entrypoint.d/ creates the shims.
  restart_pi

  # Capture web container hostname to prove execution happens in web, not pi.
  WEB_HOST="$(ddev exec --service web hostname | tr -d '\r\n')"

  # Verify shims are on $PATH in pi.
  run ddev exec --service pi which custom-vendor-tool custom-path-tool
  assert_success

  # 5. Verify vendor/bin/<tool> execution in web, stdout/stderr, and env var forwarding.
  run ddev exec --service pi bash -c 'CUSTOM_TOOL_VAR="from-vendor-caller" custom-vendor-tool hello'
  assert_success
  assert_output --partial "vendor-stdout:hello:env=from-vendor-caller:host=${WEB_HOST}"
  assert_output --partial "vendor-stderr-msg"

  # Verify non-zero exit code preservation for vendor/bin/<tool>.
  run ddev exec --service pi custom-vendor-tool --fail
  assert_failure 42
  assert_output --partial "vendor-fail-stderr"

  # 6. Verify $PATH fallback tool execution in web, stdout/stderr, and env var forwarding.
  run ddev exec --service pi bash -c 'CUSTOM_TOOL_VAR="from-path-caller" custom-path-tool world'
  assert_success
  assert_output --partial "path-stdout:world:env=from-path-caller:host=${WEB_HOST}"
  assert_output --partial "path-stderr-msg"

  # Verify non-zero exit code preservation for $PATH tool.
  run ddev exec --service pi custom-path-tool --fail
  assert_failure 7
  assert_output --partial "path-fail-stderr"
}

@test "web toolchain proxies: forward caller environment variables across SSH" {
  set -eu -o pipefail
  echo "# Testing caller environment variable forwarding in tool proxies with project ${SHARED_PROJNAME}" >&3

  ensure_shared_pi

  cat << 'EOF' > "${TESTDIR}/.ddev/.env.web"
MINK_DRIVER_ARGS_WEBDRIVER=["chrome", {"browserName": "chrome"}]
EOF

  run ddev restart -y
  assert_success
  run ddev start -y --profiles=pi
  assert_success

  # Verify web container PID 1 baseline environment variables with spaces are preserved without corruption
  run ddev exec --service pi php -r 'echo getenv("MINK_DRIVER_ARGS_WEBDRIVER");'
  assert_success
  assert_output '["chrome", {"browserName": "chrome"}]'

  # Verify empty string override takes effect and overrides container defaults
  run ddev exec --service pi bash -c 'BROWSERTEST_OUTPUT_DIRECTORY="" php -r '\''var_dump(getenv("BROWSERTEST_OUTPUT_DIRECTORY"));'\'''
  assert_success
  assert_output 'string(0) ""'

  # Verify custom value override takes effect
  run ddev exec --service pi bash -c 'BROWSERTEST_OUTPUT_DIRECTORY="/custom/path" php -r '\''echo getenv("BROWSERTEST_OUTPUT_DIRECTORY");'\'''
  assert_success
  assert_output '/custom/path'

  # Verify standard test and runtime prefixes (including caller override of PID 1 baseline)
  run ddev exec --service pi bash << 'EOF'
    XDEBUG_MODE=coverage \
    SIMPLETEST_BASE_URL="http://example.com" \
    MINK_DRIVER_ARGS_WEBDRIVER='["chrome"]' \
    BEHAT_PARAMS='{"extensions":{}}' \
    PHP_CUSTOM_VAR="custom_val" \
    php -r 'echo getenv("XDEBUG_MODE") . "|" . getenv("SIMPLETEST_BASE_URL") . "|" . getenv("MINK_DRIVER_ARGS_WEBDRIVER") . "|" . getenv("BEHAT_PARAMS") . "|" . getenv("PHP_CUSTOM_VAR");'
EOF
  assert_success
  assert_output 'coverage|http://example.com|["chrome"]|{"extensions":{}}|custom_val'

  # Verify arbitrary custom caller variables are forwarded automatically while internal variables remain blocked
  run ddev exec --service pi bash << 'EOF'
    CUSTOM_VAR="arbitrary_passthrough" \
    PROJECT_TEST_KEY="exported_val" \
    PI_INTERNAL_SECRET="must_not_leak" \
    NPM_CONFIG_PREFIX="/home/pi/.npm-global" \
    php -r 'echo getenv("CUSTOM_VAR") . "|" . getenv("PROJECT_TEST_KEY") . "|" . (getenv("PI_INTERNAL_SECRET") ?: "blocked") . "|" . (getenv("NPM_CONFIG_PREFIX") ?: "blocked");'
EOF
  rm -f "${TESTDIR}/.ddev/.env.web"
  assert_success
  assert_output 'arbitrary_passthrough|exported_val|blocked|blocked'
}

# ==============================================================================
# Isolated fresh-install & image-rebuild tests
# ==============================================================================

@test "install from directory" {
  set -eu -o pipefail
  setup_isolated_project
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3

  run ddev start -y
  assert_success
  run ddev add-on get "${DIR}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}

# bats test_tags=release
@test "install from release" {
  set -eu -o pipefail
  setup_isolated_project
  echo "# ddev add-on get ${GITHUB_REPO} with project ${PROJNAME} in $(pwd)" >&3

  run ddev start -y
  assert_success
  run ddev add-on get "${GITHUB_REPO}"
  assert_success
  run ddev restart -y
  assert_success
  health_checks
}

@test "build.d: contributed script installs package into PI container" {
  set -eu -o pipefail
  setup_isolated_project
  echo "# Testing build.d/ seam with project ${PROJNAME} in $(pwd)" >&3

  run ddev add-on get "${DIR}"
  assert_success

  # Copy the fixture build script into .ddev/pi/build.d/ so it is picked
  # up when the PI image is (re)built.
  BUILD_D_DIR="${TESTDIR}/.ddev/pi/build.d"
  mkdir -p "${BUILD_D_DIR}"
  cp "${DIR}/tests/testdata/build.d/50-test-package.sh" "${BUILD_D_DIR}/50-test-package.sh"
  chmod +x "${BUILD_D_DIR}/50-test-package.sh"

  run ddev start -y --profiles=pi
  assert_success

  # The fixture script installs 'tree', which must now be present inside the
  # running PI container.
  run ddev exec --service pi which tree
  assert_success

  run ddev exec --service pi tree --version
  assert_success
}
