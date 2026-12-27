const fs = require('fs');
const path = require('path');
const { agentsFromRegistry, appDir, ensureDir, loadRegistry } = require('./config');
const {
  getStampConversationId,
  appendMessage,
  postAgentCompletionNotice,
  recordCrossChatAlert,
  recordPendingAgentWork,
  recordUserInboxDelivery,
  resolveConversationForMail,
  stampConversationId,
  userInbox,
} = require('./conversations');
const { logEvent, appendLog } = require('./log');
const { readJsonState, writeJsonAtomic } = require('./atomic-state');
const { newFormId, parseFormRequestMessage } = require('./forms');
const {
  buildMailBody,
  buildMailFilename,
  deliverDueDeferredMail,
  formatStamp,
  lookupMailConversationId,
  mailV2Enabled,
  parseMailBody,
  parseMailFilename,
  recordMailConversationId,
  stampFilenamesEnabled,
  writeMailFile,
} = require('./mail-format');
const {
  ALL_ROOM_KINDS,
  ROOM_BROADCAST_KINDS,
  ROOM_CHAIR_KINDS,
  ROOM_HUB_KINDS,
  ROOM_RECIPIENT,
  getRoom,
} = require('./rooms');

function frontmatterValue(text, key) {
  const match = text.match(new RegExp(`^${key}:\\s*(.+?)\\s*$`, 'm'));
  return match ? match[1].trim() : '';
}

function inboxFor(hub, slug) {
  if (slug === 'user') return userInbox(hub);
  return slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
}

function recipientSlugs(hub) {
  return new Set(['hub', 'user', ...agentsFromRegistry(loadRegistry(hub)).map((agent) => agent.slug)]);
}

function safeInboxFor(hub, slug) {
  if (!recipientSlugs(hub).has(slug)) return null;
  const hubRoot = path.resolve(hub);
  const inbox = path.resolve(inboxFor(hub, slug));
  if (inbox !== path.join(hubRoot, 'inbox') && !inbox.startsWith(`${hubRoot}${path.sep}`)) {
    throw new Error(`invalid inbox path for ${slug}`);
  }
  return inbox;
}

function outboxes(hub) {
  // v2: one hub-wide outbox for the entire hub (operator decision 2026-12-08);
  // per-agent outboxes are not scanned.
  if (mailV2Enabled(hub)) return [path.join(hub, 'outbox')];
  const boxes = [path.join(hub, 'outbox')];
  const agentsDir = path.join(hub, 'agents');
  if (fs.existsSync(agentsDir)) {
    for (const slug of fs.readdirSync(agentsDir)) {
      const dir = path.join(agentsDir, slug, 'outbox');
      if (fs.existsSync(dir)) boxes.push(dir);
    }
  }
  return boxes;
}

function canRouteToUser(hub, outbox) {
  return path.resolve(outbox) === path.resolve(path.join(hub, 'outbox'));
}

function markdownFiles(dir) {
  if (!fs.existsSync(dir)) return [];
  return fs.readdirSync(dir)
    .filter((name) => name.endsWith('.md'))
    .map((name) => path.join(dir, name));
}

function writeFileUnique(dir, basename, source) {
  ensureDir(dir);
  const ext = path.extname(basename);
  const stem = basename.slice(0, basename.length - ext.length);
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const suffix = attempt === 0 ? '' : `-${Math.random().toString(16).slice(2, 8)}`;
    const dest = path.join(dir, `${stem}${suffix}${ext}`);
    try {
      fs.copyFileSync(source, dest, fs.constants.COPYFILE_EXCL);
      fs.unlinkSync(source);
      return dest;
    } catch (err) {
      if (!err || err.code !== 'EEXIST') throw err;
    }
  }
  throw new Error(`could not allocate unique delivery filename for ${basename}`);
}

function normalizeBodyForDedupe(s) {
  return String(s || '').replace(/\r\n/g, '\n').replace(/\s+$/g, '').trim();
}

/**
 * Return true if an identical (from/to + normalized body) message already
 * exists in the target outbox. Used to guarantee one outbox file per
 * logical completion event even under re-dispatch or double-call.
 */
function hasIdenticalMessage(outboxDir, from, to, body) {
  const want = normalizeBodyForDedupe(body);
  for (const f of markdownFiles(outboxDir)) {
    try {
      const txt = fs.readFileSync(f, 'utf8');
      if (frontmatterValue(txt, 'from') !== from) continue;
      if (frontmatterValue(txt, 'to') !== to) continue;
      const existingBody = normalizeBodyForDedupe(
        txt.replace(/^---[\s\S]*?\r?\n---\r?\n?/, '')
      );
      if (existingBody === want) return f;
    } catch (_e) {
      /* ignore unreadable */
    }
  }
  return null;
}

/** Write string content uniquely (used when stamping conversation_id on route). */
function writeContentUnique(dir, basename, content) {
  ensureDir(dir);
  const ext = path.extname(basename);
  const stem = basename.slice(0, basename.length - ext.length);
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const suffix = attempt === 0 ? '' : `-${Math.random().toString(16).slice(2, 8)}`;
    const dest = path.join(dir, `${stem}${suffix}${ext}`);
    try {
      fs.writeFileSync(dest, content, { flag: 'wx' });
      return dest;
    } catch (err) {
      if (!err || err.code !== 'EEXIST') throw err;
    }
  }
  throw new Error(`could not allocate unique delivery filename for ${basename}`);
}

