#!/usr/bin/env node
// PreToolUse hook: require confirmation for git commands, except `git status`.
let data = '';
process.stdin.on('data', (c) => (data += c));
process.stdin.on('end', () => {
  try {
    const input = JSON.parse(data);
    const cmd = (input.tool_input && input.tool_input.command) || '';
    const trimmed = cmd.trim();
    // Only intercept commands whose first token is `git` (optionally after env vars/sudo).
    const isGit = /^(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*(?:sudo\s+)?git\s/.test(trimmed);
    if (!isGit) process.exit(0);
    // Allow git status (with any flags/args) without prompting.
    if (/^git\s+(?:-{1,2}\S+\s+)*status\b/.test(trimmed)) process.exit(0);
    process.stdout.write(
      JSON.stringify({
        hookSpecificOutput: {
          hookEventName: 'PreToolUse',
          permissionDecision: 'ask',
          permissionDecisionReason: 'Git command requires user confirmation (git status is exempt)',
        },
      })
    );
  } catch {
    process.exit(0);
  }
});