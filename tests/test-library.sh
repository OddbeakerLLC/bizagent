#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$ROOT/control-plane/lib/library.js" ] || fail "library.js missing"
grep -q '/api/library' "$ROOT/control-plane/server.js" || fail "server missing /api/library"
grep -q '/api/library/repos' "$ROOT/control-plane/server.js" || fail "server missing /api/library/repos"
grep -q '/api/library/tree' "$ROOT/control-plane/server.js" || fail "server missing /api/library/tree"
grep -q 'libraryBtn' "$ROOT/control-plane/public/index.html" || fail "UI missing Library button"
grep -q 'bizagent-library\|openLibraryTab' "$ROOT/control-plane/public/app.js" || fail "UI missing named Library tab open"
[ -f "$ROOT/control-plane/public/library.html" ] || fail "library.html missing"
[ -f "$ROOT/control-plane/public/library.js" ] || fail "library.js (page) missing"
grep -q 'library-accordion\|libraryAccordion' "$ROOT/control-plane/public/library.html" || fail "library page missing accordion root"
grep -q 'groupLibraryRepos\|library-acc-product\|libraryExpandedProduct' "$ROOT/control-plane/public/library.js" || fail "library page missing product→project nesting"
grep -q 'ensureLibraryTreesLoaded\|applyLibraryFilter' "$ROOT/control-plane/public/library.js" || fail "library page missing filter tree prefetch"
grep -q 'repoTreeMatchesFilter' "$ROOT/control-plane/public/library.js" || fail "library page missing repoTreeMatchesFilter"
grep -q 'libraryListenBtn' "$ROOT/control-plane/public/library.html" || fail "library page missing Listen button"
grep -q '/api/tts/health' "$ROOT/control-plane/public/library.js" || fail "library Listen must probe TTS health/voice (install voice)"
grep -q '/api/tts/synthesize' "$ROOT/control-plane/public/library.js" || fail "library Listen must synthesize via the server TTS proxy (install voice)"
grep -q 'no TTS voice configured' "$ROOT/control-plane/public/library.js" || fail "library Listen must fail loudly when no install voice is configured"
grep -q 'librarySpeechStartOffset' "$ROOT/control-plane/public/library.js" || fail "library Listen must start at the first visible viewport text"
grep -q 'libraryVisibleTextNodes' "$ROOT/control-plane/public/library.js" || fail "library Listen missing visible-text-node locator"
grep -q 'librarySplitLeadIn' "$ROOT/control-plane/public/library.js" || fail "library Listen missing two-sentence lead-in splitter (seamless first unit)"
grep -q 'libraryPreloadChunk' "$ROOT/control-plane/public/library.js" || fail "library Listen missing rolling one-ahead preload (synthesize + WAV fetch)"
grep -q 'buffering' "$ROOT/control-plane/public/library.js" || fail "library Listen missing graceful buffering note when synthesis falls behind playback"
# AI spoken-form normalization (hub dispatch 2026-11-28): symbol-heavy prose
# (decimals, slash pairs, clock times) is rewritten by the hub LLM before
# synthesis; plain prose skips the LLM via the token pre-filter.
grep -q '/api/tts/normalize' "$ROOT/control-plane/public/library.js" || fail "library Listen missing AI normalization call (/api/tts/normalize)"
grep -q 'LIBRARY_NORMALIZE_TOKEN_RE' "$ROOT/control-plane/public/library.js" || fail "library Listen missing spoken-form pre-filter (plain prose must skip the LLM)"
grep -q 'normalization unavailable' "$ROOT/control-plane/public/library.js" || fail "library Listen must warn visibly when AI normalization fails (fallback to raw text)"
if grep -qE "speechSynthesis\.|SpeechSynthesisUtterance|'speechSynthesis' in" "$ROOT/control-plane/public/library.js"; then
  fail "library Listen must not use browser speechSynthesis (built-in voice)"
fi
grep -q 'stopLibrarySpeech' "$ROOT/control-plane/public/library.js" || fail "library page missing stopLibrarySpeech"
grep -q "addEventListener('pagehide', stopLibrarySpeech)" "$ROOT/control-plane/public/library.js" || fail "library page must stop speech on pagehide"
# File-only filter: product/project labels must not keep empty shells visible
if grep -E 'label\.includes\(q\)|product_name.*includes\(q\)' "$ROOT/control-plane/public/library.js" >/dev/null; then
  fail "library filter still matches product/project labels (should be file name/path only)"
fi
grep -q 'library-acc-nested' "$ROOT/control-plane/public/styles.css" || fail "styles missing nested product accordion"
grep -q 'blockquote' "$ROOT/control-plane/public/markdown.js" || fail "markdown.js missing blockquote render"
grep -q 'library-preview-body blockquote' "$ROOT/control-plane/public/styles.css" || fail "styles missing blockquote CSS"
grep -q 'library-diagram\|libraryEntryKind\|render=1\|render:' "$ROOT/control-plane/public/library.js" || fail "library page missing diagram preview path"
grep -qE "docs/|company/|reports/" "$ROOT/control-plane/lib/hub-memory.js" || fail "hub prompt missing library hub-dir convention"
grep -qE "\.puml|ALLOWED_EXT.*puml|puml" "$ROOT/control-plane/lib/library.js" || fail "library.js missing .puml allowlist"
grep -q 'contentTypeForExt' "$ROOT/control-plane/lib/library.js" || fail "library.js missing contentTypeForExt"
grep -q 'listLibraryRepos\|getLibraryRepoTree\|getLibraryBrowseFile' "$ROOT/control-plane/lib/library.js" || fail "library.js missing repo tree browse helpers"
grep -q 'HUB_INCLUDE_DIRS\|includeOnly' "$ROOT/control-plane/lib/library.js" || fail "library.js missing hub include filters"
grep -q 'raw=1\|wantRaw\|raw ===' "$ROOT/control-plane/server.js" || fail "server missing library raw serve"
grep -q 'image/svg+xml\|contentTypeForExt' "$ROOT/control-plane/server.js" || fail "server missing svg content-type path"
# No manifest.json dependency (code must not read/write it; comments may mention removal)
if grep -E 'readManifest|writeManifest|manifestPath' "$ROOT/control-plane/lib/library.js" >/dev/null; then
  fail "library.js still has manifest read/write helpers"