/**
 * For mail missing conversation_id: stamp via the single shared resolver
 * (conversations.resolveConversationForMail) so route-time stamping and the
 * hub turn's conversation choice can never disagree.
 *
 * Priority: explicit conversation_id → the chat the operator asked in
 * (work-item origin) → the chat bound to the sender product (unsolicited
 * report) → pinned General → the chat the operator is viewing.
 * When a proactive report lands in a chat the operator is not viewing, a
 * status-role pointer (never spoken by TTS) is left in the viewing chat.
 * Never overwrites an existing conversation_id.
 *
 * @param {object} mail - { from, to, conversationId, subject }
 */
function maybeStampUserConversationId(hub, text, base, mail = {}) {
  const resolved = resolveConversationForMail(hub, mail);
  const stampId = resolved.conversationId;
  if (!stampId) return text;
  const stamped = stampConversationId(text, stampId);
  if (stamped !== text) {
    logEvent(hub, {
      event: 'conversation_id_stamp',
      conversation_id: stampId,
      file: base,
      from: mail.from || '',
      reason: resolved.reason,
    });
  }
  // Pointer in the chat the operator is viewing (same shape as cross-chat
  // error alerts, but kind 'pointer' so the console renders it as a link and
  // TTS never speaks it).
  if (resolved.pointerConversationId) {
    try {
      recordCrossChatAlert(hub, resolved.pointerConversationId, mail.from || 'hub', mail.subject || 'report', {
        kind: 'pointer',
        destination_conversation_id: stampId,
      });
      logEvent(hub, {
        event: 'cross_chat_pointer',
        conversation_id: resolved.pointerConversationId,
        destination_conversation_id: stampId,
        from: mail.from || '',
        file: base,
      });
    } catch (_err) { /* non-fatal */ }
  }
  return stamped;
}

function quarantineDir(hub) {
  return path.join(appDir(hub), 'quarantine');
}

/**
 * Move a stuck/invalid outbox file into .bizagent/quarantine/ so it no longer
 * spams WARN every poll tick. One log line per quarantine action.
 */
function quarantineOutboxFile(hub, file, reason) {
  const destDir = quarantineDir(hub);
  fs.mkdirSync(destDir, { recursive: true });
  const base = path.basename(file);
  let dest = path.join(destDir, base);
  if (fs.existsSync(dest)) {
    // Collision suffix: UTC stamp + counter (second-precision stamp alone can
    // collide within the same second; the counter keeps it unique).
    const stamp = formatStamp(Date.now());
    dest = path.join(destDir, `${stamp}-${base}`);
    for (let n = 1; fs.existsSync(dest); n += 1) dest = path.join(destDir, `${stamp}-${n}-${base}`);
  }
  try {
    fs.renameSync(file, dest);
  } catch (_err) {
    try {
      fs.copyFileSync(file, dest);
      fs.unlinkSync(file);
    } catch (copyErr) {
      logEvent(hub, {
    event: 'quarantine_failed',
    file: base,
    reason: 'copy_error',
    error: copyErr.message
  });
      return null;
    }
  }
  logEvent(hub, {
    event: 'quarantine',
    file: base,
    reason: reason,
    dest: path.relative(hub, dest)
  });
  return dest;
}

function inboxQuarantineDir(hub, slug) {
  return path.join(inboxFor(hub, slug), 'quarantine');
}

// --- Unknown-recipient grace tracking ----------------------------------------
// A file addressed to a slug that is not in the registry used to WARN on every
// poll tick (2s) forever — 2026-12-27 incident: three legacy-shorthand files
// generated ~41k `unknown_recipient` warnings each per day for four days.
// Warns are now counted per file (state in `.bizagent/mail-unknown-recipient.json`)
// and the file is quarantined like the missing-to path once the grace period
// expires, giving the operator time to fix the address or add the product.

function unknownRecipientStateFile(hub) {
  return path.join(appDir(hub), 'mail-unknown-recipient.json');
}

function unknownRecipientQuarantineAfter() {
  const raw = parseInt(process.env.BIZAGENT_MAIL_UNKNOWN_RECIPIENT_TICKS || '', 10);
  if (Number.isFinite(raw) && raw >= 1) return raw;
  return 150; // 2s poll tick → ~5 minutes of grace
}

function loadUnknownRecipientState(hub) {
  return readJsonState(unknownRecipientStateFile(hub), {});
}

function saveUnknownRecipientState(hub, state) {
  try {
    writeJsonAtomic(unknownRecipientStateFile(hub), state);
  } catch (_err) { /* state loss only restarts the grace count */ }
}

function unknownRecipientKey(hub, file) {
  return path.relative(hub, file) || path.basename(file);
}

/**
 * Move every pending inbox message for `slug` into `<inbox>/quarantine/`
 * (sibling of the existing `archive/` subdir). Used when the operator stops a
 * running agent: the in-flight message must not be re-dispatched on the next
 * tick, and the inbox ends up empty. Full original files (frontmatter
 * included) are preserved for later analysis; `pendingMail` is non-recursive,
 * so quarantined mail is never picked up by the dispatcher or inlined into a
 * turn prompt. Normal handled mail still goes to `inbox/archive/` unchanged.
 * Returns the absolute destination paths of the moved files.
 */
