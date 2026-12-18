#!/usr/bin/env node
// PreToolUse hook: require confirmation for SQL execution via docker exec.
// Direct SQL CLIs (sqlite3/psql/mysql/duckdb) are covered by permissions.ask
// in settings.json; this hook catches `docker exec ... psql/mysql/...` forms.
let data = '';
process.stdin.on('data', (c) => (data += c));
process.stdin.on('end', () => {
  try {
    const input = JSON.parse(data);
    const cmd = ((input.tool_input && input.tool_input.command) || '').trim();
    const isDockerExec = /(?:^|\s|&&|\|\||;)(?:sudo\s+)?docker(?:\s+-\S+)*\s+exec\s/.test(cmd)
      || /(?:^|\s|&&|\|\||;)(?:sudo\s+)?podman\s+exec\s/.test(cmd);
    if (!isDockerExec) process.exit(0);
    const hasSqlClient = /\b(psql|mysql|sqlite3|duckdb|clickhouse-client|mongosh|redis-cli)\b/.test(cmd);
    if (!hasSqlClient) process.exit(0);
    process.stdout.write(
      JSON.stringify({
        hookSpecificOutput: {
          hookEventName: 'PreToolUse',
          permissionDecision: 'ask',
          permissionDecisionReason: 'SQL execution via docker/podman exec requires user confirmation',
        },
      })
    );
  } catch {
    process.exit(0);
  }
});