fi
if [ -f "$ROOT/library/manifest.json" ]; then
  fail "library/manifest.json should be removed"
fi
[ -f "$ROOT/docs/diagrams/smoke-library-diagram.puml" ] || fail "smoke diagram not migrated to docs/diagrams/"

node - "$ROOT" <<'NODE' || fail "library unit checks failed"
const fs = require('fs');
const os = require('os');
const path = require('path');
const {
  addLibraryDocument,
  addLibraryDiagram,
  contentTypeForExt,
  getLibraryBrowseFile,
  getLibraryEntry,
  getLibraryRepoTree,
  listLibrary,
  listLibraryRepos,
  resolveLibraryFile,
  resolveUnderRoot,
  ALLOWED_EXT,
  HUB_INCLUDE_DIRS,
} = require(path.join(process.argv[2], 'control-plane/lib/library'));

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'ba-lib-'));

// Path escape under resolveUnderRoot
let threw = false;
try { resolveUnderRoot(hub, '../etc/passwd'); } catch (_e) { threw = true; }
if (!threw) { console.error('escape'); process.exit(1); }

const e = addLibraryDocument(hub, {
  title: 'Test Plan',
  content: '# Test Plan\n\nDo the thing.\n',
  source: 'hub',
  tags: ['plan'],
});
if (!e.id || e.path.indexOf('.md') < 0 || !e.path.startsWith('docs/')) {
  console.error(e);
  process.exit(2);
}

const listed = listLibrary(hub);
if (!listed.entries.some((x) => x.path === e.path || x.id === e.id || x.path.endsWith(path.basename(e.path)))) {
  console.error('list', listed);
  process.exit(3);
}
if (!Array.isArray(listed.include) || !listed.include.includes('docs')) {
  console.error('list include', listed.include);
  process.exit(3);
}

const got = getLibraryEntry(hub, e.path);
if (!got.content.includes('Do the thing')) {
  console.error('get', got);
  process.exit(4);
}

// reject binary-ish ext via filename
threw = false;
try {
  addLibraryDocument(hub, {
    title: 'x',
    filename: 'x.exe',
    content: 'nope',
  });
} catch (err) {
  threw = /only markdown|not allowed|invalid|library allows/i.test(err.message);
}
if (!threw) { console.error('ext'); process.exit(5); }

// allow diagram extensions
for (const ext of ['.puml', '.svg', '.png']) {
  if (!ALLOWED_EXT.has(ext)) {
    console.error('missing allow', ext);
    process.exit(6);
  }
}
if (contentTypeForExt('.svg') !== 'image/svg+xml; charset=utf-8') {
  console.error('ct svg', contentTypeForExt('.svg'));
  process.exit(7);
}
if (contentTypeForExt('.png') !== 'image/png') {
  console.error('ct png', contentTypeForExt('.png'));
  process.exit(8);
}

// Store a pre-rendered SVG diagram under docs/diagrams
const svgBody = '<svg xmlns="http://www.w3.org/2000/svg"><text y="20">ok</text></svg>\n';
const pumlBody = '@startuml\nAlice -> Bob: hi\n@enduml\n';
fs.mkdirSync(path.join(hub, 'docs', 'diagrams'), { recursive: true });
fs.writeFileSync(path.join(hub, 'docs', 'diagrams', 'pair.puml'), pumlBody);
const diag = addLibraryDocument(hub, {
  title: 'Paired diagram',
  filename: 'pair.svg',
  content: svgBody,
  source: 'hub',
  source_path: 'docs/diagrams/pair.puml',
  kind: 'diagram',
  tags: ['diagram'],
  overwrite: true,
});
if (diag.path !== 'docs/diagrams/pair.svg' || diag.kind !== 'diagram') {
  console.error('diag entry', diag);
  process.exit(9);
}
const gotDiag = getLibraryEntry(hub, diag.path);
if (!gotDiag.content.includes('<svg') || gotDiag.binary) {
  console.error('gotDiag', gotDiag);
  process.exit(10);
}
if (!gotDiag.source_content || !gotDiag.source_content.includes('@startuml')) {
  console.error('source_content', gotDiag.source_content);
  process.exit(11);
}

// Try PlantUML auto-render if available (best-effort; skip if missing)
let plantumlOk = false;
try {
  const { findPlantUml } = require(path.join(process.argv[2], 'control-plane/lib/plantuml'));
  plantumlOk = !!findPlantUml();
} catch (_err) {
  plantumlOk = false;
}
if (plantumlOk) {
  const rendered = addLibraryDiagram(hub, {
    title: 'Auto render',
    filename: 'auto-render.puml',
    content: '@startuml\nBob -> Alice: yo\n@enduml\n',
    source: 'hub',
    overwrite: true,
  });
  if (rendered.path !== 'docs/diagrams/auto-render.svg' || rendered.kind !== 'diagram') {
    console.error('auto render entry', rendered);
    process.exit(12);
  }
  if (rendered.source_path !== 'docs/diagrams/auto-render.puml') {
    console.error('auto source_path', rendered);
    process.exit(13);
  }
  const svgPath = path.join(hub, 'docs', 'diagrams', 'auto-render.svg');
  if (!fs.existsSync(svgPath) || !fs.readFileSync(svgPath, 'utf8').includes('<svg')) {
    console.error('auto svg missing');
    process.exit(14);
  }
  const gotAuto = getLibraryEntry(hub, rendered.path);
  if (gotAuto.kind !== 'diagram' || !gotAuto.content.includes('<svg')) {
    console.error('gotAuto', gotAuto);
    process.exit(15);
  }
} else {
  console.log('(skip auto-render: PlantUML not installed)');
}