function quarantineInboxMail(hub, slug, reason) {
  const files = pendingMail(hub, slug);
  if (!files.length) return [];
  const destDir = inboxQuarantineDir(hub, slug);
  fs.mkdirSync(destDir, { recursive: true });
  const moved = [];
  for (const file of files) {
    const base = path.basename(file);
    let dest = path.join(destDir, base);
    if (fs.existsSync(dest)) {
      const stamp = formatStamp(Date.now());
      dest = path.join(destDir, `${stamp}-${base}`);
      for (let n = 1; fs.existsSync(dest); n += 1) dest = path.join(destDir, `${stamp}-${n}-${base}`);
    }
    try {
      fs.renameSync(file, dest);
    } catch (_err) {
      try {
        fs.copyFileSync(file, dest);
        fs.unlinkSync(file);
      } catch (copyErr) {
        logEvent(hub, {
          event: 'inbox_quarantine_failed',
          slug,
          file: base,
          reason: 'copy_error',
          error: copyErr.message,
        });
        continue;
      }
    }
    moved.push(dest);
    logEvent(hub, {
      event: 'inbox_quarantine',
      slug,
      file: base,
      reason: reason || 'operator_stop',
      dest: path.relative(hub, dest),
    });
  }
  return moved;
}

function isMultiRecipient(to) {
  if (!to) return false;
  // Single slug only: letters, digits, underscore, hyphen.
  // Comma / semicolon / pipe / whitespace = multi-to (invalid; quarantine).
  return /[,;|\s]/.test(to);
}

/**
 * Rewrite only the frontmatter `to:` line (fan-out copies address one
 * participant each; the body and every other header stay byte-identical).
 */
function rewriteFrontmatterTo(text, toSlug) {
  const match = String(text).match(/^(---\r?\n)([\s\S]*?)(\r?\n---)(\r?\n?)/);
  if (!match) return text;
  const header = match[2].replace(/^to:.*$/m, `to: ${toSlug}`);
  return `${match[1]}${header}${match[3]}${match[4]}${text.slice(match[0].length)}`;
}

/**
 * Multi-agent chat rooms (Tier 2) — spec docs/2026-12-05-multi-agent-chat-rooms.md §3/§8.
 * Room mail carries `to: room` plus a `room:` header (the conversation id) and
 * a room `kind:`. Routing by kind:
 * - broadcast kinds (room-open / floor-speech / ruling / room-close) fan out to
 *   every participant + the chair (sender excluded) — one copy per inbox;
 * - hand-raise / motion-conclude go to the chair alone;
 * - room-summary goes to the hub (the single agent→hub summary for the room);
 * - floor-grant is point-to-point and must be addressed to its recipient
 *   directly (`to: <slug>`), so `to: room` for it is a misuse → quarantine;
 * - unknown kinds / unknown rooms / closed rooms are quarantined, never
 *   silently dropped or delivered.
 * Every delivered copy is stamped with the room's conversation_id so the
 * traffic threads into the room chat. Consumes the outbox file on success.
 * Always handles `to: room` (it is not a real inbox — falling through would
 * warn forever), except when no room header is present at all.
 */
function handleRoomOutbox(hub, { file, text, from }) {
  const roomId = frontmatterValue(text, 'room');
  if (!roomId) {
    // `to: room` without a room header can never be routed — quarantine it
    // instead of leaving it in the outbox (same philosophy as missing-to).
    quarantineOutboxFile(hub, file, 'room:missing-header');
    return { handled: true, delivered: 0 };
  }
  const kind = frontmatterValue(text, 'kind');
  const found = getRoom(hub, roomId);
  if (!found) {
    quarantineOutboxFile(hub, file, 'room:unknown-room');
    return { handled: true, delivered: 0 };
  }
  const { conv, room } = found;
  if (room.status === 'closed') {
    quarantineOutboxFile(hub, file, 'room:closed');
    return { handled: true, delivered: 0 };
  }
  if (!ALL_ROOM_KINDS.has(kind)) {
    quarantineOutboxFile(hub, file, `room:unknown-kind:${kind || '(none)'}`);
    return { handled: true, delivered: 0 };
  }

  const deliver = (toSlug) => {
    const dest = safeInboxFor(hub, toSlug);
    if (!dest) return false;
    ensureDir(dest);
    const copy = stampConversationId(rewriteFrontmatterTo(text, toSlug), conv.id);
    writeContentUnique(dest, path.basename(file), copy);
    return true;
  };

  let delivered = 0;
  if (ROOM_BROADCAST_KINDS.has(kind)) {
    // "All" includes the chair (it must see floor speeches to rule on them);
    // the sender already has its own copy.
    const recipients = [...new Set([...room.participants, room.chair])].filter((p) => p !== from);
    for (const p of recipients) {
      if (deliver(p)) delivered += 1;
    }
  } else if (ROOM_CHAIR_KINDS.has(kind)) {
    if (deliver(room.chair)) delivered += 1;
  } else if (ROOM_HUB_KINDS.has(kind)) {
    if (deliver('hub')) delivered += 1;
  } else {
    // Direct kinds (floor-grant): the recipient must be addressed by name.
    quarantineOutboxFile(hub, file, 'room:direct-kind-needs-recipient');
  }

  if (delivered > 0) fs.unlinkSync(file);
  logEvent(hub, {
    event: 'room_route',
    kind,
    room: conv.id,
    from: from || '',
    delivered,
  });
  return { handled: true, delivered };
}

