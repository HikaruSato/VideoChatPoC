import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { test } from 'node:test';
import { WebSocket } from 'ws';
import { createSignalingServer } from '../dist/server.js';

const roomId = () => randomBytes(16).toString('hex');

async function fixture(t) {
  const server = createSignalingServer();
  server.http.listen(0, '127.0.0.1');
  await once(server.http, 'listening');
  const base = `http://127.0.0.1:${server.http.address().port}`;
  t.after(() => server.close());
  return {
    base,
    async client() {
      const socket = new WebSocket(`${base.replace('http', 'ws')}/ws`);
      const queue = [];
      let pending;
      socket.on('message', (data) => {
        const message = JSON.parse(data);
        if (pending) {
          const receive = pending;
          pending = undefined;
          receive(message);
        } else {
          queue.push(message);
        }
      });
      await once(socket, 'open');
      return {
        close: () => socket.terminate(),
        send: (message) => socket.send(JSON.stringify(message)),
        raw: (message) => socket.send(message),
        next: () => queue.length ? Promise.resolve(queue.shift()) :
          new Promise((resolve) => { pending = resolve; }),
      };
    },
  };
}

test('relays negotiation within a two-peer room and frees it on leave', { timeout: 5000 }, async (t) => {
  const f = await fixture(t);
  const id = roomId();
  const join = { type: 'join', roomId: id, mode: 'A' };
  const [a, b, third] = await Promise.all([f.client(), f.client(), f.client()]);
  a.send(join);
  assert.deepEqual(await a.next(), { type: 'joined' });
  b.send(join);
  assert.deepEqual(await b.next(), { type: 'joined' });
  const ready = await a.next();
  assert.equal(ready.role, 'caller');
  assert.deepEqual(await b.next(), { type: 'ready', role: 'callee', sessionId: ready.sessionId });

  third.send(join);
  assert.deepEqual(await third.next(), { type: 'error', code: 'room_full' });
  for (const [source, destination, message] of [
    [a, b, { type: 'offer', sdp: 'v=0\r\n' }],
    [a, b, { type: 'candidate', candidate: 'candidate:1 1 udp 1 192.0.2.1 5000 typ host', sdpMid: null, sdpMLineIndex: 0 }],
    [b, a, { type: 'answer', sdp: 'v=0\r\n' }],
  ]) {
    source.send(message);
    assert.deepEqual(await destination.next(), message);
  }
  a.send({ type: 'leave' });
  assert.deepEqual(await b.next(), { type: 'peer-left' });
  const rejoin = await f.client();
  rejoin.send(join);
  assert.deepEqual(await rejoin.next(), { type: 'joined' });
});

test('rejects invalid and mismatched joins and signals a dropped peer', { timeout: 5000 }, async (t) => {
  const f = await fixture(t);
  const [a, wrong, malformed] = await Promise.all([f.client(), f.client(), f.client()]);
  const join = { type: 'join', roomId: roomId(), mode: 'C' };
  a.send(join);
  assert.equal((await a.next()).type, 'joined');
  wrong.send({ ...join, mode: 'B' });
  assert.equal((await wrong.next()).code, 'mode_mismatch');
  malformed.send({ ...join, roomId: 'simple' });
  assert.equal((await malformed.next()).code, 'invalid_join');
  const b = await f.client();
  b.send(join);
  assert.equal((await b.next()).type, 'joined');
  assert.equal((await b.next()).type, 'ready');
  assert.equal((await a.next()).type, 'ready');
  b.close();
  assert.equal((await a.next()).type, 'peer-left');
});

test('validates messages and serves the browser client and health check', { timeout: 5000 }, async (t) => {
  const f = await fixture(t);
  const a = await f.client();
  a.raw('{');
  assert.equal((await a.next()).code, 'invalid_message');
  const b = await f.client();
  b.send({ type: 'offer', sdp: 'v=0' });
  assert.equal((await b.next()).code, 'not_joined');
  assert.deepEqual(await (await fetch(`${f.base}/healthz`)).json(), { status: 'ok' });
  assert.match(await (await fetch(f.base)).text(), /VideoChat PoC/);
  assert.equal((await fetch(`${f.base}/client.js`)).status, 200);
  assert.equal((await fetch(`${f.base}/private`)).status, 404);
});