// Repo accordion browse: hub + project repo tree
const zebraRoot = path.join(hub, 'zebra-repo');
const alphaRoot = path.join(hub, 'alpha-repo');
const demoRoot = path.join(hub, 'demo-repo');
const registry = {
  products: [
    {
      slug: 'zebra',
      name: 'Zebra Product',
      projects: [
        {
          name: 'zebra-repo',
          path: zebraRoot,
          remote: 'ssh://example/zebra-repo.git',
        },
      ],
    },
    {
      slug: 'demo',
      name: 'Demo Product',
      projects: [
        {
          name: 'demo-repo',
          path: demoRoot,
          remote: 'ssh://example/demo-repo.git',
        },
        {
          name: 'alpha-repo',
          path: alphaRoot,
          remote: 'ssh://example/alpha-repo.git',
        },
      ],
    },
  ],
};
fs.mkdirSync(path.join(demoRoot, 'docs', 'diagrams'), { recursive: true });
fs.mkdirSync(zebraRoot, { recursive: true });
fs.mkdirSync(alphaRoot, { recursive: true });
fs.writeFileSync(path.join(demoRoot, 'README.md'), '# Demo\n\nHello repo.\n');
fs.writeFileSync(path.join(demoRoot, 'docs', 'plan.md'), '# Plan\n\nNested.\n');
fs.writeFileSync(
  path.join(demoRoot, 'docs', 'diagrams', 'flow.puml'),
  '@startuml\nA -> B\n@enduml\n',
);
fs.writeFileSync(path.join(demoRoot, 'secret.env'), 'NOPE=1\n');
fs.mkdirSync(path.join(demoRoot, 'node_modules', 'x'), { recursive: true });
fs.writeFileSync(path.join(demoRoot, 'node_modules', 'x', 'readme.md'), 'skip\n');
fs.writeFileSync(path.join(zebraRoot, 'README.md'), '# Zebra\n');
fs.writeFileSync(path.join(alphaRoot, 'README.md'), '# Alpha\n');

// Hub curated content for include filter checks
fs.mkdirSync(path.join(hub, 'company'), { recursive: true });
fs.writeFileSync(path.join(hub, 'company', 'mission.md'), '# Mission\n\nShip it.\n');
fs.writeFileSync(path.join(hub, 'NIGHTLY.md'), '# should not appear\n');
fs.writeFileSync(path.join(hub, 'registry.json'), '{}\n');
fs.mkdirSync(path.join(hub, 'agents', 'x'), { recursive: true });
fs.writeFileSync(path.join(hub, 'agents', 'x', 'agent.md'), '# no\n');
fs.mkdirSync(path.join(hub, 'library'), { recursive: true });
fs.writeFileSync(path.join(hub, 'library', 'legacy.md'), '# legacy only\n');

const { repos } = listLibraryRepos(hub, registry);
if (!repos.some((r) => r.id === 'hub' && r.kind === 'hub')) {
  console.error('missing hub', repos);
  process.exit(16);
}
if (repos.some((r) => r.id === 'hub-library')) {
  console.error('legacy hub-library still listed', repos);
  process.exit(16);
}
if (!repos.some((r) => r.id === 'repo:demo:demo-repo' && r.available)) {
  console.error('missing demo repo', repos);
  process.exit(17);
}
// Hub first, then product_name → project name (case-insensitive)
if (repos[0].id !== 'hub') {
  console.error('hub not first', repos.map((r) => r.id));
  process.exit(23);
}
const projectIds = repos.filter((r) => r.kind === 'project').map((r) => r.id);
const expectedOrder = ['repo:demo:alpha-repo', 'repo:demo:demo-repo', 'repo:zebra:zebra-repo'];
if (JSON.stringify(projectIds) !== JSON.stringify(expectedOrder)) {
  console.error('repo sort order', projectIds, 'expected', expectedOrder);
  process.exit(24);
}
// Product grouping metadata on every project entry (client nests Product → Project)
for (const r of repos.filter((x) => x.kind === 'project')) {
  if (!r.product || !r.product_name) {
    console.error('missing product metadata', r);
    process.exit(29);
  }
}
const demoAlpha = repos.find((r) => r.id === 'repo:demo:alpha-repo');
const demoDemo = repos.find((r) => r.id === 'repo:demo:demo-repo');
const zebra = repos.find((r) => r.id === 'repo:zebra:zebra-repo');
if (!demoAlpha || demoAlpha.product !== 'demo' || demoAlpha.product_name !== 'Demo Product') {
  console.error('demo alpha product meta', demoAlpha);
  process.exit(30);
}
if (!demoDemo || demoDemo.product !== 'demo' || demoDemo.product_name !== 'Demo Product') {
  console.error('demo demo product meta', demoDemo);
  process.exit(31);
}
if (!zebra || zebra.product !== 'zebra' || zebra.product_name !== 'Zebra Product') {
  console.error('zebra product meta', zebra);
  process.exit(32);
}
// Single-project products still carry product fields (consistent nest UX)
if (zebra.product !== 'zebra') {
  console.error('single-project product slug', zebra);
  process.exit(33);
}
// Empty / missing project path skipped; empty projects array yields no entries
const emptyReg = {
  products: [
    { slug: 'empty', name: 'Empty Product', projects: [] },
    { slug: 'badpath', name: 'Bad Path', projects: [{ name: 'gone', path: '' }] },
  ],
};
const emptyRepos = listLibraryRepos(hub, emptyReg).repos.filter((r) => r.kind === 'project');
if (emptyRepos.length !== 0) {
  console.error('empty/missing path should yield no project repos', emptyRepos);
  process.exit(34);
}

const tree = getLibraryRepoTree(hub, registry, 'repo:demo:demo-repo');
const flat = [];
(function walk(nodes) {
  for (const n of nodes || []) {
    if (n.type === 'file') flat.push(n.path);
    else walk(n.children);
  }
})(tree.tree);
if (!flat.includes('README.md') || !flat.includes('docs/plan.md') || !flat.includes('docs/diagrams/flow.puml')) {
  console.error('tree missing viewable files', flat);
  process.exit(18);
}
if (flat.some((p) => p.includes('node_modules') || p.endsWith('.env') || p.includes('secret'))) {
  console.error('tree leaked noise', flat);
  process.exit(19);
}

