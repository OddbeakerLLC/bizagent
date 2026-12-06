// Multi-agent chat rooms — Chair + Hand-Raise protocol (Tier 2, 2026-12-05).
// Spec: docs/2026-12-05-multi-agent-chat-rooms.md (canonical copy in this repo).
//
// A room is a normal conversation with a participant list (N agents bound, not
// 1) plus a chair and a purpose line. Room traffic is mail carrying a `room:`
// header (the conversation id) and a room `kind:`; the control plane fans
// broadcast kinds to every participant (see mail.js routeOutboxes). This module
// owns the room state on the conversation JSON, the kind tables, and the
// charter template injected into every `room-open`.
//
// Governance invariants enforced here (spec §6): one chair; participants never
// address the room directly (they request the floor); the charter ships with
// every room-open. Turn-taking ranking itself is chair judgment, not code.

const { getConversation, saveConversation } = require('./conversations');
const { logEvent } = require('./log');

/** All room mail kinds (spec §3). */
const ROOM_KINDS = {
  OPEN: 'room-open',
  HAND_RAISE: 'hand-raise',
  FLOOR_GRANT: 'floor-grant',
  FLOOR_SPEECH: 'floor-speech',
  RULING: 'ruling',
  MOTION_CONCLUDE: 'motion-conclude',
  CLOSE: 'room-close',
  SUMMARY: 'room-summary',
};

/** Chair → all participants: the CP fans these to every participant inbox. */
const ROOM_BROADCAST_KINDS = new Set([
  ROOM_KINDS.OPEN,
  ROOM_KINDS.FLOOR_SPEECH,
  ROOM_KINDS.RULING,
  ROOM_KINDS.CLOSE,
]);

/** Participant → chair only: routed to the chair's inbox, never fanned. */
const ROOM_CHAIR_KINDS = new Set([ROOM_KINDS.HAND_RAISE, ROOM_KINDS.MOTION_CONCLUDE]);

/** Chair → hub: the single agent→hub summary for the room as a unit. */
const ROOM_HUB_KINDS = new Set([ROOM_KINDS.SUMMARY]);

/** Point-to-point chair → one participant; normal single-recipient routing. */
const ROOM_DIRECT_KINDS = new Set([ROOM_KINDS.FLOOR_GRANT]);

const ALL_ROOM_KINDS = new Set([
  ...ROOM_BROADCAST_KINDS,
  ...ROOM_CHAIR_KINDS,
  ...ROOM_HUB_KINDS,
  ...ROOM_DIRECT_KINDS,
]);

/** Special `to:` recipient that means "route by room kind" (see mail.js). */
const ROOM_RECIPIENT = 'room';

const MAX_ROOM_PARTICIPANTS = 12;
const VALID_SLUG = /^[A-Za-z0-9_-]+$/;
const DEFAULT_ROUND_BUDGET = 8;

/**
 * The charter (spec §7) — pasted into every `room-open` body. Participants see
 * it before their first reply; it is the standing rule that a room exists to
 * solve the problem at its center, not to be agreeable.
 */
const ROOM_CHARTER =
  'You are in a results room. The purpose of this room is: **<purpose line>**. ' +
  'The goal is to solve that problem — not to be agreeable, not to keep the ' +
  'conversation alive. Every message must contribute a fact, a constraint, an ' +
  'option, or a decision; agreement without content is noise. Request the floor ' +
  "with a one-line summary of what you'll add. The chair decides who speaks and " +
  'when the room is done. When the problem is solved or proven unsolvable, the ' +
  'room closes — both outcomes are success.';

/** Charter with the purpose line substituted in. */
function roomCharter(purpose) {
  return ROOM_CHARTER.replace('<purpose line>', String(purpose || '').trim() || '<purpose line>');
}

/**
 * Build the `room-open` mail body: purpose line, participant list, chair,
 * budget/deadline if any, and the charter. This is the template the CP (or the
 * chair agent) injects into every room-open.
 */
