import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import { spawn } from "node:child_process";

const EXTENSION_PATH =
    process.env.PI_WEB_SERVICE_COMMANDS_EXTENSION_PATH ||
    path.resolve(
        import.meta.dirname,
        "../pi/global/agent/extensions/web-service-commands.ts"
    );

function runCommand(
    cmd: string,
    args: string[],
    options: { env?: NodeJS.ProcessEnv; cwd?: string; timeoutMs?: number } = {}
): Promise<{ stdout: string; stderr: string }> {
    return new Promise((resolve, reject) => {
        const p = spawn(cmd, args, {
            env: options.env,
            cwd: options.cwd,
            stdio: ["ignore", "pipe", "pipe"],
        });
        let stdout = "";
        let stderr = "";
        const timer = setTimeout(() => {
            p.kill();
            reject(new Error(`${cmd} ${args.join(" ")} timed out`));
        }, options.timeoutMs ?? 60_000);

        p.stdout.on("data", (d) => {
            stdout += d.toString();
        });
        p.stderr.on("data", (d) => {
            stderr += d.toString();
        });
        p.on("close", (code) => {
            clearTimeout(timer);
            if (code === 0) {
                resolve({ stdout, stderr });
            } else {
                reject(new Error(`${cmd} ${args.join(" ")} exited with code ${code}. Stderr: ${stderr}`));
            }
        });
        p.on("error", (err) => {
            clearTimeout(timer);
            reject(err);
        });
    });
}

async function withTempAgentDir<T>(
    providers: Record<string, unknown>,
    fn: (env: NodeJS.ProcessEnv, tempAgentDir: string) => Promise<T>
): Promise<T> {
    const tempAgentDir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-web-cmds-e2e-"));
    fs.writeFileSync(path.join(tempAgentDir, "models.json"), JSON.stringify({ providers }));
    try {
        return await fn(
            {
                ...process.env,
                PI_CODING_AGENT_DIR: tempAgentDir,
                PI_OFFLINE: "1",
            },
            tempAgentDir
        );
    } finally {
        fs.rmSync(tempAgentDir, { recursive: true, force: true });
    }
}

function runPiPrompt(
    prompt: string,
    options: {
        env: NodeJS.ProcessEnv;
        sessionDir?: string;
        continueSession?: boolean;
        systemPrompt?: string;
    }
) {
    const args = ["-p"];
    if (options.continueSession) {
        args.push("-c");
    }
    if (options.sessionDir) {
        args.push("--session-dir", options.sessionDir);
    } else {
        args.push("--no-session");
    }
    args.push(
        "--no-tools",
        "--no-extensions",
        "-e",
        EXTENSION_PATH,
        "--provider",
        "mock-provider",
        "--model",
        "mock-model"
    );
    if (options.systemPrompt) {
        args.push("--system-prompt", options.systemPrompt);
    }
    args.push(prompt);
    return runCommand("pi", args, { env: options.env });
}

function getSystemPromptText(body: any): string {
    return (body.messages || [])
        .filter((m: any) => m.role === "system")
        .map((m: any) => (typeof m.content === "string" ? m.content : JSON.stringify(m.content)))
        .join("\n");
}

function startMockChatServer() {
    const capturedBodies: any[] = [];
    const server = http.createServer((req, res) => {
        if (req.url?.includes("/chat/completions")) {
            let body = "";
            req.on("data", (chunk) => {
                body += chunk.toString();
            });
            req.on("end", () => {
                try {
                    capturedBodies.push(JSON.parse(body));
                } catch {
                    capturedBodies.push(body);
                }
                res.writeHead(200, {
                    "Content-Type": "text/event-stream",
                    "Cache-Control": "no-cache",
                    Connection: "keep-alive",
                });
                res.write(
                    "data: " +
                        JSON.stringify({
                            id: "chatcmpl-mock",
                            object: "chat.completion.chunk",
                            choices: [{ index: 0, delta: { role: "assistant", content: "ok" }, finish_reason: null }],
                        }) +
                        "\n\n"
                );
                res.write(
                    "data: " +
                        JSON.stringify({
                            id: "chatcmpl-mock",
                            object: "chat.completion.chunk",
                            choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
                        }) +
                        "\n\n"
                );
                res.write("data: [DONE]\n\n");
                res.end();
            });
            return;
        }

        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ data: [] }));
    });

    return { capturedBodies, server };
}