const nested = getLibraryBrowseFile(hub, registry, 'repo:demo:demo-repo', 'docs/plan.md');
if (!nested.content.includes('Nested') || nested.path !== 'docs/plan.md') {
  console.error('browse nested', nested);
  process.exit(20);
}

// Path escape must fail
threw = false;
try {
  resolveUnderRoot(demoRoot, '../etc/passwd');
} catch (_e) {
  threw = true;
}
if (!threw) {
  console.error('browse escape');
  process.exit(21);
}

const hubTree = getLibraryRepoTree(hub, registry, 'hub');
const hubFlat = [];
(function walk(nodes) {
  for (const n of nodes || []) {
    if (n.type === 'file') hubFlat.push(n.path);
    else walk(n.children);
  }
})(hubTree.tree);
if (!hubFlat.some((p) => p.startsWith('docs/')) || !hubFlat.includes('company/mission.md')) {
  console.error('hub tree missing include dirs', hubFlat);
  process.exit(22);
}
// Excluded paths must not appear
const banned = ['NIGHTLY.md', 'registry.json', 'agents/', 'library/', 'control-plane/'];
if (hubFlat.some((p) => banned.some((b) => p === b || p.startsWith(b)))) {
  console.error('hub tree leaked excluded paths', hubFlat);
  process.exit(23);
}
// Top-level tree nodes should only be include dirs
const topNames = (hubTree.tree || []).map((n) => n.name).sort();
for (const name of topNames) {
  if (!HUB_INCLUDE_DIRS.includes(name)) {
    console.error('hub tree top-level not in include list', topNames);
    process.exit(24);
  }
}

// Legacy hub-library repo id still works
const legacyTree = getLibraryRepoTree(hub, registry, 'hub-library');
if (!legacyTree.repo || legacyTree.repo.id !== 'hub') {
  console.error('hub-library alias', legacyTree.repo);
  process.exit(25);
}

// Legacy basename resolve for migrated smoke-style files
fs.writeFileSync(path.join(hub, 'docs', 'diagrams', 'smoke-library-diagram.puml'), '@startuml\nX\n@enduml\n');
const legacy = getLibraryEntry(hub, 'smoke-library-diagram.puml');
if (!legacy.path.includes('smoke-library-diagram.puml')) {
  console.error('legacy basename', legacy);
  process.exit(26);
}

// Hub browse must reject excluded paths
threw = false;
try {
  getLibraryBrowseFile(hub, registry, 'hub', 'NIGHTLY.md');
} catch (_e) {
  threw = true;
}
if (!threw) {
  console.error('hub browse should reject NIGHTLY.md');
  process.exit(27);
}

// No manifest.json created by ensure/add
if (fs.existsSync(path.join(hub, 'library', 'manifest.json'))) {
  console.error('manifest.json was created');
  process.exit(28);
}

// Client filter helpers: file name/path only; hide empty dirs/products
{
  const pageJs = fs.readFileSync(path.join(process.argv[2], 'control-plane/public/library.js'), 'utf8');
  // Evaluate pure filter helpers in isolation (no DOM).
  const start = pageJs.indexOf('function nodeMatchesFilter');
  const end = pageJs.indexOf('function renderTreeNodes');
  if (start < 0 || end < 0 || end <= start) {
    console.error('could not locate filter helpers in library.js');
    process.exit(29);
  }
  const fns = {};
  // eslint-disable-next-line no-new-func
  new Function('exports', pageJs.slice(start, end)
    + '\nexports.nodeMatchesFilter = nodeMatchesFilter;'
    + '\nexports.filterTree = filterTree;')(fns);
  const tree = [
    {
      type: 'dir', name: 'docs', path: 'docs',
      children: [
        { type: 'file', name: 'alpha-plan.md', path: 'docs/alpha-plan.md' },
        { type: 'file', name: 'readme.md', path: 'docs/readme.md' },
        {
          type: 'dir', name: 'empty-ish', path: 'docs/empty-ish',
          children: [
            { type: 'file', name: 'other.txt', path: 'docs/empty-ish/other.txt' },
          ],
        },
      ],
    },
    {
      type: 'dir', name: 'noise', path: 'noise',
      children: [{ type: 'file', name: 'zzz.md', path: 'noise/zzz.md' }],
    },
  ];
  const filtered = fns.filterTree(tree, 'alpha');
  if (filtered.length !== 1 || filtered[0].name !== 'docs') {
    console.error('filterTree should keep only matching branch', filtered);
    process.exit(30);
  }
  const kids = filtered[0].children || [];
  if (kids.length !== 1 || kids[0].name !== 'alpha-plan.md') {
    console.error('filterTree should drop non-matching files and empty dirs', kids);
    process.exit(31);
  }
  if (fns.filterTree(tree, 'no-such-file').length !== 0) {
    console.error('filterTree should yield empty for no matches');
    process.exit(32);
  }
  // Product label text is NOT a file match (UI uses filterTree only)
  if (fns.nodeMatchesFilter({ type: 'file', name: 'x.md', path: 'x.md' }, 'Demo Product')) {
    console.error('unexpected file match on product label query');
    process.exit(33);
  }
}

