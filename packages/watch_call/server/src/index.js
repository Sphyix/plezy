// Signalling for Watch Together calls: one Durable Object per room passes
// connection offers between the people in it, and hands out short-lived TURN
// credentials. Audio and video never pass through here.
import { DurableObject } from 'cloudflare:workers';

const MAX_PEERS = 4;
const MAX_MESSAGE_CHARS = 64 * 1024;
const TURN_TTL_SECONDS = 12 * 60 * 60;
const STUN = [{ urls: ['stun:stun.cloudflare.com:3478'] }];

// The client reads these; keep them in step with lib/src/signaling.dart.
const CLOSE = { unauthorized: 4401, badMessage: 4400, full: 4403, replaced: 4409 };

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === '/health') return new Response('ok');
    // The app derives the room's id from the room code and the access key, so
    // this server never sees the code.
    const room = url.pathname.match(/^\/v1\/rooms\/([A-Za-z0-9_-]{43})$/)?.[1];
    if (!room) return new Response('not found', { status: 404 });
    if (request.headers.get('Upgrade')?.toLowerCase() !== 'websocket') {
      return new Response('expected a WebSocket', { status: 426 });
    }
    if (!(await authorized(request, env.ACCESS_KEY))) return refuse(CLOSE.unauthorized, 'unauthorized');
    if (!/^[A-Za-z0-9_-]{16,64}$/.test(url.searchParams.get('peer') ?? '')) {
      return refuse(CLOSE.badMessage, 'bad peer id');
    }
    return env.ROOMS.get(env.ROOMS.idFromName(room)).fetch(request);
  },
};

/** An unset key admits nobody, so a half-configured deployment isn't open. */
async function authorized(request, key) {
  if (!key) return false;
  const digest = (text) => crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
  const [sent, expected] = await Promise.all([digest(request.headers.get('Authorization') ?? ''), digest(`Bearer ${key}`)]);
  return crypto.subtle.timingSafeEqual(sent, expected);
}

/** Accepts and closes at once: clients can read a close code, not an HTTP status. */
function refuse(code, reason) {
  const [client, server] = Object.values(new WebSocketPair());
  server.accept();
  server.close(code, reason);
  return new Response(null, { status: 101, webSocket: client });
}

export class Room extends DurableObject {
  async fetch(request) {
    const id = new URL(request.url).searchParams.get('peer');
    // A reconnect can arrive before the old socket is known to be dead.
    for (const old of this.ctx.getWebSockets(id)) {
      old.serializeAttachment({ id, replaced: true });
      close(old, CLOSE.replaced, 'replaced');
    }
    const others = this.ctx.getWebSockets().filter((ws) => !ws.deserializeAttachment()?.replaced);
    if (others.length >= MAX_PEERS) return refuse(CLOSE.full, 'room full');

    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server, [id]);
    server.serializeAttachment({ id });
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws, raw) {
    const self = ws.deserializeAttachment();
    if (self.replaced) return;
    const message = parse(raw);
    if (!message) return close(ws, CLOSE.badMessage, 'bad message');

    switch (message.t) {
      case 'hello': {
        const peer = { id: self.id, name: text(message.name, 64), state: callState(message.state) };
        ws.serializeAttachment(peer);
        send(ws, { t: 'welcome', peers: this.others(ws) });
        this.broadcast(ws, { t: 'peer', peer });
        break;
      }
      case 'state': {
        if (!self.state) return;
        const peer = { ...self, state: callState(message.state) };
        ws.serializeAttachment(peer);
        this.broadcast(ws, { t: 'peer', peer });
        break;
      }
      case 'signal': {
        if (!self.state || typeof message.to !== 'string') return;
        for (const target of this.ctx.getWebSockets(message.to)) {
          if (target.deserializeAttachment()?.state) send(target, { t: 'signal', from: self.id, data: message.data });
        }
        break;
      }
      case 'ice':
        send(ws, { t: 'ice', iceServers: await iceServers(this.env) });
        break;
    }
  }

  async webSocketClose(ws) {
    this.left(ws);
  }

  async webSocketError(ws) {
    this.left(ws);
  }

  left(ws) {
    const peer = ws.deserializeAttachment();
    if (peer?.replaced || !peer?.state) return;
    ws.serializeAttachment({ id: peer.id, replaced: true });
    this.broadcast(ws, { t: 'left', id: peer.id });
  }

  others(ws) {
    return this.ctx
      .getWebSockets()
      .filter((other) => other !== ws)
      .map((other) => other.deserializeAttachment())
      .filter((peer) => peer?.state);
  }

  broadcast(from, message) {
    for (const ws of this.ctx.getWebSockets()) {
      if (ws !== from && ws.deserializeAttachment()?.state) send(ws, message);
    }
  }
}

async function iceServers(env) {
  if (!env.TURN_KEY_ID || !env.TURN_API_TOKEN) return STUN;
  try {
    const response = await fetch(
      `${env.TURN_API_BASE ?? 'https://rtc.live.cloudflare.com'}/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`,
      {
        method: 'POST',
        headers: { Authorization: `Bearer ${env.TURN_API_TOKEN}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ ttl: TURN_TTL_SECONDS }),
        signal: AbortSignal.timeout(4000),
      },
    );
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const servers = [(await response.json()).iceServers].flat().filter(Boolean);
    if (servers.length === 0) throw new Error('no iceServers in the answer');
    return servers;
  } catch (error) {
    // Most calls connect directly, so one without TURN beats none.
    console.error('TURN credentials failed:', error.message);
    return STUN;
  }
}

function parse(raw) {
  if (typeof raw !== 'string' || raw.length > MAX_MESSAGE_CHARS) return null;
  try {
    const message = JSON.parse(raw);
    return message !== null && typeof message === 'object' ? message : null;
  } catch {
    return null;
  }
}

const text = (value, max) => (typeof value === 'string' ? value.slice(0, max) : '');

/** `call` names one stay in the call; null while only in the room. */
const callState = (state) => ({
  call: typeof state?.call === 'string' ? state.call.slice(0, 64) : null,
  mic: state?.mic === true,
  cam: state?.cam === true,
});

function send(ws, message) {
  try {
    ws.send(JSON.stringify(message));
  } catch {
    // Closing; webSocketClose follows.
  }
}

function close(ws, code, reason) {
  try {
    ws.close(code, reason);
  } catch {
    // Already closed.
  }
}