/**
 * Single-slug recipients only: [a-zA-Z0-9_-]+. Anything else (path tricks,
 * empty after multi-to strip) is unrouteable.
 */
function isValidSingleRecipient(to) {
  return typeof to === 'string' && /^[A-Za-z0-9_-]+$/.test(to);
}

/**
 * DGen form-request outbox messages are never delivered as mail. The markup is
 * parsed server-side and surfaced as a modal card in the originating
 * conversation; the outbox file is consumed. Returns true when handled.
 */
function handleFormRequestOutbox(hub, { file, text, from }) {
  let form;
  try {
    form = parseFormRequestMessage(text);
  } catch (err) {
    quarantineOutboxFile(hub, file, `form-request-parse:${err.message}`);
    logEvent(hub, { event: 'form_request_error', from: from || '', error: err.message });
    return true;
  }
  // A form-request may be emitted on behalf of another agent (e.g. the hub
  // relaying for a product): `requesting_agent:` names the agent that should
  // be credited on the card and receive the response pointer mail. Without it
  // the card is attributed to the sender (`from`), which routed responses to
  // the hub inbox even when a product agent asked for the form.
  const requestingRaw = String(frontmatterValue(text, 'requesting_agent') || '').trim();
  const requestingAgent = requestingRaw && VALID_SLUG.test(requestingRaw) ? requestingRaw : '';
  const agent = requestingAgent || from || 'hub';
  const cid = getStampConversationId(hub, from && from !== 'hub' ? from : undefined);
  if (!cid) return false; // no originating conversation — fall through to normal routing
  const formId = newFormId();
  const title = form.title || 'Information request';
  try {
    appendMessage(hub, cid, 'status', `Information requested by ${agent}: ${title}`, {
      kind: 'form-request',
      form_id: formId,
      agent,
      form,
    });
  } catch (err) {
    quarantineOutboxFile(hub, file, `form-request-append:${err.message}`);
    logEvent(hub, { event: 'form_request_error', from: from || '', error: err.message });
    return true;
  }
  fs.unlinkSync(file);
  logEvent(hub, {
    event: 'form_request',
    form_id: formId,
    agent,
    requesting_agent: requestingAgent || undefined,
    conversation_id: cid,
    title,
  });
  return true;
}

// --- v2 mail (filename-is-the-envelope) --------------------------------------
// Operator decisions 2026-12-08: single hub-wide outbox, filename-is-the-envelope
// (UTC stamp filenames — `YYYY-MM-DDTHHMMSSZ`, revised from epoch-ms 2026-12-11),
// no frontmatter, deferred directory instead of defer-wake mail, form requests
// on their own channel. Activated by registry settings.mail_v2 === true.

/**
 * Resolve the conversation id for a v2 mail and record it in the sidecar map.
 * Mirrors the pointer-alert half of maybeStampUserConversationId (v2 mail has
 * no frontmatter to stamp, so the resolved id lives in mail-cids.json).
 */
function resolveMailConversationV2(hub, mail, base) {
  const resolved = resolveConversationForMail(hub, mail);
  const cid = resolved.conversationId || '';
  if (cid) recordMailConversationId(hub, base, cid);
  if (resolved.pointerConversationId) {
    try {
      recordCrossChatAlert(hub, resolved.pointerConversationId, mail.from || 'hub', mail.subject || 'report', {
        kind: 'pointer',
        destination_conversation_id: cid,
      });
      logEvent(hub, {
        event: 'cross_chat_pointer',
        conversation_id: resolved.pointerConversationId,
        destination_conversation_id: cid,
        from: mail.from || '',
        file: base,
      });
    } catch (_err) { /* non-fatal */ }
  }
  return cid;
}

function hasIdenticalMessageV2(outboxDir, from, to, body) {
  const want = normalizeBodyForDedupe(body);
  for (const f of markdownFiles(outboxDir)) {
    const parsed = parseMailFilename(path.basename(f));
    if (!parsed || parsed.from !== from || parsed.to !== to) continue;
    let text = '';
    try {
      text = fs.readFileSync(f, 'utf8');
    } catch (_err) {
      continue;
    }
    if (normalizeBodyForDedupe(parseMailBody(text).body) === want) return f;
  }
  return null;
}

/**
 * v2 room mail: `<ts>--<from>--room--<roomId>--<kind>.md`. Same kind routing
 * as the legacy handleRoomOutbox; delivered copies are v2 files addressed to
 * each participant, with the room conversation id recorded in the sidecar.
 */
