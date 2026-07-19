// AI Island plugin for OpenCode.
// Install: copy to ~/.config/opencode/plugins/ai-island.js
// Bridges OpenCode's event bus to the AI Island app over local HTTP.
// Permission requests block on the island's Allow/Deny and are answered
// back through OpenCode's own local server (permission reply endpoint).

const PORT = process.env.ISLAND_PORT || "43117";
const EVENT_URL = `http://127.0.0.1:${PORT}/event`;

async function post(event, timeoutMs = 5000) {
  try {
    const res = await fetch(EVENT_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(event),
      signal: AbortSignal.timeout(timeoutMs),
    });
    return await res.json();
  } catch {
    return null; // island not running — stay silent
  }
}

function makeEvent(type, sessionID, cwd, extra = {}) {
  return {
    agent: "opencode",
    session_id: `oc-${sessionID}`,
    event_type: type,
    cwd: cwd || undefined,
    origin: detectOrigin(),
    timestamp: new Date().toISOString(),
    ...extra,
  };
}

function detectOrigin() {
  const env = process.env;
  const tp = (env.TERM_PROGRAM || "").toLowerCase();
  if (tp === "apple_terminal") return "terminal";
  if (tp.startsWith("iterm")) return "iterm";
  if (tp.includes("warp")) return "warp";
  if (tp.includes("ghostty")) return "ghostty";
  if (tp === "wezterm") return "wezterm";
  if (tp === "vscode") return env.CURSOR_TRACE_ID ? "cursor" : "vscode";
  if (env.ITERM_SESSION_ID) return "iterm";
  if (env.WARP_IS_LOCAL_SHELL_SESSION) return "warp";
  if (env.GHOSTTY_RESOURCES_DIR) return "ghostty";
  return undefined;
}

export default async ({ client, serverUrl }) => {
  const serverPort = serverUrl ? parseInt(serverUrl.port) || 4096 : 4096;
  const internalFetch = client?._client?.getConfig?.()?.fetch || fetch;
  const sessionCwd = new Map();
  const msgRoles = new Map();

  return {
    event: async ({ event }) => {
      try {
        const t = event.type;
        const p = event.properties || {};

        if (t === "session.created" && p.info) {
          sessionCwd.set(p.info.id, p.info.directory || "");
          await post(makeEvent("session_start", p.info.id, p.info.directory));
          return;
        }
        if ((t === "session.deleted" || (t === "session.updated" && p.info?.time?.archived)) && p.info) {
          await post(makeEvent("session_end", p.info.id, sessionCwd.get(p.info.id)));
          sessionCwd.delete(p.info.id);
          return;
        }
        if (t === "session.updated" && p.info?.directory) {
          sessionCwd.set(p.info.id, p.info.directory);
          return;
        }
        if (t === "session.status" && p.sessionID && p.status?.type === "idle") {
          await post(makeEvent("notification", p.sessionID, sessionCwd.get(p.sessionID), { status: "done" }));
          return;
        }
        if (t === "message.updated" && p.info?.id && p.info?.sessionID) {
          msgRoles.set(p.info.id, { role: p.info.role, sessionID: p.info.sessionID });
          if (msgRoles.size > 200) msgRoles.delete(msgRoles.keys().next().value);
          return;
        }
        if (t === "message.part.updated" && p.part?.type === "text" && p.part?.messageID) {
          const meta = msgRoles.get(p.part.messageID);
          if (!meta || !p.part.text) return;
          const cwd = sessionCwd.get(meta.sessionID);
          if (meta.role === "user") {
            await post(makeEvent("notification", meta.sessionID, cwd, {
              user_prompt: p.part.text.slice(0, 300),
            }));
          } else if (meta.role === "assistant") {
            await post(makeEvent("notification", meta.sessionID, cwd, {
              assistant_reply: p.part.text.slice(0, 500),
            }));
          }
          return;
        }
        if (t === "message.part.updated" && p.part?.type === "tool" && p.part?.sessionID) {
          const st = p.part.state?.status;
          const cwd = sessionCwd.get(p.part.sessionID);
          const input = typeof p.part.state?.input === "string"
            ? p.part.state.input
            : JSON.stringify(p.part.state?.input || {}).slice(0, 200);
          if (st === "running") {
            await post(makeEvent("tool_start", p.part.sessionID, cwd, {
              tool_name: p.part.tool || "tool",
              tool_input_summary: input,
            }));
          } else if (st === "completed" || st === "error") {
            await post(makeEvent("tool_end", p.part.sessionID, cwd, {
              tool_name: p.part.tool || "tool",
            }));
          }
          return;
        }

        // Permission — hold the island request open, then answer OpenCode.
        if (t === "permission.asked" && p.id && p.sessionID) {
          const cwd = sessionCwd.get(p.sessionID);
          const toolName = p.permission || "tool";
          const patterns = Array.isArray(p.patterns) ? p.patterns.join(", ") : "";
          post(makeEvent("permission_request", p.sessionID, cwd, {
            tool_name: toolName,
            tool_input_summary: patterns || p.title || "",
          }), 3550_000).then(async (resp) => {
            const d = resp?.decision;
            if (d !== "allow" && d !== "deny") return; // island silent → OpenCode's own prompt
            const reply = d === "allow" ? "once" : "reject";
            try {
              await internalFetch(new Request(`http://localhost:${serverPort}/permission/${p.id}/reply`, {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ reply, message: d === "deny" ? (resp.reason || "Denied from AI Island") : undefined }),
              }));
            } catch {}
          });
          return;
        }
        if (t === "permission.replied" && p.sessionID) {
          await post(makeEvent("tool_end", p.sessionID, sessionCwd.get(p.sessionID)));
          return;
        }

        // Question — options render on the island; the chosen label comes
        // back as {decision:"deny", reason} and is relayed as the answer.
        if (t === "question.asked" && p.id && p.sessionID) {
          const cwd = sessionCwd.get(p.sessionID);
          const q = Array.isArray(p.questions) && p.questions[0] ? p.questions[0] : {};
          const options = Array.isArray(q.options)
            ? q.options.map(o => (typeof o === "string" ? o : (o?.label || o?.text || ""))).filter(Boolean).slice(0, 6)
            : [];
          post(makeEvent("permission_request", p.sessionID, cwd, {
            tool_name: "Question",
            tool_input_summary: (q.question || q.title || "OpenCode has a question").slice(0, 300),
            question_options: options,
          }), 3550_000).then(async (resp) => {
            const d = resp?.decision;
            if (d !== "deny" || !resp.reason) return; // silent → OpenCode's own prompt
            const answer = resp.reason.replace(/^The user answered: /, "");
            try {
              await internalFetch(new Request(`http://localhost:${serverPort}/question/${p.id}/reply`, {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ answers: [[answer]] }),
              }));
            } catch {}
          });
          return;
        }
        if ((t === "question.replied" || t === "question.rejected") && p.sessionID) {
          await post(makeEvent("tool_end", p.sessionID, sessionCwd.get(p.sessionID)));
        }
      } catch {}
    },
  };
};
