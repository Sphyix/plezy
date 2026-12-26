import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, test } from 'node:test';

const KEY = 'test-access-key';
const PORT = 8791;
const BASE = `http://127.0.0.1:${PORT}`;
const room = (letter) => letter.repeat(43);
const peerId = (letter) => letter.repeat(22);

let relay;
let turn;
let turnStatus = 201;
let turnRequest;

before(async () => {
  turn = createServer((request, response) => {
    let body = '';
    request.on('data', (chunk) => (body += chunk));
    request.on('end', () => {
      turnRequest = { url: request.url, auth: request.headers.authorization, body: JSON.parse(body) };
      response.writeHead(turnStatus, { 'Content-Type': 'application/json' });
      response.end(JSON.stringify({ iceServers: [{ urls: ['turn:turn.test:3478'], username: 'u', credential: 'c' }] }));
    });
  }).listen(0, '127.0.0.1');
  await once(turn, 'listening');
  const vars = {
    ACCESS_KEY: KEY,
    TURN_KEY_ID: 'key-id',
    TURN_API_TOKEN: 'turn-token',
    TURN_API_BASE: `http://127.0.0.1:${turn.address().port}`,
  };
  // Detached, so that the runtime wrangler starts can be stopped with it.
  relay = spawn(
    'npx',
    ['wrangler', 'dev', '--port', String(PORT), '--ip', '127.0.0.1', '--persist-to', await mkdtemp(join(tmpdir(), 'watch-call-'))].concat(
      Object.entries(vars).flatMap(([name, value]) => ['--var', `${name}:${value}`]),
    ),
    { cwd: new URL('..', import.meta.url).pathname, detached: true, stdio: 'ignore', env: { ...process.env, CI: '1' } },
  );
  for (let attempt = 0; attempt < 100; attempt++) {
    if (await fetch(`${BASE}/health`).then((response) => response.ok, () => false)) return;
    await new Promise((resolve) => setTimeout(resolve, 300));
  }
  throw new Error('wrangler dev did not start');
});

after(() => {
  turn.close();
  process.kill(-relay.pid);
});

/** Connects and collects messages; `next(type)` waits for the next of a type. */
async function connect(roomId, id, { key = KEY, hello = true, call = null } = {}) {
  // Node's WebSocket takes headers as an extension of the standard.
  const ws = new WebSocket(`ws://127.0.0.1:${PORT}/v1/rooms/${roomId}?peer=${id}`, {
    headers: { Authorization: `Bearer ${key}` },
  });
  const inbox = [];
  const waiting = [];
  const closed = new Promise((resolve) => ws.addEventListener('close', (event) => resolve(event.code)));
  ws.addEventListener('message', (event) => {
    inbox.push(JSON.parse(event.data));
    waiting.splice(0).forEach((wake) => wake());
  });
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve);
    ws.addEventListener('error', reject);
  });
  const client = {
    closed,
    inbox,
    send: (message) => ws.send(JSON.stringify(message)),
    close: () => ws.close(1000),
    async next(type) {
      const deadline = Date.now() + 3000;
      while (Date.now() < deadline) {
        const index = inbox.findIndex((message) => message.t === type);
        if (index >= 0) return inbox.splice(index, 1)[0];
        await Promise.race([new Promise((wake) => waiting.push(wake)), new Promise((r) => setTimeout(r, 200))]);
      }
      throw new Error(`no ${type}; got ${JSON.stringify(inbox)}`);
    },
  };
  if (hello) {
    client.send({ t: 'hello', name: `name-${id[0]}`, state: { call, mic: true, cam: false } });
    client.peers = (await client.next('welcome')).peers;
  }
  return client;
}

test('refuses a wrong key and a malformed peer id', async () => {
  assert.equal(await (await connect(room('a'), peerId('a'), { key: 'wrong', hello: false })).closed, 4401);
  assert.equal(await (await connect(room('a'), 'short', { hello: false })).closed, 4400);
});

test('answers plain requests without opening a room', async () => {
  assert.equal((await fetch(`${BASE}/health`)).status, 200);
  assert.equal((await fetch(`${BASE}/v1/rooms/short`)).status, 404);
  assert.equal((await fetch(`${BASE}/v1/rooms/${room('a')}`)).status, 426);
});

test('introduces peers, passes signals and state, and reports who left', async () => {
  const anna = await connect(room('b'), peerId('a'), { call: 'call-1' });
  assert.deepEqual(anna.peers, []);
  const ben = await connect(room('b'), peerId('b'));
  assert.deepEqual(ben.peers, [
    { id: peerId('a'), name: 'name-a', state: { call: 'call-1', mic: true, cam: false } },
  ]);
  assert.equal((await anna.next('peer')).peer.id, peerId('b'));

  anna.send({ t: 'signal', to: peerId('b'), data: { sdp: 'offer' } });
  assert.deepEqual(await ben.next('signal'), { t: 'signal', from: peerId('a'), data: { sdp: 'offer' } });

  ben.send({ t: 'state', state: { call: 'call-2', mic: false, cam: true } });
  assert.deepEqual((await anna.next('peer')).peer.state, { call: 'call-2', mic: false, cam: true });

  ben.close();
  assert.deepEqual(await anna.next('left'), { t: 'left', id: peerId('b') });
});

test('keeps rooms apart', async () => {
  const anna = await connect(room('c'), peerId('a'));
  const other = await connect(room('d'), peerId('b'));
  assert.deepEqual(other.peers, []);
  other.send({ t: 'signal', to: peerId('a'), data: 1 });
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.deepEqual(anna.inbox, []);
});

test('a reconnect replaces the old socket without the peer seeming to leave', async () => {
  const anna = await connect(room('e'), peerId('a'));
  const ben = await connect(room('e'), peerId('b'));
  await anna.next('peer');
  await connect(room('e'), peerId('b'));
  assert.equal(await ben.closed, 4409);
  assert.equal((await anna.next('peer')).peer.id, peerId('b'));
  await new Promise((resolve) => setTimeout(resolve, 200));
  assert.deepEqual(anna.inbox, []);
});

test('a fifth peer finds the room full', async () => {
  for (const letter of 'abcd') await connect(room('f'), peerId(letter));
  assert.equal(await (await connect(room('f'), peerId('e'), { hello: false })).closed, 4403);
});

test('a malformed message closes the socket', async () => {
  const anna = await connect(room('g'), peerId('a'));
  anna.send(null);
  assert.equal(await anna.closed, 4400);
});

test('hands out TURN credentials, and STUN alone when TURN fails', async () => {
  const anna = await connect(room('h'), peerId('a'));
  anna.send({ t: 'ice' });
  assert.deepEqual((await anna.next('ice')).iceServers, [
    { urls: ['turn:turn.test:3478'], username: 'u', credential: 'c' },
  ]);
  assert.equal(turnRequest.url, '/v1/turn/keys/key-id/credentials/generate-ice-servers');
  assert.equal(turnRequest.auth, 'Bearer turn-token');
  assert.equal(turnRequest.body.ttl, 43200);

  turnStatus = 500;
  anna.send({ t: 'ice' });
  assert.deepEqual((await anna.next('ice')).iceServers, [{ urls: ['stun:stun.cloudflare.com:3478'] }]);
});