function handleRoomOutboxV2(hub, { file, parsed, subject, body }) {
  const { from, roomId, roomKind: kind } = parsed;
  const found = getRoom(hub, roomId);
  if (!found) {
    quarantineOutboxFile(hub, file, 'room:unknown-room');
    return { handled: true, delivered: 0 };
  }
  const { conv, room } = found;
  if (room.status === 'closed') {
    quarantineOutboxFile(hub, file, 'room:closed');
    return { handled: true, delivered: 0 };
  }
  if (!ALL_ROOM_KINDS.has(kind)) {
    quarantineOutboxFile(hub, file, `room:unknown-kind:${kind || '(none)'}`);
    return { handled: true, delivered: 0 };
  }

  const deliver = (toSlug) => {
    const dest = safeInboxFor(hub, toSlug);
    if (!dest) return false;
    ensureDir(dest);
    const written = writeMailFile(dest, {
      timestampMs: parsed.timestampMs,
      from,
      to: toSlug,
      subject,
      body,
      stamp: stampFilenamesEnabled(hub),
    });
    recordMailConversationId(hub, written.basename, conv.id);
    return true;
  };

  let delivered = 0;
  if (ROOM_BROADCAST_KINDS.has(kind)) {
    const recipients = [...new Set([...room.participants, room.chair])].filter((p) => p !== from);
    for (const p of recipients) {
      if (deliver(p)) delivered += 1;
    }
  } else if (ROOM_CHAIR_KINDS.has(kind)) {
    if (deliver(room.chair)) delivered += 1;
  } else if (ROOM_HUB_KINDS.has(kind)) {
    if (deliver('hub')) delivered += 1;
  } else {
    quarantineOutboxFile(hub, file, 'room:direct-kind-needs-recipient');
  }

  if (delivered > 0) fs.unlinkSync(file);
  logEvent(hub, {
    event: 'room_route',
    kind,
    room: conv.id,
    from: from || '',
    delivered,
  });
  return { handled: true, delivered };
}

function routeOutboxesV2(hub) {
  let delivered = 0;
  let warnings = 0;
  let quarantined = 0;
  const startTime = Date.now();
  const unknownState = loadUnknownRecipientState(hub);
  let unknownStateDirty = false;
  const scannedKeys = new Set();
  // Deferred mail poller: due files move from .bizagent/deferred/ into inboxes.
  try {
    delivered += deliverDueDeferredMail(hub);
  } catch (_err) { /* never kill the tick */ }
  // Form requests are not mail (operator decision): own channel, own poller.
  try {
    const forms = require('./forms');
    const formResult = forms.processFormRequestFiles(hub);
    delivered += formResult.handled;
    quarantined += formResult.rejected;
  } catch (_err) { /* never kill the tick */ }

  const outbox = path.join(hub, 'outbox');
  for (const file of markdownFiles(outbox)) {
    const base = path.basename(file);
    scannedKeys.add(unknownRecipientKey(hub, file));
    const parsed = parseMailFilename(base);
    if (!parsed) {
      quarantineOutboxFile(hub, file, 'unparseable-filename');
      quarantined += 1;
      warnings += 1;
      continue;
    }
    let text = '';
    try {
      text = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue; // vanished mid-scan
    }
    const { subject, body } = parseMailBody(text);
    const { from, to } = parsed;

    // Multi-agent chat rooms (Tier 2), filename-encoded.
    if (to === ROOM_RECIPIENT) {
      const roomResult = handleRoomOutboxV2(hub, { file, parsed, subject, body });
      if (roomResult.handled) {
        delivered += roomResult.delivered;
        continue;
      }
    }

    // Only the hub may address the user inbox (single outbox: check the sender).
    if (to === 'user' && from !== 'hub') {
      warnings += 1;
      logEvent(hub, { event: 'warn', type: 'user_recipient_from_non_hub', file: base });
      continue;
    }

    const dest = safeInboxFor(hub, to);
    if (dest) ensureDir(dest);
    if (!dest || !fs.existsSync(dest)) {
      // Unknown single recipient: WARN (operator may fix `to:` or add the
      // product), but only for a grace period — after N consecutive warns the
      // file is quarantined so a bad address cannot spam the logs forever.
      // Multi-to / missing / invalid quarantine at once.
      const key = unknownRecipientKey(hub, file);
      const warnCount = (unknownState[key] || 0) + 1;
      unknownState[key] = warnCount;
      unknownStateDirty = true;
      warnings += 1;
      logEvent(hub, { event: 'warn', type: 'unknown_recipient', to, file: base, warn_count: warnCount });
      if (warnCount >= unknownRecipientQuarantineAfter()) {
        if (quarantineOutboxFile(hub, file, `unknown-recipient:${to}`)) {
          delete unknownState[key];
          quarantined += 1;
        }
      }
      continue;
    }

    const isAgentToHub = to === 'hub' && from && from !== 'hub' && from !== 'user';
    const isHubToAgent = from === 'hub' && to && to !== 'user' && to !== 'hub';

    if (to === 'user') {
      let cid = lookupMailConversationId(hub, base);
      if (!cid) {
        cid = resolveMailConversationV2(hub, { from, to, subject }, base);
      }
      const written = writeMailFile(dest, { timestampMs: parsed.timestampMs, from, to, subject, body, stamp: stampFilenamesEnabled(hub) });
      fs.unlinkSync(file);
      recordUserInboxDelivery(hub, written.file);
      delivered += 1;
      logEvent(hub, { event: 'route', file: base, to, duration_ms: Math.round((Date.now() - startTime) * 100) / 100 });
      logEvent(hub, { event: 'routed', file: base, to });
      continue;
    }

    if (isAgentToHub) {
      let cid = lookupMailConversationId(hub, base);
      if (!cid) cid = resolveMailConversationV2(hub, { from, to, subject }, base);
      const written = writeMailFile(dest, { timestampMs: parsed.timestampMs, from, to, subject, body, stamp: stampFilenamesEnabled(hub) });
      fs.unlinkSync(file);
      if (cid) {
        try { postAgentCompletionNotice(hub, cid, from); } catch (_err) { /* non-fatal */ }
        logEvent(hub, { event: 'agent_completion_stamped', from, conversation_id: cid, file: base });
      }
      delivered += 1;
      logEvent(hub, { event: 'route', file: base, to, duration_ms: Math.round((Date.now() - startTime) * 100) / 100 });
      logEvent(hub, { event: 'routed', file: base, to });
      continue;
    }

    const written = writeMailFile(dest, { timestampMs: parsed.timestampMs, from, to, subject, body, stamp: stampFilenamesEnabled(hub) });
    fs.unlinkSync(file);
    if (isHubToAgent) {
      let stampId = lookupMailConversationId(hub, base) || getStampConversationId(hub) || '';
      if (stampId) {
        try {
          recordPendingAgentWork(hub, to, stampId);
          logEvent(hub, { event: 'pending_agent_work', to, conversation_id: stampId, file: base });
        } catch (_err) { /* non-fatal */ }
      }
    }
    delivered += 1;
    logEvent(hub, { event: 'route', file: base, to, duration_ms: Math.round((Date.now() - startTime) * 100) / 100 });
    logEvent(hub, { event: 'routed', file: base, to });
  }
  // Prune grace entries for files that left the outbox (delivered, quarantined
  // elsewhere, removed) so the state file cannot grow without bound; a
  // reappearing filename simply restarts its grace count.
  for (const key of Object.keys(unknownState)) {
    if (!scannedKeys.has(key)) {
      delete unknownState[key];
      unknownStateDirty = true;
    }
  }
  if (unknownStateDirty) saveUnknownRecipientState(hub, unknownState);
  return { delivered, warnings, quarantined };
}