// Client markdown: multi-paragraph blockquotes → <blockquote>
{
  const mdJs = fs.readFileSync(path.join(process.argv[2], 'control-plane/public/markdown.js'), 'utf8');
  if (!mdJs.includes('function renderMarkdown')) {
    console.error('could not locate renderMarkdown in markdown.js');
    process.exit(34);
  }
  const md = {};
  // eslint-disable-next-line no-new-func
  new Function('exports', mdJs + '\nexports.renderMarkdown = renderMarkdown;')(md);
  const sample = [
    '> You want extra cash flow — not a second job and not a crash course in trading.',
    '>',
    '> Synthetic Mining runs small spot cycles on your exchange, 24/7. You set it up once with recommended settings, leave it alone, and check in occasionally.',
    '',
    'After quote.',
  ].join('\n');
  const html = md.renderMarkdown(sample);
  if (!/<blockquote>/.test(html) || !/<\/blockquote>/.test(html)) {
    console.error('blockquote tags missing', html);
    process.exit(35);
  }
  if (!html.includes('extra cash flow') || !html.includes('Synthetic Mining')) {
    console.error('blockquote body lost', html);
    process.exit(36);
  }
  // Blank `>` should yield two paragraphs inside one blockquote
  const bq = html.match(/<blockquote>[\s\S]*?<\/blockquote>/)[0];
  const pCount = (bq.match(/<p>/g) || []).length;
  if (pCount < 2) {
    console.error('expected multi-paragraph blockquote', bq);
    process.exit(37);
  }
  if (/^>/.test(bq.replace(/<[^>]+>/g, '')) || bq.includes('&gt; You want')) {
    console.error('raw > leaked into blockquote html', bq);
    process.exit(38);
  }
  if (!html.includes('After quote')) {
    console.error('text after blockquote lost', html);
    process.exit(39);
  }
  // Nested lists in library markdown (same shared renderer)
  const nested = md.renderMarkdown('- parent\n  - child\n- sibling');
  if (!/<ul><li>parent<ul><li>child<\/li><\/ul><\/li><li>sibling<\/li><\/ul>/.test(nested)) {
    console.error('library nested ul broken', nested);
    process.exit(40);
  }
  const mixed = md.renderMarkdown('1. a\n   - b\n2. c');
  if (!mixed.includes('<ol><li>a<ul><li>b</li></ul></li><li value="2">c</li></ol>')) {
    console.error('library ol>ul nest broken', mixed);
    process.exit(41);
  }
  const mixedKids = md.renderMarkdown('- a\n  - b\n  1. c');
  if (!mixedKids.includes('<ul><li>a<ul><li>b</li></ul><ol><li>c</li></ol></li></ul>')) {
    console.error('library mixed nested kids broken', mixedKids);
    process.exit(42);
  }
  const looseOl = md.renderMarkdown('1. one\n\n2. two\n\n3. three');
  if (looseOl !== '<ol><li>one</li><li value="2">two</li><li value="3">three</li></ol>') {
    console.error('library loose ol restarted at 1', looseOl);
    process.exit(45);
  }
}

// Listen (TTS): markdown→speech cleanup + chunking (pure helpers, no DOM)
{
  const pageJs = fs.readFileSync(path.join(process.argv[2], 'control-plane/public/library.js'), 'utf8');
  const start = pageJs.indexOf('function libraryMarkdownToSpeechText');
  const end = pageJs.indexOf('function libraryListenBtn');
  if (start < 0 || end < 0 || end <= start) {
    console.error('could not locate TTS helpers in library.js');
    process.exit(46);
  }
  const tts = {};
  // eslint-disable-next-line no-new-func
  new Function('exports', pageJs.slice(start, end)
    + '\nexports.clean = libraryMarkdownToSpeechText;'
    + '\nexports.chunk = libraryChunkSpeechText;'
    + '\nexports.looseFind = libraryLooseFind;')(tts);
  const sample = [
    '# Big Title',
    '',
    'Some **bold** and _soft_ text with [a link](https://example.com/x) inside.',
    '',
    '```js',
    'const hidden = true;',
    '```',
    '',
    '- item one',
    '- item two',
    '',
    '> A quote line.',
    '',
    'Ends here. Second sentence follows! Third one?',
  ].join('\n');
  const clean = tts.clean(sample);
  if (/(^|\n)#|\*\*|__|~~|`|\[|\]\(|https?:\/\/|<https:|^\s*[-*+]\s|^\s*\d+\.\s/m.test(clean)) {
    console.error('markdown noise survived speech cleanup', clean);
    process.exit(47);
  }
  for (const word of ['Big Title', 'bold', 'soft', 'a link', 'item one', 'item two', 'A quote line.', 'Ends here']) {
    if (!clean.includes(word)) {
      console.error('speech cleanup lost content', word, clean);
      process.exit(48);
    }
  }
  if (clean.includes('const hidden')) {
    console.error('fenced code block should be dropped from speech', clean);
    process.exit(49);
  }
  // Chunking: long text splits into sentence-sized pieces; short text stays whole.
  const longText = Array.from({ length: 12 }, (_v, i) => `Sentence number ${i} says something reasonably long for a test document.`).join(' ');
  const chunks = tts.chunk(longText);
  if (chunks.length < 2) {
    console.error('long text should chunk into multiple utterances', chunks.length);
    process.exit(50);
  }
  for (const c of chunks) {
    if (!c.trim() || c.length > 441) {
      console.error('chunk too large or empty', c.length);
      process.exit(51);
    }
  }
  const joined = chunks.join(' ').replace(/\s+/g, ' ').trim();
  if (joined !== longText.replace(/\s+/g, ' ').trim()) {
    console.error('chunking lost or duplicated words');
    process.exit(52);
  }
  const short = tts.chunk('One short paragraph.');
  if (short.length !== 1 || short[0] !== 'One short paragraph.') {
    console.error('short text should be a single chunk', short);
    process.exit(53);
  }
  // Start-at-scroll: whitespace-insensitive locator maps visible DOM text onto
  // the cleaned speech text (speech text collapses whitespace; DOM does not).
  const hay = 'Intro paragraph stands first.\n\nSecond  paragraph  with   wide   spacing.';
  const atSecond = tts.looseFind(hay, 'Second paragraph with wide spacing.');
  if (atSecond < 0 || hay.slice(atSecond, atSecond + 6) !== 'Second') {
    console.error('looseFind missed whitespace-collapsed match', atSecond);
    process.exit(54);
  }
  if (tts.looseFind(hay, 'totally absent snippet words') !== -1) {
    console.error('looseFind matched absent text');
    process.exit(55);
  }
  // Punctuation/regex metacharacters in the snippet must be matched literally.
  const tricky = 'Call f(a,b) now. Then g(x) later.';
  const atCall = tts.looseFind(tricky, 'f(a,b) now');
  if (atCall < 0 || tricky.slice(atCall, atCall + 1) !== 'f') {
    console.error('looseFind failed on regex metacharacters', atCall);
    process.exit(56);
  }
}

