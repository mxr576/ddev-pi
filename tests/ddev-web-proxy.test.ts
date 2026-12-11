import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

const PROXY_PATH = path.resolve(import.meta.dirname, "../pi/ddev-web-proxy");

interface TestHarness {
    tmpDir: string;
    shimDir: string;
    webPathDir: string;
    projectDir: string;
    cleanup: () => void;
    addShim: (name: string) => string;
    addWebPathTool: (name: string, scriptBody: string) => string;
    addVendorBinTool: (name: string, scriptBody: string, dir?: string) => string;
    run: (
        cmd: string,
        args?: string[],
        opts?: { cwd?: string; env?: Record<string, string | undefined> }
    ) => { status: number | null; stdout: string; stderr: string };
}

function createHarness(): TestHarness {
    const baseTmp = fs.existsSync("/var/tmp") ? "/var/tmp" : os.tmpdir();
    const tmpDir = fs.mkdtempSync(path.join(baseTmp, "ddev-web-proxy-test-"));
    const shimDir = path.join(tmpDir, "shims");
    const webPathDir = path.join(tmpDir, "web-path");
    const projectDir = path.join(tmpDir, "project");

    fs.mkdirSync(shimDir, { recursive: true });
    fs.mkdirSync(webPathDir, { recursive: true });
    fs.mkdirSync(projectDir, { recursive: true });

    // Copy ddev-web-proxy into tmpDir (avoiding noexec on /tmp if the repo is in /tmp).
    const proxyCopy = path.join(tmpDir, "ddev-web-proxy");
    fs.copyFileSync(PROXY_PATH, proxyCopy);
    fs.chmodSync(proxyCopy, 0o755);

    // Symlink ddev-web-proxy into shimDir as well for direct invocation tests.
    fs.symlinkSync(proxyCopy, path.join(shimDir, "ddev-web-proxy"));

    // Mock ssh binary that strips ssh options/host and executes the remote bash command
    // with PATH pointing to webPathDir (simulating the web container's $PATH).
    const mockSshPath = path.join(shimDir, "ssh");
    fs.writeFileSync(
        mockSshPath,
        `#!/usr/bin/env bash
set -euo pipefail
while [ $# -gt 0 ]; do
  case "$1" in
    -o)
      shift 2
      ;;
    -t)
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      shift
      ;;
    *)
      break
      ;;
  esac
done

host="$1"
shift
if [ "$host" != "web" ]; then
  echo "mock ssh: expected host 'web', got '$host'" >&2
  exit 99
fi

remote_cmd="$1"
remote_cmd="\${remote_cmd//\\/proc\\/1\\/environ/\\/dev\\/null}"
exec env -i PATH="\${PI_TEST_WEB_PATH}:/usr/local/bin:/usr/bin:/bin" bash -c "$remote_cmd"
`,
        { mode: 0o755 }
    );

    return {
        tmpDir,
        shimDir,
        webPathDir,
        projectDir,
        cleanup() {
            fs.rmSync(tmpDir, { recursive: true, force: true });
        },
        addShim(name: string) {
            const target = path.join(shimDir, name);
            if (!fs.existsSync(target)) {
                fs.symlinkSync(proxyCopy, target);
            }
            return target;
        },
        addWebPathTool(name: string, scriptBody: string) {
            const target = path.join(webPathDir, name);
            fs.writeFileSync(target, `#!/usr/bin/env bash\n${scriptBody}\n`, { mode: 0o755 });
            return target;
        },
        addVendorBinTool(name: string, scriptBody: string, dir = projectDir) {
            const vendorBin = path.join(dir, "vendor/bin");
            fs.mkdirSync(vendorBin, { recursive: true });
            const target = path.join(vendorBin, name);
            fs.writeFileSync(target, `#!/usr/bin/env bash\n${scriptBody}\n`, { mode: 0o755 });
            return target;
        },
        run(cmd: string, args: string[] = [], opts = {}) {
            const env: Record<string, string> = {
                HOME: process.env.HOME || "/home/pi",
                PATH: `${shimDir}:/usr/bin:/bin`,
                PI_TEST_WEB_PATH: webPathDir,
            };
            if (opts.env) {
                for (const [k, v] of Object.entries(opts.env)) {
                    if (v === undefined) {
                        delete env[k];
                    } else {
                        env[k] = v;
                    }
                }
            }
            const res = spawnSync(path.join(shimDir, cmd), args, {
                cwd: opts.cwd ?? projectDir,
                env,
                encoding: "utf8",
            });
            return {
                status: res.status,
                stdout: res.stdout ?? "",
                stderr: res.stderr ?? "",
            };
        },
    };
}