test("Mock LLM E2E: injects <ddev_web_container> section and keeps system prompt stable across turns", async () => {
    const { capturedBodies, server } = startMockChatServer();

    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const address = server.address();
    assert.ok(address && typeof address === "object");
    const mockBaseUrl = `http://127.0.0.1:${address.port}/v1`;

    try {
        await withTempAgentDir(
            {
                "mock-provider": {
                    baseUrl: mockBaseUrl,
                    api: "openai-completions",
                    apiKey: "sk-mock",
                    models: [{ id: "mock-model" }],
                },
            },
            async (env, tempAgentDir) => {
                const sessionDir = path.join(tempAgentDir, "sessions");

                // 1. Default system prompt — Turn 1
                await runPiPrompt("Reply with ok.", { env, sessionDir });

                // 2. Default system prompt — Turn 2 (continue session)
                await runPiPrompt("Reply with ok again.", { env, sessionDir, continueSession: true });

                // 3. Custom system prompt (--system-prompt)
                await runPiPrompt("Reply with ok.", { env, systemPrompt: "Custom system prompt." });

                assert.equal(capturedBodies.length, 3, "Expected three /chat/completions requests");

                for (const [index, body] of capturedBodies.entries()) {
                    const systemText = getSystemPromptText(body);
                    assert.ok(
                        systemText.includes("<ddev_web_container>"),
                        `Request ${index + 1}: expected <ddev_web_container> XML section in system prompt`
                    );
                    assert.ok(
                        systemText.includes("The following tools automatically execute in the DDEV web container:"),
                        `Request ${index + 1}: expected web container tools rule in system prompt`
                    );
                    assert.ok(
                        systemText.includes("Use `/usr/bin/npm` to run `npm` locally inside the `pi` container."),
                        `Request ${index + 1}: expected /usr/bin/npm rule in system prompt`
                    );
                }

                assert.equal(
                    getSystemPromptText(capturedBodies[1]),
                    getSystemPromptText(capturedBodies[0]),
                    "Expected system prompt on turn 2 to be byte-for-byte identical to turn 1"
                );

                assert.ok(
                    getSystemPromptText(capturedBodies[2]).includes("Custom system prompt."),
                    "Request 3: expected custom system prompt to be preserved"
                );
            }
        );
    } finally {
        server.close();
    }
});

test("Mock LLM E2E: loads custom tools from PI_WEB_TOOLS_FILE and keeps prompt stable across turns", async () => {
    const { capturedBodies, server } = startMockChatServer();

    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const address = server.address();
    assert.ok(address && typeof address === "object");
    const mockBaseUrl = `http://127.0.0.1:${address.port}/v1`;

    const manifestDir = fs.mkdtempSync(path.join(os.tmpdir(), "pi-web-tools-e2e-"));
    const manifestPath = path.join(manifestDir, "web-tools");
    fs.writeFileSync(
        manifestPath,
        "# Custom tools\n\n  testrunner  \npest\nphpunit\ninvalid tool!\n",
        "utf-8"
    );

    try {
        await withTempAgentDir(
            {
                "mock-provider": {
                    baseUrl: mockBaseUrl,
                    api: "openai-completions",
                    apiKey: "sk-mock",
                    models: [{ id: "mock-model" }],
                },
            },
            async (env, tempAgentDir) => {
                const sessionDir = path.join(tempAgentDir, "sessions");
                const customEnv = { ...env, PI_WEB_TOOLS_FILE: manifestPath };

                await runPiPrompt("Reply with ok.", { env: customEnv, sessionDir });

                await runPiPrompt("Reply with ok again.", {
                    env: customEnv,
                    sessionDir,
                    continueSession: true,
                });

                assert.equal(capturedBodies.length, 2, "Expected two /chat/completions requests");

                const turn1System = getSystemPromptText(capturedBodies[0]);
                const turn2System = getSystemPromptText(capturedBodies[1]);

                assert.ok(turn1System.includes("`testrunner`"), "expected `testrunner` in system prompt");
                assert.ok(turn1System.includes("`pest`"), "expected `pest` in system prompt");
                assert.ok(!turn1System.includes("invalid tool!"), "expected invalid identifier to be ignored");
                assert.equal(
                    turn1System.match(/`phpunit`/g)?.length,
                    1,
                    "expected duplicate `phpunit` to be deduplicated"
                );
                assert.equal(
                    turn2System,
                    turn1System,
                    "Expected system prompt on turn 2 to be byte-for-byte identical to turn 1"
                );
            }
        );
    } finally {
        fs.rmSync(manifestDir, { recursive: true, force: true });
        server.close();
    }
});