// Listen (TTS) seamless streaming playback: the first two sentences are
// synthesized as ONE clip and played as a seamless lead-in unit; after that
// the next chunk is fully preloaded (synthesized AND its WAV fetched) while
// the current one plays, so playback continues with zero load wait; a slow
// preload shows a brief buffering note and falls back to load-then-play
// (no stutter, no skipped chunks). Drives speakLibraryDocument with stubs.
(async () => {

// Listen (TTS) seamless streaming playback: the first two sentences are
// synthesized as ONE clip and played as a seamless lead-in unit; after that
// the next chunk is fully preloaded (synthesized AND its WAV fetched) while
// the current one plays, so playback continues with zero load wait; a slow
// preload shows a brief buffering note and falls back to load-then-play
// (no stutter, no skipped chunks). Drives speakLibraryDocument with stubs.
{
  const pageJs = fs.readFileSync(path.join(process.argv[2], 'control-plane/public/library.js'), 'utf8');
  const sliceStart = pageJs.indexOf('let librarySpeechText');
  const sliceEnd = pageJs.indexOf('async function api(');
  if (sliceStart < 0 || sliceEnd < 0 || sliceEnd <= sliceStart) {
    console.error('could not locate Listen playback code in library.js');
    process.exit(57);
  }
  const slice = pageJs.slice(sliceStart, sliceEnd);
  const delay = (ms) => new Promise((r) => setTimeout(r, ms));
  const synthTexts = []; // text of each /api/tts/synthesize request (run 1)

  const docText = Array.from({ length: 3 }, (_v, i) => `Paragraph ${i + 1} rambles on with plenty of ordinary words. It keeps going so the chunker must split it into more than one sentence-sized piece for reliable playback. A final sentence closes the paragraph.`).join('\n\n');

  // --- Run 1: fast preload — next clip fully loaded during current playback --
  {
    const events = [];
    let synthCount = 0;
    const statusCalls = [];
    const btn = { hidden: false, disabled: false, textContent: '', title: '' };
    const stubApi = async (p, opts) => {
      if (p === '/api/tts/health') return { available: true, voice: 'af_heart' };
      if (p === '/api/tts/synthesize') {
        const k = synthCount;
        synthCount += 1;
        synthTexts.push(JSON.parse((opts && opts.body) || '{}').text);
        events.push(`syn:start:${k}`);
        await delay(5);
        events.push(`syn:done:${k}`);
        return { audio_url: `https://hub.test/api/tts/audio/${k}.wav` };
      }
      throw new Error(`unexpected api ${p}`);
    };
    const stubFetch = async (url) => {
      const k = Number((url.match(/(\d+)\.wav$/) || [])[1]);
      events.push(`fetch:${k}`);
      await delay(5);
      return { ok: true, blob: async () => ({ size: 1000 }) };
    };
    let audioSeq = 0; // Audio gets the blob URL, not the wav URL — count creations
    function StubAudio(_url) {
      this.k = audioSeq;
      audioSeq += 1;
    }
    StubAudio.prototype.play = function () {
      const a = this;
      events.push(`play:${a.k}`);
      return delay(60).then(() => {
        events.push(`end:${a.k}`);
        if (a.onended) a.onended();
      });
    };
    const stubDocument = { getElementById: (id) => (id === 'libraryListenBtn' ? btn : null) };
    const mod = {};
    // eslint-disable-next-line no-new-func
    new Function('exports', 'api', 'fetch', 'Audio', 'URL', 'document', 'setLibraryStatus', slice
      + '\nexports.setText = (t) => { librarySpeechText = t; };'
      + '\nexports.chunkCount = (t) => libraryChunkSpeechText(libraryMarkdownToSpeechText(t)).length;'
      + '\nexports.splitLead = (t) => librarySplitLeadIn(libraryMarkdownToSpeechText(t));'
      + '\nexports.chunkRaw = (t) => libraryChunkSpeechText(t).length;'
      + '\nexports.speak = speakLibraryDocument;'
      + '\nexports.isActive = () => librarySpeechActive;')(mod, stubApi, stubFetch, StubAudio, { createObjectURL: () => 'blob:fake', revokeObjectURL: () => {} }, stubDocument, (msg) => { statusCalls.push(msg); });
    mod.setText(docText);
    // Operator spec (hub work order 2026-11-25): the first TWO sentences are
    // synthesized as ONE clip (seamless lead-in unit), then the rest rolls
    // one-ahead. Unit count = 1 lead-in + chunked remainder.
    const split = mod.splitLead(docText);
    const expected = 1 + mod.chunkRaw(split.rest);
    if (expected < 3) {
      console.error('test doc should play >= 3 units (lead-in + chunks)', expected);
      process.exit(58);
    }
    if (split.lead.indexOf('Paragraph 1') !== 0 || split.lead.indexOf('reliable playback.') < 0) {
      console.error('lead-in must cover the first two sentences as one unit', split.lead);
      process.exit(67);
    }
    await mod.speak();
    // First synthesis request must be exactly the two-sentence lead-in text,
    // and the total request count must equal the unit count (one clip each).
    if (synthTexts[0] !== split.lead) {
      console.error('first synthesis must be the two-sentence lead-in as one request', synthTexts[0]);
      process.exit(68);
    }
    if (synthTexts.length !== expected) {
      console.error('unexpected synthesis request count', synthTexts.length, expected);
      process.exit(69);
    }
    // Fast preloads: the buffering note must NOT appear when synthesis keeps up.
    if (statusCalls.some((m) => /buffering/i.test(String(m)))) {
      console.error('buffering note shown although synthesis kept up', statusCalls.join('|'));
      process.exit(70);
    }
    const idx = (name) => events.indexOf(name);
    // Prefetch overlapped playback: chunk 1 synthesized AND fetched before chunk 0 ended.
    if (idx('syn:start:1') < 0 || idx('syn:start:1') > idx('end:0')) {
      console.error('chunk 1 synthesize must start during chunk 0 playback', events.join(','));
      process.exit(59);
    }
    if (idx('fetch:1') < 0 || idx('fetch:1') > idx('end:0')) {
      console.error('chunk 1 WAV must be fetched before chunk 0 ends (zero load wait)', events.join(','));
      process.exit(60);
    }
    // Every chunk played, in order, and the reader stopped cleanly.
    for (let k = 0; k < expected; k += 1) {
      if (idx(`play:${k}`) < 0) {
        console.error('chunk not played', k, events.join(','));
        process.exit(61);
      }
    }
    const plays = events.filter((e) => e.startsWith('play:')).map((e) => Number(e.slice(5)));
    for (let k = 1; k < plays.length; k += 1) {
      if (plays[k] <= plays[k - 1]) {
        console.error('chunks played out of order', plays.join(','));
        process.exit(62);
      }
    }
    if (mod.isActive()) {
      console.error('Listen should be inactive after the document finishes');
      process.exit(63);
    }
  }

  // --- Run 2: slow preload — fallback waits for the clip (no skip, no hang) --
  {
    const events = [];
    let synthCount = 0;
    const statusCalls = [];
    const btn = { hidden: false, disabled: false, textContent: '', title: '' };
    const stubApi = async (p, opts) => {
      if (p === '/api/tts/health') return { available: true, voice: 'af_heart' };
      if (p === '/api/tts/synthesize') {
        const k = synthCount;
        synthCount += 1;
        events.push(`syn:start:${k}`);
        await delay(k === 1 ? 150 : 5); // chunk 1 synth slower than chunk 0 playback
        events.push(`syn:done:${k}`);
        return { audio_url: `https://hub.test/api/tts/audio/${k}.wav` };
      }
      throw new Error(`unexpected api ${p}`);
    };
    const stubFetch = async (url) => {
      const k = Number((url.match(/(\d+)\.wav$/) || [])[1]);
      events.push(`fetch:${k}`);
      await delay(5);
      return { ok: true, blob: async () => ({ size: 1000 }) };
    };
    let audioSeq = 0; // Audio gets the blob URL, not the wav URL — count creations
    function StubAudio(_url) {
      this.k = audioSeq;
      audioSeq += 1;
    }
    StubAudio.prototype.play = function () {
      const a = this;
      events.push(`play:${a.k}`);
      return delay(60).then(() => {
        events.push(`end:${a.k}`);
        if (a.onended) a.onended();
      });
    };
    const stubDocument = { getElementById: (id) => (id === 'libraryListenBtn' ? btn : null) };
    const mod = {};
    // eslint-disable-next-line no-new-func
    new Function('exports', 'api', 'fetch', 'Audio', 'URL', 'document', 'setLibraryStatus', slice
      + '\nexports.setText = (t) => { librarySpeechText = t; };'
      + '\nexports.chunkCount = (t) => libraryChunkSpeechText(libraryMarkdownToSpeechText(t)).length;'
      + '\nexports.splitLead = (t) => librarySplitLeadIn(libraryMarkdownToSpeechText(t));'
      + '\nexports.chunkRaw = (t) => libraryChunkSpeechText(t).length;'
      + '\nexports.speak = speakLibraryDocument;'
      + '\nexports.isActive = () => librarySpeechActive;')(mod, stubApi, stubFetch, StubAudio, { createObjectURL: () => 'blob:fake', revokeObjectURL: () => {} }, stubDocument, (msg) => { statusCalls.push(msg); });
    mod.setText(docText);
    const split = mod.splitLead(docText);
    const expected = 1 + mod.chunkRaw(split.rest);
    await mod.speak();
    // Fallback: chunk 1 played only after its slow preload finished (old
    // load-then-play behavior), and the remaining chunks still played.
    const idx = (name) => events.indexOf(name);
    if (idx('play:1') < 0 || idx('play:1') < idx('syn:done:1')) {
      console.error('slow preload must delay chunk 1 start (fallback), not skip it', events.join(','));
      process.exit(64);
    }
    for (let k = 0; k < expected; k += 1) {
      if (idx(`play:${k}`) < 0) {
        console.error('slow-preload run skipped a chunk', k, events.join(','));
        process.exit(65);
      }
    }
    if (mod.isActive()) {
      console.error('Listen should be inactive after the slow-preload run finishes');
      process.exit(66);
    }
    // Synthesis fell behind playback: the buffering note must have been shown
    // and then cleared when playback resumed (graceful pause, no skipped text).
    const noteIdx = statusCalls.findIndex((m) => /buffering/i.test(String(m)));
    if (noteIdx < 0 || !statusCalls.some((m, i) => i > noteIdx && m === '')) {
      console.error('slow preload must show then clear the buffering note', JSON.stringify(statusCalls));
      process.exit(71);
    }
  }
}
})().then(() => {
  fs.rmSync(hub, { recursive: true, force: true });
  console.log('ok');
}).catch((err) => { console.error(err); process.exit(67); });
NODE

