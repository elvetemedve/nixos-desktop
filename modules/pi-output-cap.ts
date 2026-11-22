// Pi extension: keeps large tool results out of the context window. Output
// over MAX_CHARS is replaced by its start and end, plus the path of a file
// holding all of it. Pi's own bash limit (50 KB) is too high for a local model:
// a few such results fill the window and force a slow compaction.
//
// `read` isn't capped: it already takes an offset and a limit, and capping it
// would break the way back to a saved file.
import { randomUUID } from "node:crypto";
import { mkdtemp, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const MAX_CHARS = 12_000;
const HEAD_CHARS = 8_000;
const TAIL_CHARS = 3_000;
const CAPPED_TOOLS = new Set(["bash", "codemode"]);

const isHighSurrogate = (unit: number) => (unit & 0xfc00) === 0xd800;
const isLowSurrogate = (unit: number) => (unit & 0xfc00) === 0xdc00;

export default function (pi: ExtensionAPI) {
  let outputDir: Promise<string> | undefined;

  // A private directory per Pi process. XDG_RUNTIME_DIR is cleared at logout,
  // and tool output can contain secrets.
  async function save(text: string) {
    outputDir ??= mkdtemp(join(process.env.XDG_RUNTIME_DIR || tmpdir(), "pi-tool-output-"));
    const file = join(await outputDir, `${randomUUID()}.txt`);
    await writeFile(file, text, { mode: 0o600 });
    return file;
  }

  pi.on("tool_result", async (event) => {
    // A codemode script needs the complete results of the tools it calls. Only
    // what the script finally returns to the model is capped.
    if (!CAPPED_TOOLS.has(event.toolName) || event.parentToolCallId) return;

    const text = event.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("\n");
    if (text.length <= MAX_CHARS) return;

    let headEnd = HEAD_CHARS;
    if (isHighSurrogate(text.charCodeAt(headEnd - 1))) headEnd--;
    let tailStart = text.length - TAIL_CHARS;
    if (isLowSurrogate(text.charCodeAt(tailStart))) tailStart++;
    const head = text.slice(0, headEnd);

    // When Pi already truncated the output, its file has more than `text`, and
    // offsets into `text` don't apply to it.
    const piFile = (event.details as { fullOutputPath?: string } | undefined)?.fullOutputPath;
    let file = piFile;
    if (!file) {
      try {
        file = await save(text);
      } catch {
        // Too much context is better than output the model can't get back.
        return;
      }
    }

    const start = piFile ? "START" : Buffer.byteLength(head) + 1;
    const notice =
      `\n\n[Output capped: ${tailStart - headEnd} characters omitted here. Full output: ${file}. ` +
      `Search it with \`ctx PATTERN ${file}\` or read a range with ` +
      `\`tail -c +${start} ${file} | head -c 8000\`.]\n\n`;

    return {
      content: [
        { type: "text" as const, text: head + notice + text.slice(tailStart) },
        ...event.content.filter((block) => block.type !== "text"),
      ],
    };
  });
}