function routeOutboxes(hub) {
  if (mailV2Enabled(hub)) return routeOutboxesV2(hub);
  let delivered = 0;
  let warnings = 0;
  let quarantined = 0;
  const startTime = Date.now();
  const unknownState = loadUnknownRecipientState(hub);
  let unknownStateDirty = false;
  const scannedKeys = new Set();
  for (const outbox of outboxes(hub)) {
    for (const file of markdownFiles(outbox)) {
      const text = fs.readFileSync(file, 'utf8');
      const to = frontmatterValue(text, 'to');
      const from = frontmatterValue(text, 'from');
      const base = path.basename(file);
      scannedKeys.add(unknownRecipientKey(hub, file));

      if (!to) {
        // Unrouteable forever — quarantine once instead of WARN every tick.
        quarantineOutboxFile(hub, file, 'missing-to');
        quarantined += 1;
        warnings += 1;
        continue;
      }

      if (isMultiRecipient(to)) {
        quarantineOutboxFile(hub, file, `multi-to:${to}`);
        quarantined += 1;
        warnings += 1;
        continue;
      }

      if (!isValidSingleRecipient(to)) {
        quarantineOutboxFile(hub, file, `invalid-to:${to}`);
        quarantined += 1;
        warnings += 1;
        continue;
      }

      // DGen form requests: parse server-side, surface as a conversation card,
      // consume the outbox file. Never delivered as mail (chat bypass).
      if (frontmatterValue(text, 'kind') === 'form-request') {
        if (handleFormRequestOutbox(hub, { file, text, from })) {
          delivered += 1;
          continue;
        }
        // No originating conversation — fall through to normal routing so the
        // hub turn (or user inbox) can recover the request.
      }

      // Multi-agent chat rooms (Tier 2): `to: room` + `room: <conversation id>`
      // routes by kind — broadcast kinds fan out to every participant, chair
      // kinds go to the chair alone, room-summary goes to hub. Always handled
      // (room is not a real inbox); see handleRoomOutbox above.
      if (to === ROOM_RECIPIENT) {
        const roomResult = handleRoomOutbox(hub, { file, text, from });
        if (roomResult.handled) {
          delivered += roomResult.delivered;
          continue;
        }
      }

      if (to === 'user' && !canRouteToUser(hub, outbox)) {
        warnings += 1;
        logEvent(hub, {
          event: 'warn',
          type: 'user_recipient_from_non_hub',
          file: base
        });
        continue;
      }
      const dest = safeInboxFor(hub, to);
      // Create the destination inbox (and any parent dirs) for every valid
      // recipient before writing, so delivery never fails on a missing dir.
      if (dest) ensureDir(dest);
      if (!dest || !fs.existsSync(dest)) {
        // Unknown single recipient: WARN (operator may fix `to:` or add the
        // product), but only for a grace period — after N consecutive warns
        // the file is quarantined so a bad address cannot spam the logs
        // forever. Multi-to / missing / invalid already quarantine at once.
        const key = unknownRecipientKey(hub, file);
        const warnCount = (unknownState[key] || 0) + 1;
        unknownState[key] = warnCount;
        unknownStateDirty = true;
        warnings += 1;
        logEvent(hub, {
          event: 'warn',
          type: 'unknown_recipient',
          to: to,
          file: base,
          warn_count: warnCount
        });
        if (warnCount >= unknownRecipientQuarantineAfter()) {
          if (quarantineOutboxFile(hub, file, `unknown-recipient:${to}`)) {
            delete unknownState[key];
            quarantined += 1;
          }
        }
        continue;
      }
      let deliveredFile;
      // Stamp conversation_id for:
      // - hub→user mail (console visibility)
      // - agent→hub mail (completion notifications): associate with originating /
      //   last-viewed / pending hub→agent work so the hub turn emits a user-visible
      //   summary via reserved-body / write-message / safety-net.
      const isAgentToHub = (to === 'hub') && from && from !== 'hub' && from !== 'user';
      const isHubToAgent = (from === 'hub') && to && to !== 'user' && to !== 'hub';
      const shouldStamp = (to === 'user') || isAgentToHub;
      if (shouldStamp) {
        const mail = {
          from,
          to,
          conversationId: frontmatterValue(text, 'conversation_id'),
          subject: frontmatterValue(text, 'subject'),
        };
        const stamped = maybeStampUserConversationId(hub, text, base, mail);
        if (stamped !== text) {
          deliveredFile = writeContentUnique(dest, base, stamped);
          fs.unlinkSync(file);
        } else {
          deliveredFile = writeFileUnique(dest, base, file);
        }
      } else {
        deliveredFile = writeFileUnique(dest, base, file);
      }
      // Thread conversation_id: hub→agent dispatch remembers which console chat asked.
      // Prefer conversation_id already on the hub→agent mail; else stamp heuristics.
      if (isHubToAgent && deliveredFile) {
        let stampId = '';
        try {
          const deliveredText = fs.existsSync(deliveredFile)
            ? fs.readFileSync(deliveredFile, 'utf8')
            : text;
          stampId = frontmatterValue(deliveredText, 'conversation_id') || '';
        } catch (_e) {
          stampId = '';
        }
        if (!stampId) stampId = getStampConversationId(hub) || '';
        if (stampId) {
          try {
            recordPendingAgentWork(hub, to, stampId);
            logEvent(hub, {
              event: 'pending_agent_work',
              to,
              conversation_id: stampId,
              file: base
            });
          } catch (_e) { /* non-fatal */ }
        }
      }
      if (to === 'user') {
        recordUserInboxDelivery(hub, deliveredFile);
      }
      // CP-owned visible notice for agent→hub completions (does not launch hub;
      // dispatchPendingAgents claims+launches on the same tick).
      if (isAgentToHub && deliveredFile) {
        const stampedCid = frontmatterValue(
          fs.existsSync(deliveredFile) ? fs.readFileSync(deliveredFile, 'utf8') : text,
          'conversation_id'
        );
        if (stampedCid) {
          try { postAgentCompletionNotice(hub, stampedCid, from); } catch (_e) { /* non-fatal */ }
          logEvent(hub, {
            event: 'agent_completion_stamped',
            from,
            conversation_id: stampedCid,
            file: base
          });
        }
      }
      delivered += 1;
      logEvent(hub, {
        event: 'route',
        file: base,
        to: to,
        duration_ms: Math.round((Date.now() - startTime) * 100) / 100
      });
      logEvent(hub, {
        event: 'routed',
        file: base,
        to: to
      });
    }
  }
  for (const key of Object.keys(unknownState)) {
    if (!scannedKeys.has(key)) {
      delete unknownState[key];
      unknownStateDirty = true;
    }
  }
  if (unknownStateDirty) saveUnknownRecipientState(hub, unknownState);
  return { delivered, warnings, quarantined };
}

