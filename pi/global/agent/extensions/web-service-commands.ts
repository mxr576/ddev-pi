//#ddev-generated
import * as fs from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { isToolCallEventType } from "@earendil-works/pi-coding-agent";

// Tools forwarded to the DDEV web container via /usr/local/bin system shims.
const BUILTIN_WEB_TOOLS = ["php", "composer", "drush", "phpunit", "phpstan", "phpcs", "phpcbf", "behat", "yarn", "npm"] as const;

const DEFAULT_WEB_TOOLS_FILE = "/var/www/html/.ddev/pi/web-tools";
const VALID_TOOL_NAME = /^[a-zA-Z0-9_-]+$/;

// Optional leading `VAR=val` assignments before the tool invocation.
const ENV_PREFIX = `(?:[A-Za-z_][A-Za-z0-9_]*=(?:"[^"]*"|'[^']*'|\\S*)\\s+)*`;

function loadWebTools(): string[] {
  const tools = new Set<string>(BUILTIN_WEB_TOOLS);
  const manifestPath = process.env.PI_WEB_TOOLS_FILE || DEFAULT_WEB_TOOLS_FILE;

  try {
    const content = fs.readFileSync(manifestPath, "utf-8");
    for (const rawLine of content.split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line || line.startsWith("#")) continue;
      if (!VALID_TOOL_NAME.test(line)) continue;
      tools.add(line);
    }
  } catch {
    // Missing or unreadable manifest file is treated as no custom tools.
  }

  return Array.from(tools);
}

export default function (pi: ExtensionAPI) {
  const webTools = loadWebTools();
  // Sort longest-first so hyphenated custom tools (e.g. php-cs-fixer) match before shorter prefixes (e.g. php).
  const sortedToolsForPattern = [...webTools].sort((a, b) => b.length - a.length);
  // Pattern matching any web tool invocation, bare or prefixed with (./)vendor/bin/
  const webToolPattern = new RegExp(
    `^(${ENV_PREFIX})(?:\\./)?(?:vendor/bin/)?(${sortedToolsForPattern.join("|")})(?![a-zA-Z0-9_-])`
  );

  pi.on("before_agent_start", async (event) => {
    const toolList = webTools.map((t) => `\`${t}\``).join(", ");

    event.systemPromptOptions.sections.ddev_web_container =
      `The following tools automatically execute in the DDEV web container: ${toolList}.\n` +
      "All required environment variables (SIMPLETEST_DB, SIMPLETEST_BASE_URL, MINK_DRIVER_ARGS_WEBDRIVER, etc.) and working directory are preserved automatically.\n" +
      "Run tools directly without prefixing with `ssh web` or `ddev exec`.\n" +
      "Use `/usr/bin/npm` to run `npm` locally inside the `pi` container.\n" +
      "Share data between `pi` and `web` tools via `/var/www/html` or stdin/stdout (`/tmp` is unshared).";
  });

  pi.on("tool_call", async (event, ctx) => {
    if (!isToolCallEventType("bash", event)) return;

    const originalCmd = event.input.command;
    if (originalCmd.startsWith("ssh web")) return;

    const match = originalCmd.match(webToolPattern);
    if (!match) return;

    const envPrefix = match[1];
    const toolName = match[2];

    // Normalize any prefixed invocation (e.g., `vendor/bin/phpunit`, `./drush`)
    // to the bare tool name so it resolves directly to the /usr/local/bin shim.
    if (!originalCmd.startsWith(`${envPrefix}${toolName}`)) {
      event.input.command = originalCmd.replace(
        new RegExp(`^(${ENV_PREFIX})(?:\\./)?(?:vendor/bin/)?${toolName}`),
        `$1${toolName}`
      );
    }

    ctx.ui.notify(`Routed to web container: ${toolName}`, "info");
  });
}
