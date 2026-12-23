# `afterword mcp`: Read-Only MCP Server

`afterword mcp` serves the local Afterword library to MCP clients (Claude Code, Codex, Claude Desktop, T3 Code)
over stdio, so an agent can browse, search, and read the user's recordings and transcripts. It is the same
read-only library the `afterword` CLI reads (`~/Library/Application Support/Afterword`, or `$AFTERWORD_DATA_DIR`,
or `--root PATH`), and it works while Afterword.app is closed. Decision: DEC-27.

## Tools

| Tool | What it returns | Bounds |
| --- | --- | --- |
| `list_recordings` | Live recordings, newest first (or `sort: "oldest"`): `id`, `shortId`, title, `createdAt` (UTC) and `createdAtLocal`, device, duration, transcript `engines`, `preferredEngine`, speakers, a preview, and — when set — `origin` (imported recordings: `source`, `via`, `captureDevice`, `alsoIn`; no filenames or IDs), `tags`, and `testing: true`. Filters: `since`, `before` (`30m`/`24h`/`7d`/`2w`, `YYYY-MM-DD`, ISO-8601), `device` (`watch`/`iphone`/`mac`: what it was recorded on, so an import whose device isn't known, shown as `Unknown`, matches none), `transcribed`, and the library's `source` (`afterword`/`voicememos`/`jpr`/`files`/`macwhisper`, one or a list: any), `tag` (one or a list: all), `testing` (boolean) — the same matching as `afterword list --source/--tag/--testing` ([docs/IMPORT.md](IMPORT.md#organization)). | `limit` 20 by default, at most 100; `offset` + `nextOffset` page the rest. Preview 160 characters. |
| `search` | Recordings whose title, device, speaker names, or transcript text contain the query (case-insensitive, exact phrase; the same matching as `afterword search`), each with up to 3 snippets: `engine`, `timestamp`, `startMs`, `speaker`, `text`, plus `origin`, `tags`, `testing` as in `list_recordings`. Filters: `since`, `before`, `device`, `source`, `tag`, `testing`. | `limit` 10 by default, at most 50; query at most 200 characters; snippets at most 280 characters, centered on the match. |
| `get_transcript` | One transcript by `id` (full UUID, unique prefix of 6+ characters, or `latest`), exactly as `afterword show` renders it: `markdown` (default), `plain`, `timestamped`, `srt`, `vtt`, or `json`. A second content block names the recording, the engine used, the other engines, and the character range. | Parts of `max_characters` (40,000 by default, 1,000–100,000), cut at a line break (a cue break for SRT/WebVTT); the info block gives the `offset` and `revision` for the next part, and a transcript that changed in between (a synced rename, a new transcript) is refused rather than misread. The parts concatenate to the full export. |

The registry is `AfterwordMCPTools.all` in `Packages/AfterwordCore/Sources/AfterwordCore/MCP/`; a later tool
(e.g. `get_summary`) is one more `MCPTool` entry there.

## Boundaries

- **Read-only.** No tool writes to the library, CloudKit, or the filesystem; it never creates a missing library
  folder. Changes will only ever go through the app (URL scheme / App Intents), not through MCP.
- **Live recordings only.** Recordings in Trash (`trashedAt`) and tombstones (`deletedAt`) never appear in a
  list or a search, and asking for one by ID or prefix returns the same "No recording with ID …" as an ID that
  never existed.
- **Nothing outside `Recordings/`.** Dictation history, Training Capture files, and audio bytes are never read.
  No tool takes a path; IDs must be UUIDs or hex prefixes, so path-like input is refused. Output carries no local
  paths (`hasLocalAudio` is a yes/no).
- **No silent engine fallback (Invariant 5).** `get_transcript` with an `engine` the recording lacks returns an
  error naming the engines it has, never another engine's transcript.
- **Strict arguments.** Unknown argument names are refused (`additionalProperties: false`), so there is no
  hidden switch such as "include trash".
- **Personal and Distribution builds alike.** No Training Capture code or strings; `scripts/verify-all.sh` runs
  `scripts/mcp-stdio-check.py` against both builds of the CLI.

## Protocol

Newline-delimited JSON-RPC 2.0 on stdin/stdout; each reply is one line. Diagnostics go to stderr, and stdout
is redirected to stderr for everything except replies, so nothing else can corrupt the stream.

- `initialize` echoes a supported `protocolVersion` (`2025-11-25`, `2025-06-18`, `2025-03-26`, `2024-11-05`)
  and offers `2025-11-25` for anything else. Capabilities: `tools` (`listChanged: false`) only.
- `ping`, `tools/list`, `tools/call`. Batches (arrays) are refused with `-32600`: MCP dropped them in 2025-06-18.
- Errors: `-32700` unparseable JSON (`id: null`), `-32600` not a JSON-RPC 2.0 request (or a null `id`),
  `-32601` unknown method (including `resources/*` and `prompts/*`), `-32602` unknown tool or malformed
  `tools/call` params. Problems with a tool's arguments, a missing recording, or a missing engine are tool
  results with `isError: true`, so the model can correct itself.
- Notifications (and a client's replies) get no reply. Requests are handled one at a time; at EOF on stdin the
  server exits 0.

## Registering it

Build the CLI (`swift build -c release --package-path Packages/AfterwordCore --product afterword`, binary at
`Packages/AfterwordCore/.build/release/afterword`) or use an installed `afterword`, then point the client at
`<afterword> mcp`. Use an absolute path; Claude Desktop does not expand `~`.

```bash
# Claude Code (all projects)
claude mcp add --scope user afterword -- /absolute/path/to/afterword mcp
```

```toml
# Codex: ~/.codex/config.toml
[mcp_servers.afterword]
command = "/absolute/path/to/afterword"
args = ["mcp"]
```

Claude Desktop, in `~/Library/Application Support/Claude/claude_desktop_config.json` (T3 Code takes the same
command and args):

```json
{ "mcpServers": { "afterword": { "command": "/absolute/path/to/afterword", "args": ["mcp"] } } }
```

## Testing

- `swift test --filter AfterwordMCPTests` in `Packages/AfterwordCore`: handshake and framing, `tools/list`
  schemas, every tool and format (byte-identical to `afterword show`), paging that rebuilds the full export,
  Invariant 5, Trash/tombstone/dictation/Training exclusions, path-like IDs, response caps, and an unchanged
  library tree.
- `python3 -I scripts/mcp-stdio-check.py <afterword>`: the real binary over stdio pipes against a synthetic
  library, through EOF.