function pendingMail(hub, slug) {
  return markdownFiles(inboxFor(hub, slug));
}

function agentMailStatus(hub, agents) {
  return agents.map((agent) => ({
    ...agent,
    hasMail: pendingMail(hub, agent.slug).length > 0,
    pending: pendingMail(hub, agent.slug).length,
  }));
}

const VALID_SLUG = /^[A-Za-z0-9_-]+$/;

function subjectSlug(subject) {
  return String(subject || 'message')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-|-$/g, '')
    .slice(0, 48) || 'message';
}

/**
 * Outbox directory for a sender slug. v2: the single hub-wide outbox for
 * everyone. Legacy: hub root outbox for `hub`; else agents/<slug>/outbox.
 */
function outboxFor(hub, fromSlug) {
  if (mailV2Enabled(hub)) return path.join(hub, 'outbox');
  if (fromSlug === 'hub') return path.join(hub, 'outbox');
  return path.join(hub, 'agents', fromSlug, 'outbox');
}

/**
 * Write a correctly named outbox markdown message with YAML frontmatter.
 * Does not invent conversation_id — only stamps when the caller passes one.
 *
 * @returns {{ file: string, basename: string }}
 */
function writeOutboxMessage(hub, opts = {}) {
  const from = String(opts.from || '').trim();
  const to = String(opts.to || '').trim();
  const subject = String(opts.subject || '').trim();
  const body = String(opts.body != null ? opts.body : '').replace(/^\uFEFF/, '');
  const conversationId = opts.conversationId != null
    ? String(opts.conversationId).trim()
    : '';

  if (!from || !VALID_SLUG.test(from)) {
    throw new Error('writeOutboxMessage: invalid or missing from slug');
  }
  if (!to || !isValidSingleRecipient(to)) {
    throw new Error('writeOutboxMessage: invalid or missing to slug');
  }
  if (isMultiRecipient(to)) {
    throw new Error('writeOutboxMessage: multi-recipient to is not allowed');
  }
  if (!subject) {
    throw new Error('writeOutboxMessage: subject is required');
  }

  // Funnel hub→user console replies through the reserved body when a turn has
  // prepared one. Prevents dual delivery (write-message outbox AND reserved-body
  // finalize) for the same conversation_id / turn.
  if (from === 'hub' && to === 'user' && conversationId && !opts.forceOutbox) {
    try {
      const safety = require('./hub-turn-safety');
      const reservedPath = safety.reservedReplyBodyPath(hub, conversationId);
      if (reservedPath && fs.existsSync(reservedPath)) {
        const cleaned = body.replace(/\s+$/, '');
        fs.writeFileSync(reservedPath, cleaned ? `${cleaned}\n` : '');
        logEvent(hub, {
          event: 'write_message_funnel_reserved',
          conversation_id: conversationId,
          chars: cleaned.length,
        });
        return {
          file: reservedPath,
          basename: path.basename(reservedPath),
          outbox: path.dirname(reservedPath),
          via: 'reserved-body',
        };
      }
    } catch (_err) {
      /* fall through to normal outbox */
    }
  }

  // v2 (filename-is-the-envelope): no frontmatter, single hub-wide outbox,
  // UTC-stamp filename. Forms and defers have their own channels — kind /
  // requesting_agent are refused rather than silently dropped.
  if (mailV2Enabled(hub)) {
    const v2Kind = String(opts.kind || '').trim();
    const v2RequestingAgent = opts.requestingAgent != null ? String(opts.requestingAgent).trim() : '';
    if (v2Kind || v2RequestingAgent) {
      throw new Error('writeOutboxMessage: kind/requesting_agent are not mail metadata under the v2 format (forms and defers have their own channels)');
    }
    const outbox = outboxFor(hub, from);
    ensureDir(outbox);
    const existing = hasIdenticalMessageV2(outbox, from, to, body);
    if (existing) {
      return { file: existing, basename: path.basename(existing), outbox };
    }
    const written = writeMailFile(outbox, { from, to, subject, body, stamp: stampFilenamesEnabled(hub) });
    if (conversationId) recordMailConversationId(hub, written.basename, conversationId);
    return { file: written.file, basename: written.basename, outbox };
  }

  // Frontmatter `date:` and the filename are operator-visible — host-local
  // time, so mail written late in the local day gets the right day.
  const date = opts.date || require('./local-time').localDateString();
  const kind = String(opts.kind || '').trim();
  // `requesting_agent:` credits the real requester on form-request cards and
  // routes the response pointer mail to that agent's inbox (not the sender's).
  const requestingAgent = opts.requestingAgent != null ? String(opts.requestingAgent).trim() : '';
  // `room:` binds the message to a multi-agent chat room (conversation id);
  // with `to: room` the router fans the message out by kind (see rooms.js).
  const room = opts.room != null ? String(opts.room).trim() : '';
  const header = [
    '---',
    `from: ${from}`,
    `to: ${to}`,
    `date: ${date}`,
    `subject: ${subject}`,
    kind ? `kind: ${kind}` : '',
    room ? `room: ${room}` : '',
    requestingAgent && VALID_SLUG.test(requestingAgent) ? `requesting_agent: ${requestingAgent}` : '',
    conversationId ? `conversation_id: ${conversationId}` : '',
    '---',
  ].filter((line) => line !== '').join('\n');

  const content = `${header}\n\n${body.replace(/\s+$/, '')}\n`;
  const outbox = outboxFor(hub, from);
  ensureDir(outbox);

  // Dedupe identical completion / status bodies: one outbox file per event.
  const existing = hasIdenticalMessage(outbox, from, to, body);
  if (existing) {
    return { file: existing, basename: path.basename(existing), outbox };
  }

  const basename = `${date}-${from}-${subjectSlug(subject)}.md`;
  const file = writeContentUnique(outbox, basename, content);
  return { file, basename: path.basename(file), outbox };
}

module.exports = {
  agentMailStatus,
  canRouteToUser,
  frontmatterValue,
  inboxFor,
  inboxQuarantineDir,
  isMultiRecipient,
  isValidSingleRecipient,
  maybeStampUserConversationId,
  outboxFor,
  pendingMail,
  quarantineDir,
  quarantineInboxMail,
  quarantineOutboxFile,
  recipientSlugs,
  routeOutboxes,
  safeInboxFor,
  subjectSlug,
  writeContentUnique,
  writeFileUnique,
  writeOutboxMessage,
};