test("ddev-web-proxy", async (t) => {
    await t.test("executes vendor/bin/<tool> for arbitrary custom tools when present", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addShim("pest");
        h.addVendorBinTool("pest", 'echo "VENDOR_BIN_PEST:$PWD:$*"');
        h.addWebPathTool("pest", 'echo "PATH_PEST:$PWD:$*"');

        const res = h.run("pest", ["--filter", "Unit"]);
        assert.equal(res.status, 0, `stderr: ${res.stderr}`);
        assert.equal(res.stdout.trim(), `VENDOR_BIN_PEST:${h.projectDir}:--filter Unit`);
    });

    await t.test("falls back to <tool> on web $PATH when vendor/bin/<tool> does not exist", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addShim("rector");
        h.addWebPathTool("rector", 'echo "PATH_RECTOR:$PWD:$*"');

        const res = h.run("rector", ["process", "src"]);
        assert.equal(res.status, 0, `stderr: ${res.stderr}`);
        assert.equal(res.stdout.trim(), `PATH_RECTOR:${h.projectDir}:process src`);
    });

    await t.test("supports direct ddev-web-proxy <tool> invocation for both vendor/bin and $PATH", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addVendorBinTool("customlint", 'echo "VENDOR_CUSTOMLINT:$*"');
        h.addWebPathTool("globaltool", 'echo "PATH_GLOBALTOOL:$*"');

        const resVendor = h.run("ddev-web-proxy", ["customlint", "--strict"]);
        assert.equal(resVendor.status, 0, `stderr: ${resVendor.stderr}`);
        assert.equal(resVendor.stdout.trim(), "VENDOR_CUSTOMLINT:--strict");

        const resPath = h.run("ddev-web-proxy", ["globaltool", "--version"]);
        assert.equal(resPath.status, 0, `stderr: ${resPath.stderr}`);
        assert.equal(resPath.stdout.trim(), "PATH_GLOBALTOOL:--version");

        const resNoArgs = h.run("ddev-web-proxy", []);
        assert.equal(resNoArgs.status, 1);
        assert.match(resNoArgs.stderr, /Usage: ddev-web-proxy/);
    });

    await t.test("preserves argument escaping for spaces, quotes, and shell metacharacters", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addShim("argdump");
        h.addWebPathTool(
            "argdump",
            'printf "%s\\n" "$#"\nfor a in "$@"; do printf "[%s]\\n" "$a"; done'
        );

        const args = [
            "hello world",
            `it's "quoted"`,
            "$DO_NOT_EXPAND; echo injected",
            "line1\nline2",
        ];
        const res = h.run("argdump", args);
        assert.equal(res.status, 0, `stderr: ${res.stderr}`);
        assert.equal(
            res.stdout,
            "4\n[hello world]\n[it's \"quoted\"]\n[$DO_NOT_EXPAND; echo injected]\n[line1\nline2]\n"
        );
    });

    await t.test("forwards caller environment variables including empty values and blocks internal vars", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addShim("envcheck");
        h.addWebPathTool(
            "envcheck",
            'printf "FOO=%s\\nEMPTY=%s\\nDDEV=%s\\n" "${FOO:-UNSET}" "${EMPTY-UNSET}" "${DDEV_SHOULD_NOT_FORWARD:-UNSET}"'
        );

        const res = h.run("envcheck", [], {
            env: {
                FOO: "bar baz",
                EMPTY: "",
                DDEV_SHOULD_NOT_FORWARD: "blocked",
            },
        });
        assert.equal(res.status, 0, `stderr: ${res.stderr}`);
        assert.equal(res.stdout, "FOO=bar baz\nEMPTY=\nDDEV=UNSET\n");
    });

    await t.test("resolves vendor/bin/<tool> relative to target working directory", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        const subDir = path.join(h.projectDir, "sub");
        fs.mkdirSync(subDir, { recursive: true });

        h.addShim("pest");
        h.addVendorBinTool("pest", 'echo "VENDOR_BIN_ROOT:$PWD"');
        h.addWebPathTool("pest", 'echo "PATH_SUB:$PWD"');

        const resRoot = h.run("pest", [], { cwd: h.projectDir });
        assert.equal(resRoot.status, 0, `stderr: ${resRoot.stderr}`);
        assert.equal(resRoot.stdout.trim(), `VENDOR_BIN_ROOT:${h.projectDir}`);

        const resSub = h.run("pest", [], { cwd: subDir });
        assert.equal(resSub.status, 0, `stderr: ${resSub.stderr}`);
        assert.equal(resSub.stdout.trim(), `PATH_SUB:${subDir}`);
    });

    await t.test("preserves non-zero exit codes and stderr from remote tool", () => {
        const h = createHarness();
        t.after(() => h.cleanup());

        h.addShim("failtool");
        h.addWebPathTool("failtool", 'echo "boom" >&2\nexit 42');

        const res = h.run("failtool", []);
        assert.equal(res.status, 42);
        assert.equal(res.stderr.trim(), "boom");
    });
});
