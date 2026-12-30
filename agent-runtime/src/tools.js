'use strict';

const fs = require('fs').promises;
const fsSync = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const { MAIL_TOOLS, isMailTool } = require('./mail-tools');
const { REGISTRY_TOOL } = require('./registry-tool');

const MAX_READ_CHARS = 120000;
const MAX_SHELL_CHARS = 80000;
const MAX_GREP_MATCHES = 50;
const MAX_GLOB_RESULTS = 200;

const TOOLS = [
  {
    type: 'function',
    function: {
      name: 'list_directory',
      description:
        'List files and subdirectories in a path (non-recursive). Prefer this before guessing filenames.',
      parameters: {
        type: 'object',
        properties: {
          path: {
            type: 'string',
            description: 'Directory path (default ".")',
          },
        },
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'glob_files',
      description:
        'Find files by glob pattern under a root (e.g. "**/*.js", "tests/**/*.sh"). Uses find; respects max results.',
      parameters: {
        type: 'object',
        properties: {
          pattern: {
            type: 'string',
            description: 'Glob-like pattern; ** and * supported via find heuristics',
          },
          root: {
            type: 'string',
            description: 'Search root (default ".")',
          },
        },
        required: ['pattern'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'grep_search',
      description:
        'Search file contents for a regex/string (ripgrep if available, else grep -R). Returns matching lines with paths.',
      parameters: {
        type: 'object',
        properties: {
          pattern: { type: 'string', description: 'Regex or fixed string' },
          path: {
            type: 'string',
            description: 'File or directory to search (default ".")',
          },
          glob: {
            type: 'string',
            description: 'Optional file filter e.g. "*.js" (rg --glob)',
          },
          case_insensitive: { type: 'boolean' },
          fixed_string: {
            type: 'boolean',
            description: 'Treat pattern as literal string',
          },
        },
        required: ['pattern'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'read_file',
      description:
        'Read a UTF-8 file. For large files use offset (1-based line) and limit (line count).',
      parameters: {
        type: 'object',
        properties: {
          path: { type: 'string' },
          offset: {
            type: 'number',
            description: '1-based start line (optional)',
          },
          limit: {
            type: 'number',
            description: 'Max lines to return (optional)',
          },
        },
        required: ['path'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'write_file',
      description:
        'Create or overwrite a file. Prefer search_replace for existing files. Creates parent dirs.',
      parameters: {
        type: 'object',
        properties: {
          path: { type: 'string' },
          content: { type: 'string' },
        },
        required: ['path', 'content'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'search_replace',
      description:
        'Edit a file by replacing an exact string. old_string must appear exactly once unless replace_all is true.',
      parameters: {
        type: 'object',
        properties: {
          path: { type: 'string' },
          old_string: { type: 'string' },
          new_string: { type: 'string' },
          replace_all: {
            type: 'boolean',
            description: 'Replace every occurrence (default false)',
          },
        },
        required: ['path', 'old_string', 'new_string'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'delete_file',
      description: 'Delete a file.',
      parameters: {
        type: 'object',
        properties: {
          path: { type: 'string' },
        },
        required: ['path'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'directory_path',
      description:
        'Return the full path for one hub location — never guess or hand-build paths. kind: inbox|outbox|archive|journal (per slug, defaults to your own agent), docs, logs, root, project (requires `project` name from the registry projects list), session (requires `conversation_id`). Returns the path only; no listing.',
      parameters: {
        type: 'object',
        properties: {
          kind: {
            type: 'string',
            description:
              'inbox | outbox | archive | journal | docs | project | logs | session | root',
            enum: [
              'inbox',
              'outbox',
              'archive',
              'journal',
              'docs',
              'project',
              'logs',
              'session',
              'root',
            ],
          },
          slug: {
            type: 'string',
            description:
              'Agent slug the path belongs to ("hub" for hub-level paths). Defaults to your own agent slug.',
          },
          project: {
            type: 'string',
            description: "Project name (required when kind='project').",
          },
          conversation_id: {
            type: 'string',
            description: "Conversation id (required when kind='session').",
          },
        },
        required: ['kind'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'execute_shell_command',
      description:
        'Run a shell command. Use for tests, git status/diff, builds. Avoid destructive git unless the task requires it. Output is truncated if huge.',
      parameters: {
        type: 'object',
        properties: {
          command: { type: 'string' },
          timeout: {
            type: 'number',
            description: 'Timeout ms (default 60000, max 300000)',
          },
          cwd: {
            type: 'string',
            description: 'Working directory (default process cwd)',
          },
        },
        required: ['command'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'fetch_url',
      description: 'HTTP GET a URL; returns text body (truncated).',
      parameters: {
        type: 'object',
        properties: {
          url: { type: 'string' },
        },
        required: ['url'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'journal_search',
      description:
        'Search dated journal files (FTS keyword search, no embeddings). Product agents: your product journals only. Hub: all products (optional product_slug filter). Use for historical recall ("what did we decide/learn about X?") instead of grepping; then read_file a specific hit if needed.',
      parameters: {
        type: 'object',
        properties: {
          query: {
            type: 'string',
            description: 'Keyword query (plain text works)',
          },
          product_slug: {
            type: 'string',
            description: 'Limit to one registry product slug (hub scope only; ignored in product scope)',
          },
          since: {
            type: 'string',
            description: 'Inclusive YYYY-MM-DD lower bound on journal date',
          },
          until: {
            type: 'string',
            description: 'Inclusive YYYY-MM-DD upper bound on journal date',
          },
          limit: {
            type: 'number',
            description: 'Max hits (default 8, clamp 1-20)',
          },
        },
        required: ['query'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'hire_helper',
      description:
        'Hire a cheap in-turn helper for bounded read-only work (research, search, summarize, test-extract). Returns text; you review and act. Helpers cannot write, mail, or hire. If the pool is full or hire fails, do the work yourself.',
      parameters: {
        type: 'object',
        properties: {
          kind: {
            type: 'string',
            description: 'research | search | summarize | test-extract',
          },
          justification: {
            type: 'string',
            description: 'One sentence why this hire is cheaper than doing it yourself.',
          },
          prompt: {
            type: 'string',
            description: 'Exact task for the helper (paths, URLs, done-when detail).',
          },
          done_when: {
            type: 'string',
            description: 'How the helper knows it is finished.',
          },
        },
        required: ['kind', 'justification', 'prompt', 'done_when'],
      },
    },
  },
];

const HELPER_READONLY = [
  'list_directory',
  'glob_files',
  'grep_search',
  'read_file',
  'fetch_url',
];

// Registry tool (operator directive 2026-12-30): one read-only registry_query
// for every non-helper agent — replaces hand-reading registry.json.
TOOLS.push(REGISTRY_TOOL);

const HELPER_TOOLS = TOOLS.filter((t) => HELPER_READONLY.includes(t.function.name));

function helperToolsForKind(kind) {
  const names = new Set(HELPER_READONLY);
  if (String(kind || '').trim() === 'test-extract') names.add('execute_shell_command');
  return TOOLS.filter((t) => names.has(t.function.name));
}

const DESTRUCTIVE_TOOLS = new Set([
  'write_file',
  'delete_file',
  'search_replace',
  'execute_shell_command',
  // send_message writes real mail — interactive runs confirm it (dispatch
  // runs with -y auto-approve). Helpers are blocked from it separately.
  'send_message',
]);

function truncate(str, max) {
  const s = String(str || '');
  if (s.length <= max) return s;
  return `${s.slice(0, max)}\n…[truncated ${s.length - max} chars]`;
}

// Hard-bounded command runner (2026-12-26 hub incident): child_process.exec's
// `timeout` option only signals the DIRECT child — a pipeline grandchild that
// ignores the signal (e.g. grep blocked forever reading a stale FIFO) keeps
// the stdio pipes open and the promisified exec never settles, so the
// "timeout" never actually fires. Spawn detached in its own process group and
// SIGKILL the whole group on timeout, so the call ALWAYS settles within the
// bound and returns a clear timed_out result instead of hanging the turn.
function runCmd(file, args, { timeoutMs = 30000, maxBuffer = 5 * 1024 * 1024, cwd } = {}) {
  return new Promise((resolve) => {
    let child;
    try {
      child = spawn(file, args, {
        cwd: cwd ? path.resolve(cwd) : process.cwd(),
        stdio: ['ignore', 'pipe', 'pipe'],
        detached: true,
      });
    } catch (err) {
      resolve({ code: 127, stdout: '', stderr: String(err.message || err), timedOut: false });
      return;
    }
    const killGroup = () => {
      try {
        process.kill(-child.pid, 'SIGKILL');
      } catch (_e) {
        try {
          child.kill('SIGKILL');
        } catch (_e2) {
          /* already gone */
        }
      }
    };
    let stdout = '';
    let stderr = '';
    let capped = false;
    const cap = (chunk, key) => {
      if (capped) return;
      const acc = key === 'out' ? stdout : stderr;
      if (acc.length + chunk.length > maxBuffer) {
        capped = true;
        const room = Math.max(0, maxBuffer - acc.length);
        if (key === 'out') stdout += chunk.slice(0, room);
        else stderr += chunk.slice(0, room);
        // Output cap reached — stop buffering but keep draining: data events
        // keep firing and cap() just discards them, so the child can finish
        // on its own instead of being killed mid-flight. The timeout still
        // bounds a process that never stops producing output.
        return;
      }
      if (key === 'out') stdout += chunk;
      else stderr += chunk;
    };
    child.stdout.on('data', (c) => cap(c, 'out'));
    child.stderr.on('data', (c) => cap(c, 'err'));
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      killGroup();
    }, timeoutMs);
    child.on('error', (err) => {
      clearTimeout(timer);
      resolve({
        code: 127,
        stdout,
        stderr: `${stderr}\n${String(err.message || err)}`.trim(),
        timedOut,
      });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ code: code == null ? (timedOut ? -1 : 1) : code, stdout, stderr, timedOut });
    });
  });
}

// Global per-tool-call timeout (2026-12-26 hub incident): every tool execution
// is bounded even when the tool itself has no internal timeout (MCP calls,
// future tools). On timeout the model gets a clear, actionable error instead
// of a generic failure after a long silence. hire_helper is exempt — helpers
// manage their own lifecycle and can legitimately run for minutes.
function toolTimeoutMs() {
  const n = Number(process.env.BIZAGENT_TOOL_TIMEOUT_MS);
  return Number.isFinite(n) && n >= 1000 ? Math.min(n, 600000) : 120000;
}

function withToolTimeout(name, promise) {
  if (name === 'hire_helper') return promise;
  const ms = toolTimeoutMs();
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => {
      resolve({
        success: false,
        timed_out: true,
        error:
          `tool ${name} timed out after ${ms}ms — do NOT retry the identical call. ` +
          'Narrow the request (smaller path/glob/limit), list files first, or use a different approach.',
      });
    }, ms);
  });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

async function listDirectoryTool(dirPath = '.') {
  const resolved = path.resolve(dirPath || '.');
  const entries = await fs.readdir(resolved, { withFileTypes: true });
  const items = entries
    .filter((e) => e.name !== '.git' && e.name !== 'node_modules')
    .slice(0, 500)
    .map((e) => ({
      name: e.name,
      type: e.isDirectory() ? 'dir' : e.isSymbolicLink() ? 'link' : 'file',
    }));
  return { success: true, path: resolved, count: items.length, entries: items };
}

/**
 * Convert simple globs to find -name / -path patterns.
 * "**\/foo*.js" → find with -name 'foo*.js'
 * "src/**\/*.ts" → path prefix src
 */
async function globFilesTool(pattern, root = '.') {
  const resolvedRoot = path.resolve(root || '.');
  const pat = String(pattern || '').trim();
  if (!pat) throw new Error('pattern required');

  // Prefer rg --files -g if available (listing never opens file contents, so
  // a FIFO in the tree cannot hang it; the find fallback is -type f only).
  const rg = await runCmd(
    'rg',
    ['--files', '-g', pat, resolvedRoot],
    { timeoutMs: 20000 },
  );
  if (!rg.timedOut && rg.code === 0) {
    const files = rg.stdout
      .split('\n')
      .map((l) => l.trim())
      .filter(Boolean)
      .slice(0, MAX_GLOB_RESULTS);
    return {
      success: true,
      root: resolvedRoot,
      pattern: pat,
      count: files.length,
      files,
      truncated: files.length >= MAX_GLOB_RESULTS,
    };
  }
  if (rg.timedOut) throw new Error(`glob_files timed out after 20000ms — narrow the root or pattern`);

  // find heuristic: take last path segment as -name. -type f keeps the walk
  // FIFO-proof (2026-12-26 hub incident: stale FIFOs hung hub-wide searches).
  const namePart = pat.includes('/') ? pat.split('/').pop() : pat;
  const nameGlob = namePart.replace(/\*\*/g, '*') || '*';
  const r = await runCmd(
    'find',
    [
      resolvedRoot,
      '-type',
      'f',
      '!',
      '-path',
      '*/node_modules/*',
      '!',
      '-path',
      '*/.git/*',
      '-name',
      nameGlob,
    ],
    { timeoutMs: 30000 },
  );
  if (r.timedOut) throw new Error(`glob_files timed out after 30000ms — narrow the root or pattern`);
  if (r.code !== 0 && !r.stdout.trim()) {
    throw new Error(`find failed (exit ${r.code}): ${truncate(r.stderr, 300)}`);
  }
  const files = r.stdout
    .split('\n')
    .map((l) => l.trim())
    .filter(Boolean)
    .slice(0, MAX_GLOB_RESULTS);
  return {
    success: true,
    root: resolvedRoot,
    pattern: pat,
    count: files.length,
    files,
    truncated: files.length >= MAX_GLOB_RESULTS,
    via: 'find',
  };
}

async function grepSearchTool({
  pattern,
  path: searchPath = '.',
  glob,
  case_insensitive: ci,
  fixed_string: fixed,
}) {
  const resolved = path.resolve(searchPath || '.');
  const pat = String(pattern || '');
  if (!pat) throw new Error('pattern required');

  // FIFO-proof search (2026-12-26 hub incident): 22 stale dispatch-*.fifo
  // files in logs/ hung every hub-wide grep forever. rg skips non-regular
  // files during directory traversal; the grep fallback must NEVER use -R
  // (dereference-recursive OPENS FIFOs and blocks) — it searches an explicit
  // regular-file list (find -type f) instead. Both paths are hard-timeout
  // bounded so even an unexpected stall returns a timed_out result.
  const rgArgs = ['-n', '--no-heading', '--color', 'never'];
  if (ci) rgArgs.push('-i');
  if (fixed) rgArgs.push('-F');
  if (glob) rgArgs.push('-g', String(glob));
  rgArgs.push('--max-count', '20');
  rgArgs.push(pat, resolved);
  const rg = await runCmd('rg', rgArgs, { timeoutMs: 30000 });
  if (!rg.timedOut && (rg.code === 0 || rg.code === 1)) {
    const lines = rg.stdout
      .split('\n')
      .filter(Boolean)
      .slice(0, MAX_GREP_MATCHES);
    return {
      success: true,
      matches: lines,
      count: lines.length,
      truncated: lines.length >= MAX_GREP_MATCHES,
      engine: 'rg',
    };
  }
  if (rg.timedOut) {
    return {
      success: false,
      timed_out: true,
      error: `grep_search timed out after 30000ms — narrow the path or use a glob filter`,
    };
  }
  // rg missing (127) or failed → fall through to the grep fallback. Log the
  // original rg error first so the fallback never silently masks it.
  if (rg.code !== 127 && rg.stderr.trim()) {
    console.error(
      `[grep_search] rg exit ${rg.code}, falling back to grep: ${rg.stderr.trim().split('\n')[0]}`
    );
  }

  // grep fallback over an explicit regular-file list. `grep -R` is forbidden
  // here: it dereference-recurses INTO fifos/devices and blocks forever.
  const grepScript =
    'find "$2" -type f ! -path "*/node_modules/*" ! -path "*/.git/*" -print0' +
    ' | xargs -0 -r grep -Hn ' +
    (ci ? '-i ' : '') +
    (fixed ? '-F ' : '') +
    '-- "$1"';
  const r = await runCmd('bash', ['-c', grepScript, '_', pat, resolved], { timeoutMs: 30000 });
  if (r.timedOut) {
    return {
      success: false,
      timed_out: true,
      error: `grep_search timed out after 30000ms — narrow the path or use a glob filter`,
    };
  }
  const lines = r.stdout
    .split('\n')
    .filter(Boolean)
    .slice(0, MAX_GREP_MATCHES);
  // grep: 0 = matched, 1 = no match; xargs reports 123 when some invocation
  // failed (e.g. unreadable file) — with output present that's still a match
  // set, with no output it's treated as no-match.
  if (lines.length || r.code === 0 || r.code === 1 || r.code === 123) {
    return {
      success: true,
      matches: lines,
      count: lines.length,
      truncated: lines.length >= MAX_GREP_MATCHES,
      engine: 'grep',
    };
  }
  return {
    success: false,
    error: `grep failed (exit ${r.code}): ${truncate(r.stderr, 300)}`,
  };
}

async function readFileTool(filePath, offset, limit) {
  const resolved = path.resolve(filePath);
  // FIFO/socket/device guard (2026-12-26 hub incident): fs.readFile on a named
  // pipe blocks forever (no writer ever closes it). Refuse non-regular files
  // with an actionable error instead of hanging the turn.
  const st = await fs.stat(resolved).catch((err) => {
    throw new Error(`read_file: cannot stat ${filePath}: ${err.message}`);
  });
  if (!st.isFile()) {
    const kind = st.isFIFO()
      ? 'fifo/named pipe'
      : st.isSocket()
        ? 'socket'
        : st.isDirectory()
          ? 'directory'
          : st.isCharacterDevice()
            ? 'character device'
            : st.isBlockDevice()
              ? 'block device'
              : 'non-regular file';
    return {
      success: false,
      error:
        `refusing to read ${resolved}: it is a ${kind}, not a regular file ` +
        `(reading it would block or misbehave). If it is a stale dispatch/temp artifact, it can be deleted.`,
    };
  }
  const raw = await fs.readFile(resolved, 'utf8');
  const lines = raw.split('\n');
  const totalLines = lines.length;

  let start = 0;
  let end = totalLines;
  if (offset != null && Number(offset) > 0) {
    start = Math.max(0, Math.floor(Number(offset)) - 1);
  }
  if (limit != null && Number(limit) > 0) {
    end = Math.min(totalLines, start + Math.floor(Number(limit)));
  }

  let slice = lines.slice(start, end);
  let content = slice.join('\n');
  let truncated = false;
  if (content.length > MAX_READ_CHARS) {
    content = content.slice(0, MAX_READ_CHARS);
    truncated = true;
  }

  return {
    success: true,
    path: resolved,
    content,
    total_lines: totalLines,
    start_line: start + 1,
    end_line: start + slice.length,
    truncated: truncated || end < totalLines,
  };
}

async function writeFileTool(filePath, content) {
  const resolved = path.resolve(filePath);
  await fs.mkdir(path.dirname(resolved), { recursive: true });
  await fs.writeFile(resolved, content, 'utf8');
  return {
    success: true,
    message: `Wrote ${resolved}`,
    bytes: Buffer.byteLength(String(content), 'utf8'),
  };
}

async function searchReplaceTool(filePath, oldString, newString, replaceAll = false) {
  const resolved = path.resolve(filePath);
  let content = await fs.readFile(resolved, 'utf8');
  if (oldString === '') throw new Error('old_string must not be empty');
  if (!content.includes(oldString)) {
    throw new Error(
      `old_string not found in ${filePath}. Re-read the file and use an exact contiguous snippet.`,
    );
  }

  const parts = content.split(oldString);
  const occurrences = parts.length - 1;
  if (occurrences > 1 && !replaceAll) {
    throw new Error(
      `old_string matched ${occurrences} times in ${filePath}. Use a more unique old_string or set replace_all=true.`,
    );
  }

  const next = replaceAll
    ? content.split(oldString).join(newString)
    : content.replace(oldString, newString);

  await fs.writeFile(resolved, next, 'utf8');
  return {
    success: true,
    message: `Edited ${resolved}`,
    replacements: replaceAll ? occurrences : 1,
  };
}

async function deleteFileTool(filePath) {
  const resolved = path.resolve(filePath);
  await fs.unlink(resolved);
  return { success: true, message: `Deleted ${resolved}` };
}

async function executeShellCommandTool(command, timeout = 60000, cwd) {
  const t = Math.min(Math.max(Number(timeout) || 60000, 1000), 300000);
  // runCmd (not exec): the timeout must kill the WHOLE process group — a
  // pipeline grandchild blocked on a FIFO otherwise keeps the pipes open and
  // the call never settles (2026-12-26 hub incident).
  const r = await runCmd('bash', ['-c', command], { timeoutMs: t, cwd });
  if (r.timedOut) {
    return {
      success: false,
      exit_code: 124,
      timed_out: true,
      error: `command timed out after ${t}ms and was killed — do NOT retry the identical command; narrow it, background long work, or use a different approach.`,
      stdout: truncate(r.stdout.trimEnd(), MAX_SHELL_CHARS),
      stderr: truncate(r.stderr.trimEnd(), MAX_SHELL_CHARS / 2),
      cwd: cwd ? path.resolve(cwd) : process.cwd(),
    };
  }
  if (r.code === 0) {
    return {
      success: true,
      exit_code: 0,
      stdout: truncate(r.stdout.trimEnd(), MAX_SHELL_CHARS),
      stderr: truncate(r.stderr.trimEnd(), MAX_SHELL_CHARS / 2),
      cwd: cwd ? path.resolve(cwd) : process.cwd(),
    };
  }
  // Non-zero exit still returns useful output to the model
  return {
    success: false,
    exit_code: r.code,
    error: `exit code ${r.code}`,
    stdout: truncate(r.stdout.trimEnd(), MAX_SHELL_CHARS),
    stderr: truncate(r.stderr.trimEnd(), MAX_SHELL_CHARS / 2),
    cwd: cwd ? path.resolve(cwd) : process.cwd(),
  };
}

async function fetchUrlTool(url) {
  let res;
  try {
    res = await fetch(url, {
      headers: {
        'User-Agent': 'Mozilla/5.0 (compatible; BizAgentAgent/0.2)',
      },
      signal: AbortSignal.timeout(30000),
    });
  } catch (err) {
    if (err && (err.name === 'TimeoutError' || err.name === 'AbortError')) {
      throw new Error(`fetch_url timed out after 30000ms: ${url}`);
    }
    throw err;
  }
  if (!res.ok) throw new Error(`HTTP ${res.status} for ${url}`);
  const text = await res.text();
  return { success: true, content: text.slice(0, 100000), truncated: text.length > 100000 };
}

function truncateToolResult(result) {
  const json = JSON.stringify(result);
  if (json.length <= 100000) return result;
  return {
    success: result.success,
    error: 'tool result too large; truncated',
    preview: json.slice(0, 80000),
  };
}

async function executeToolCall(toolCall) {
  const args =
    typeof toolCall.function.arguments === 'string'
      ? JSON.parse(toolCall.function.arguments || '{}')
      : toolCall.function.arguments || {};

  const { isHelperProcess } = require('./helpers');
  if (isHelperProcess()) {
    const kind = String(process.env.BIZAGENT_HELPER_KIND || '').trim();
    const allowed = helperToolsForKind(kind).map((t) => t.function.name);
    if (!allowed.includes(toolCall.function.name)) {
      return {
        success: false,
        error: `Helpers cannot use ${toolCall.function.name}. Read-only (plus shell only for test-extract).`,
      };
    }
  }

  let result;
  // Argument validation (2026-12-07, live ternary dispatches): weak models
  // sometimes emit a tool call with a required parameter missing (observed:
  // write_file with no path → raw TypeError "paths[0] must be of type string",
  // which the model cannot interpret). Fail with an actionable, tool-shaped
  // error instead so the model can self-correct.
  const REQUIRED_TOOL_PARAMS = {
    glob_files: ['pattern'],
    grep_search: ['pattern'],
    read_file: ['path'],
    write_file: ['path', 'content'],
    search_replace: ['path', 'old_string', 'new_string'],
    delete_file: ['path'],
    execute_shell_command: ['command'],
    fetch_url: ['url'],
    journal_search: ['query'],
    directory_path: ['kind'],
    hire_helper: ['kind', 'justification', 'prompt', 'done_when'],
    mail_get: ['id'],
    send_message: ['to', 'body'],
  };
  const required = REQUIRED_TOOL_PARAMS[toolCall.function.name];
  if (required) {
    const missing = required.filter(
      (p) =>
        args[p] === undefined ||
        args[p] === null ||
        (typeof args[p] === 'string' && args[p].trim() === ''),
    );
    if (missing.length) {
      return {
        success: false,
        error:
          `${toolCall.function.name} requires parameter(s) ${required.map((p) => `'${p}'`).join(', ')} — ` +
          `missing or empty: ${missing.join(', ')}. ` +
          'Retry the same tool call with valid JSON arguments that include every required parameter.',
        missing_params: missing,
      };
    }
  }
  switch (toolCall.function.name) {
    case 'list_directory':
      result = await listDirectoryTool(args.path);
      break;
    case 'glob_files':
      result = await globFilesTool(args.pattern, args.root);
      break;
    case 'grep_search':
      result = await grepSearchTool(args);
      break;
    case 'read_file':
      result = await readFileTool(args.path, args.offset, args.limit);
      break;
    case 'write_file':
      result = await writeFileTool(args.path, args.content);
      break;
    case 'search_replace':
      result = await searchReplaceTool(
        args.path,
        args.old_string,
        args.new_string,
        !!args.replace_all,
      );
      break;
    case 'delete_file':
      result = await deleteFileTool(args.path);
      break;
    case 'execute_shell_command':
      result = await executeShellCommandTool(args.command, args.timeout, args.cwd);
      break;
    case 'fetch_url':
      result = await fetchUrlTool(args.url);
      break;
    case 'directory_path': {
      const { directoryPath } = require('./directory-path');
      result = await Promise.resolve().then(() => directoryPath(args));
      break;
    }
    case 'inbox_read':
    case 'mail_get':
    case 'send_message': {
      // Messaging tool contract (docs/2026-12-11-messaging-tool-contract.md):
      // these tools ARE the mail path (operator decision 2026-12-27 — they
      // replace the shell-script mail path; no opt-in/opt-out switch).
      // Helpers never get them (activeTools filters them out).
      const mt = require('./mail-tools');
      result =
        toolCall.function.name === 'inbox_read'
          ? await Promise.resolve().then(() => mt.inboxRead(args))
          : toolCall.function.name === 'mail_get'
            ? await Promise.resolve().then(() => mt.mailGet(args))
            : await Promise.resolve().then(() => mt.sendMessage(args));
      break;
    }
    case 'journal_search': {
      const { journalSearchTool } = require('./journal-search');
      result = await journalSearchTool(args);
      break;
    }
    case 'registry_query': {
      const { registryQuery } = require('./registry-tool');
      result = await Promise.resolve().then(() => registryQuery(args));
      break;
    }
    case 'hire_helper': {
      const { hireHelper } = require('./helpers');
      result = await hireHelper(args);
      break;
    }
    default:
      throw new Error(`Unknown tool: ${toolCall.function.name}`);
  }
  return truncateToolResult(result);
}

module.exports = {
  TOOLS,
  MAIL_TOOLS,
  HELPER_TOOLS,
  DESTRUCTIVE_TOOLS,
  executeToolCall,
  helperToolsForKind,
  isMailTool,
  // exported for tests
  searchReplaceTool,
  readFileTool,
  grepSearchTool,
  runCmd,
  withToolTimeout,
  toolTimeoutMs,
};
