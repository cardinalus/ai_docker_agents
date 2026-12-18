#!/usr/bin/env node
// agents/claude/plugins/speed-statusline.js — Claude Code statusLine command for
// the claude-agent-stack. Host-side analog of the pi speed-meter extension
// (agents/pi/plugins/extensions/speed-meter.ts): shows the generation speed
// (tok/s) of the LAST completed assistant response.
//
// install.sh wires this into ~/.claude/settings.json:
//   "statusLine": { "type": "command",
//                   "command": "node <stack>/agents/claude/plugins/speed-statusline.js",
//                   "padding": 0 }
//
// How it works:
//   - Claude Code invokes this script with a JSON payload on stdin after every
//     completed assistant message (there are NO live updates during streaming —
//     platform limitation, see code.claude.com/docs/en/statusline.md).
//   - The payload provides `cost.total_api_duration_ms` (cumulative API wait
//     time for the session) and `session_id`.
//   - Cumulative output tokens are computed from the session transcript
//     (transcript_path, .jsonl): every assistant entry carries
//     message.usage.output_tokens; entries are deduplicated by message.id
//     (the transcript may contain duplicate records of the same response).
//   - tok/s for the last response = Δtokens / Δapi_ms between two consecutive
//     invocations, persisted in a small per-session state file in tmpdir.
//
// The transcript format is officially internal and may change between Claude
// Code versions; if anything fails to parse, the script degrades gracefully
// to "model · dir" without speed. Never exits non-zero, never throws to the UI.

'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

function main() {
  let raw = '';
  // Synchronous stdin read: the statusLine payload is small and this script
  // must produce output before the renderer gives up on it.
  try {
    const fd = 0;
    const buf = Buffer.alloc(1 << 20);
    let bytes = 0;
    let n;
    while ((n = fs.readSync(fd, buf, bytes, buf.length - bytes)) > 0) {
      bytes += n;
      if (bytes === buf.length) break; // 1 MiB cap; payload is far smaller
    }
    raw = buf.slice(0, bytes).toString('utf8');
  } catch (_) {
    raw = '';
  }

  let payload = {};
  try {
    payload = JSON.parse(raw) || {};
  } catch (_) {
    payload = {};
  }

  const model =
    (payload.model && (payload.model.display_name || payload.model.id)) || 'claude';
  const dir = path.basename((payload.cwd || process.cwd()).replace(/\/+$/, '')) || '~';
  const sessionId = payload.session_id || 'default';
  const transcript = payload.transcript_path || '';
  const apiMs =
    payload.cost && typeof payload.cost.total_api_duration_ms === 'number'
      ? payload.cost.total_api_duration_ms
      : null;

  const stateFile = path.join(os.tmpdir(), `claude-speedline-${sessionId}.json`);

  let speedText = '';
  try {
    speedText = computeSpeed(transcript, stateFile, apiMs);
  } catch (_) {
    speedText = '';
  }

  // Keep context usage visible: a custom statusLine replaces the default bar.
  const cw = payload.context_window;
  const ctxText =
    cw && typeof cw.used_percentage === 'number'
      ? `ctx ${Math.round(cw.used_percentage)}%`
      : '';

  const parts = speedText ? [`⚡ ${speedText}`, model, dir] : [model, dir];
  if (ctxText) parts.push(ctxText);
  process.stdout.write(parts.join(' · '));
}

// Returns "42.3 tok/s" for the last response, or '' when not computable.
function computeSpeed(transcript, stateFile, apiMs) {
  if (!transcript || !fs.existsSync(transcript)) return '';
  if (apiMs === null) return '';

  const prev = readState(stateFile);
  const { tokens, offset, ids } = scanTranscript(transcript, prev);

  // Persist state for the next invocation.
  writeState(stateFile, { offset, ids, apiMs });

  if (!prev || prev.apiMs === null || prev.apiMs === undefined) return '';
  const dApi = apiMs - prev.apiMs;
  const dTok = tokens - prev.tokens;
  // Sanity window: skip while generation is implausibly short or fast.
  if (!(dApi >= 200) || !(dTok > 0)) return '';
  const tps = (dTok / dApi) * 1000;
  if (!(tps > 0) || tps > 2000) return '';
  return `${tps.toFixed(1)} tok/s`;
}

function readState(stateFile) {
  try {
    const s = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
    if (typeof s.offset === 'number' && typeof s.tokens === 'number') return s;
  } catch (_) {}
  return null;
}

function writeState(stateFile, state) {
  try {
    const tokens = Object.values(state.ids).reduce((a, b) => a + b, 0);
    fs.writeFileSync(stateFile, JSON.stringify({ ...state, tokens }), { mode: 0o600 });
  } catch (_) {}
}

// Incrementally scans the append-only transcript from the saved byte offset.
// Returns { tokens, offset, ids } where ids maps message.id -> output_tokens.
// Falls back to a full rescan when the offset is invalid (file recreated).
function scanTranscript(transcript, prev) {
  const stat = fs.statSync(transcript);
  let ids = prev && prev.ids && typeof prev.ids === 'object' ? { ...prev.ids } : {};
  let offset = prev && typeof prev.offset === 'number' ? prev.offset : 0;

  if (offset > stat.size) {
    // Transcript was recreated/truncated: full rescan.
    offset = 0;
    ids = {};
  }

  const fd = fs.openSync(transcript, 'r');
  try {
    const length = stat.size - offset;
    if (length > 0) {
      const buf = Buffer.alloc(length);
      fs.readSync(fd, buf, 0, length, offset);
      offset = stat.size;
      let text = buf.toString('utf8');
      // Drop a trailing partial line; resume from the last complete newline.
      const lastNl = text.lastIndexOf('\n');
      if (lastNl === -1) {
        // No complete line yet: do not advance the offset past the remainder.
        offset = stat.size - Buffer.byteLength(text, 'utf8');
        text = '';
      } else if (lastNl < text.length - 1) {
        offset -= Buffer.byteLength(text.slice(lastNl + 1), 'utf8');
        text = text.slice(0, lastNl + 1);
      }
      for (const line of text.split('\n')) {
        if (!line) continue;
        try {
          const j = JSON.parse(line);
          if (j.type !== 'assistant' || !j.message) continue;
          const id = j.message.id;
          const out = j.message.usage && j.message.usage.output_tokens;
          if (!id || typeof out !== 'number') continue;
          ids[id] = out; // later record wins (dedupe by message.id)
        } catch (_) {
          // Skip malformed line.
        }
      }
    }
  } finally {
    fs.closeSync(fd);
  }

  const tokens = Object.values(ids).reduce((a, b) => a + b, 0);
  return { tokens, offset, ids };
}

main();