# Listen AI spoken-form normalization (hub dispatch 2026-11-28): chunks with
# digits or symbol-prone tokens (decimals, slash pairs, clock times) are
# rewritten via /api/tts/normalize before synthesis; plain prose without any
# digit/symbol token skips the LLM entirely; a normalization failure falls
# back to the raw text with a visible warning and playback continues.
node - "$ROOT" <<'NODE' || fail "library Listen AI normalization checks failed"
const fs = require('fs');
const path = require('path');
const pageJs = fs.readFileSync(path.join(process.argv[2], 'control-plane/public/library.js'), 'utf8');
const slice = pageJs.slice(pageJs.indexOf('let librarySpeechText'), pageJs.indexOf('async function api('));
if (!slice.includes('libraryNormalizeUnit')) {
  console.error('could not locate normalization code in library.js');
  process.exit(80);
}
const delay = (ms) => new Promise((r) => setTimeout(r, ms));
const DOC = 'A 7-billion-parameter model that needs 28 GB at full precision fits in 1.75 GB as ternary. The meeting is at 11:30 pm today. Use and/or input/output forms. Please review the schedule beforehand. The clip runs 2:30 in elapsed time.';
const PLAIN = 'Please review the schedule beforehand.';
async function run(normalizeOk) {
  const synthTexts = [];
  const statusCalls = [];
  const normalizeCalls = [];
  const btn = { hidden: false, disabled: false, textContent: '', title: '' };
  const stubApi = async (p, opts) => {
    if (p === '/api/tts/health') return { available: true, voice: 'af_heart' };
    if (p === '/api/tts/synthesize') {
      synthTexts.push(JSON.parse((opts && opts.body) || '{}').text);
      await delay(5);
      return { audio_url: `https://hub.test/api/tts/audio/${synthTexts.length}.wav` };
    }
    if (p === '/api/tts/normalize') {
      const t = JSON.parse((opts && opts.body) || '{}').text;
      normalizeCalls.push(t);
      if (!normalizeOk) throw new Error('LLM down');
      return {
        normalized: t.replace(/11:30 pm/, 'eleven thirty P M')
          .replace(/1\.75 GB/g, 'one point seven five gigabytes')
          .replace(/and\/or/g, 'and or'),
        provider: 'venice',
        model: 'm',
      };
    }
    throw new Error(`unexpected api ${p}`);
  };
  const stubFetch = async () => { await delay(5); return { ok: true, blob: async () => ({ size: 10 }) }; };
  let k = 0;
  function StubAudio() { this.k = k; k += 1; }
  StubAudio.prototype.play = function () {
    const a = this;
    return delay(20).then(() => { if (a.onended) a.onended(); });
  };
  const stubDocument = { getElementById: (id) => (id === 'libraryListenBtn' ? btn : null) };
  const mod = {};
  // eslint-disable-next-line no-new-func
  new Function('exports', 'api', 'fetch', 'Audio', 'URL', 'document', 'setLibraryStatus', slice
    + '\nexports.setText = (t) => { librarySpeechText = t; };'
    + '\nexports.speak = speakLibraryDocument;')(mod, stubApi, stubFetch, StubAudio,
      { createObjectURL: () => 'blob:fake', revokeObjectURL: () => {} }, stubDocument,
      (msg) => statusCalls.push(msg));
  mod.setText(DOC);
  await mod.speak();
  return { synthTexts, statusCalls, normalizeCalls };
}
(async () => {
  // Normalized run: the synthesized text carries the rewrites, not the raw tokens.
  const ok = await run(true);
  if (!ok.synthTexts.some((t) => /eleven thirty P M/.test(t))) {
    console.error('normalized time text never synthesized', JSON.stringify(ok.synthTexts));
    process.exit(81);
  }
  if (!ok.synthTexts.some((t) => /one point seven five gigabytes/.test(t))) {
    console.error('decimal chunk never normalized before synthesis', JSON.stringify(ok.synthTexts));
    process.exit(86);
  }
  if (!ok.synthTexts.some((t) => /\band or\b/.test(t))) {
    console.error('slash-pair chunk never normalized before synthesis', JSON.stringify(ok.synthTexts));
    process.exit(87);
  }
  if (ok.synthTexts.some((t) => /11:30 pm|1\.75 GB|and\/or/.test(t))) {
    console.error('raw numeric/symbol token still synthesized', JSON.stringify(ok.synthTexts));
    process.exit(82);
  }
  // Decimal and slash chunks must reach the LLM.
  if (!ok.normalizeCalls.some((t) => /1\.75 GB/.test(t)) || !ok.normalizeCalls.some((t) => /and\/or/.test(t))) {
    console.error('decimal/slash chunks never sent to normalization', JSON.stringify(ok.normalizeCalls));
    process.exit(88);
  }
  // Pre-filter level: plain prose without digits/symbol tokens skips the LLM;
  // everything the operator listed passes through.
  const reMatch = slice.match(/const LIBRARY_NORMALIZE_TOKEN_RE = (\/[^;\n]+\/);/);
  if (!reMatch) {
    console.error('could not locate LIBRARY_NORMALIZE_TOKEN_RE in library.js');
    process.exit(91);
  }
  // eslint-disable-next-line no-new-func
  const filterRe = new Function(`return ${reMatch[1]};`)();
  const mustNormalize = ['1.75 GB', '28 GB', '7-billion-parameter', 'and/or', 'input/output', 'control-plane/lib', '11:30 pm', '2:30'];
  const mustSkip = [
    'Please review the schedule beforehand.',
    'The agenda was sent yesterday and everyone approved it without further comment.',
  ];
  for (const s of mustNormalize) {
    if (!filterRe.test(s)) {
      console.error(`pre-filter must pass symbol/numeric text through: ${s}`);
      process.exit(92);
    }
  }
  for (const s of mustSkip) {
    if (filterRe.test(s)) {
      console.error(`pre-filter must let plain prose skip the LLM: ${s}`);
      process.exit(93);
    }
  }
  if (!ok.synthTexts.some((t) => t.includes(PLAIN))) {
    console.error('plain prose chunk never synthesized', JSON.stringify(ok.synthTexts));
    process.exit(90);
  }
  // Failure run: raw text is spoken (current behavior) + one visible warning.
  const bad = await run(false);
  if (!bad.synthTexts.some((t) => /11:30 pm/.test(t))) {
    console.error('fallback must speak the raw text when normalization fails', JSON.stringify(bad.synthTexts));
    process.exit(83);
  }
  if (!bad.statusCalls.some((m) => /normalization unavailable/i.test(String(m)))) {
    console.error('normalization failure must surface a visible warning', JSON.stringify(bad.statusCalls));
    process.exit(84);
  }
  console.log('ok');
})().catch((err) => { console.error(err); process.exit(85); });
NODE

echo "  ok: library"