function roomOpenBody({ purpose, chair, participants, roundBudget, deadline } = {}) {
  const lines = [];
  lines.push(`**Purpose:** ${String(purpose || '').trim() || '(missing purpose line)'}`);
  lines.push(`**Chair:** ${chair || 'hub'}`);
  lines.push(`**Participants:** ${(participants || []).join(', ') || '(none)'}`);
  if (roundBudget) lines.push(`**Round budget:** ${roundBudget} rounds`);
  if (deadline) lines.push(`**Deadline:** ${deadline}`);
  lines.push('', '---', '', roomCharter(purpose));
  return lines.join('\n');
}

/** Clean a participant list: slug-shaped, deduped, capped. */
function normalizeParticipants(value) {
  const raw = Array.isArray(value) ? value : value == null ? [] : [value];
  const out = [];
  for (const item of raw) {
    const slug = String(item || '').trim();
    if (!slug || !VALID_SLUG.test(slug)) continue;
    if (!out.includes(slug)) out.push(slug);
    if (out.length >= MAX_ROOM_PARTICIPANTS) break;
  }
  return out;
}

/** Room state stored on a conversation JSON (`conv.room`), or null. */
function roomState(conv) {
  if (!conv || !conv.room || typeof conv.room !== 'object') return null;
  if (!Array.isArray(conv.room.participants)) return null;
  return conv.room;
}

/** Look up the live room for a `room:` header value (conversation id). */
function getRoom(hub, roomId) {
  const conv = getConversation(hub, roomId);
  const room = roomState(conv);
  if (!conv || !room) return null;
  return { conv, room };
}

/**
 * Open (or reconfigure) a room on an existing conversation.
 * Requires a purpose line and at least one participant other than the chair.
 * The chair may be `hub` or any agent slug; participants may include `user`
 * (the operator may speak out of turn — spec §4).
 */
function openRoom(hub, id, opts = {}) {
  const conv = getConversation(hub, id);
  if (!conv) return null;
  const purpose = String(opts.purpose || '').trim();
  if (!purpose) throw new Error('room purpose line is required');
  const chair = String(opts.chair || 'hub').trim() || 'hub';
  if (!VALID_SLUG.test(chair)) throw new Error('invalid chair slug');
  const participants = normalizeParticipants(opts.participants).filter((p) => p !== chair);
  if (!participants.length) throw new Error('room needs at least one participant other than the chair');
  const roundBudget = Number.parseInt(opts.roundBudget, 10);
  const prev = roomState(conv) || {};
  conv.room = {
    chair,
    participants,
    purpose,
    status: 'open',
    round_budget: Number.isFinite(roundBudget) && roundBudget > 0 ? roundBudget : DEFAULT_ROUND_BUDGET,
    deadline: String(opts.deadline || '').trim() || '',
    opened_at: prev.opened_at || new Date().toISOString(),
  };
  saveConversation(hub, conv);
  logEvent(hub, {
    event: 'room_open',
    conversation_id: conv.id,
    chair,
    participants: participants.join(','),
    round_budget: conv.room.round_budget,
  });
  return conv;
}

/**
 * Close a room: status `closed`, read-only by convention (the router refuses
 * new room mail for closed rooms). Idempotent on an already-closed room.
 */
function closeRoom(hub, id, opts = {}) {
  const conv = getConversation(hub, id);
  const room = roomState(conv);
  if (!conv || !room) return null;
  if (room.status !== 'closed') {
    room.status = 'closed';
    room.closed_at = new Date().toISOString();
    room.outcome = String(opts.outcome || '').trim() || '';
    room.artifact = String(opts.artifact || '').trim() || '';
    saveConversation(hub, conv);
    logEvent(hub, {
      event: 'room_close',
      conversation_id: conv.id,
      outcome: room.outcome,
      artifact: room.artifact,
    });
  }
  return conv;
}

module.exports = {
  ALL_ROOM_KINDS,
  DEFAULT_ROUND_BUDGET,
  MAX_ROOM_PARTICIPANTS,
  ROOM_BROADCAST_KINDS,
  ROOM_CHAIR_KINDS,
  ROOM_CHARTER,
  ROOM_DIRECT_KINDS,
  ROOM_HUB_KINDS,
  ROOM_KINDS,
  ROOM_RECIPIENT,
  closeRoom,
  getRoom,
  normalizeParticipants,
  openRoom,
  roomCharter,
  roomOpenBody,
  roomState,
};
