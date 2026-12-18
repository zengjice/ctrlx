import { test } from 'node:test';
import assert from 'node:assert/strict';
import { Bridge, card, inbound, deliveryFailure, type Command } from './channel.js';
import { createLarkChannel, type LarkChannelOptions, type NormalizedMessage } from '@larksuite/channel';

const message = (overrides: Partial<NormalizedMessage> = {}): NormalizedMessage => ({
  messageId: 'om_1', chatId: 'oc_1', chatType: 'p2p', senderId: 'ou_owner', senderType: 'user',
  content: 'expanded quotation must not be submitted', rawContentType: 'text', resources: [],
  mentions: [], mentionAll: false, mentionedBot: false, createTime: Date.now(),
  raw: { sender: { sender_id: { open_id: 'ou_owner' } }, message: { content: JSON.stringify({ text: 'original text' }) } },
  ...overrides,
});

test('inbound requires human p2p and verified open_id, preserves original text', () => {
  assert.equal(inbound(message())?.text, 'original text');
  for (const change of [{ chatType: 'group' as const }, { senderType: undefined }, { senderType: 'bot' }, { raw: undefined }, { senderId: 'user_id' }]) {
    assert.equal(inbound(message(change)), undefined);
  }
  assert.equal(inbound(message({ replyToMessageId: 'om_original' }))?.replyToMessageId, 'om_original');
});

test('card uses plain text fields for arbitrary model output', () => {
  const text = '<at id=all>everyone</at> [link](file:///secret)';
  assert.deepEqual(card(text).elements, [{ tag: 'div', text: { tag: 'plain_text', content: text } }]);
});

function fixture(realUpdate = false) {
  let options: LarkChannelOptions | undefined;
  const handlers = new Map<string, Function>();
  const events: Record<string, unknown>[] = [];
  const sent: unknown[][] = [];
  const updated: unknown[][] = [];
  let failure: unknown;
  let updateFailure: unknown;
  const sdk = {
    rawClient: { im: { v1: { message: { async reply() {}, async create() {}, async patch() {} } } } },
    on(name: string, fn: Function) { handlers.set(name, fn); return () => {}; },
    async connect() {}, async disconnect() {},
    async send(...args: unknown[]) { sent.push(args); if (failure) throw failure; return { messageId: 'om_card' }; },
    async updateCard(...args: unknown[]) { updated.push(args); if (updateFailure ?? failure) throw updateFailure ?? failure; },
  };
  const bridge = new Bridge(event => events.push(event as Record<string, unknown>), {
    create: ((opts: LarkChannelOptions) => {
      options = opts;
      if (!realUpdate) return sdk;
      const actual = createLarkChannel(opts);
      actual.connect = sdk.connect; actual.disconnect = sdk.disconnect; actual.send = sdk.send;
      actual.rawClient.im.v1.message.patch = async (...args: unknown[]) => {
        updated.push(args);
        if (updateFailure ?? failure) throw updateFailure ?? failure;
        return {};
      };
      return actual;
    }) as never,
    register: (() => Promise.reject(new Error('unused'))) as never,
  });
  const command = (partial: Partial<Command> = {}): Command => ({ version: 1, generation: 'binding', type: 'connect', appID: 'cli_test', appSecret: 'secret', ownerID: 'ou_owner', chatID: 'oc_1', ...partial });
  return { bridge, handlers, events, sent, updated, command, options: () => options, fail: (e: unknown) => { failure = e; }, failUpdate: (e: unknown) => { updateFailure = e; } };
}

test('connection disables aggregation and blocks group, other owner and old connections', async () => {
  const f = fixture();
  await f.bridge.command(f.command());
  assert.equal(f.options()?.safety?.chatQueue?.mergeWhileBusy, false);
  assert.equal(f.options()?.safety?.batch?.text?.maxMessages, 1);
  assert.deepEqual(f.options()?.policy?.dmAllowlist, ['ou_owner']);
  const handle = f.handlers.get('message')!;
  handle(message()); handle(message({ chatId: 'oc_other' })); handle(message({ senderType: 'bot' }));
  assert.equal(f.events.filter(e => e.type === 'inbound').length, 1);
  await f.bridge.close();
  handle(message());
  assert.equal(f.events.filter(e => e.type === 'inbound').length, 1);
});

test('one card is created and newer updates are serialized, unknown send is not retried', async () => {
  const f = fixture();
  await f.bridge.command(f.command());
  const deliver = f.command({ type: 'deliver', replyTo: 'om_1', text: 'accepted', deliveryID: 'request', revision: 1 });
  await f.bridge.command(deliver);
  assert.equal(f.sent.length, 1);
  await f.bridge.command(deliver);
  await f.bridge.command({ ...deliver, cardID: 'om_card', revision: 2, text: 'completed', final: true });
  assert.equal(f.updated.length, 1);
  await f.bridge.command({ ...deliver, generation: 'old', revision: 10 });
  assert.equal(f.sent.length, 1);
  f.fail(new Error('lost acknowledgement'));
  await f.bridge.command({ ...deliver, deliveryID: 'uncertain', revision: 1 });
  assert.equal(f.sent.length, 2);
  assert.equal(f.events.at(-1)?.status, 'unknown');
});

test('plain text fallback is used only for definitive card errors', async () => {
  const f = fixture();
  await f.bridge.command(f.command());
  f.fail({ code: 'permission_denied' });
  await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_1', text: 'running', deliveryID: 'request', revision: 1 }));
  assert.equal(f.sent.length, 1);
  assert.equal(f.events.at(-1)?.textOnly, true);
  assert.equal(f.events.at(-1)?.status, 'ok');
  f.fail(undefined);
  await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_1', text: 'done', deliveryID: 'request', revision: 2, textOnly: true, final: true }));
  assert.deepEqual(f.sent.at(-1)?.[1], { text: 'done' });
});

for (const status of [400, 403]) {
  test('SDK raw HTTP ' + status + ' on card update falls back to final text', async () => {
    const f = fixture(true);
    await f.bridge.command(f.command());
    f.failUpdate({ response: { status, data: { msg: 'offline rejection' } } });
    await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_1', cardID: 'om_card', text: 'done', deliveryID: 'request', revision: 1, final: true }));
    assert.equal(f.updated.length, 1);
    assert.equal(f.sent.length, 1);
    assert.deepEqual(f.sent[0][1], { text: 'done' });
    assert.equal(f.events.at(-1)?.status, 'ok');
    assert.equal(f.events.at(-1)?.deliveryKind, 'textCreate');
    assert.equal(f.events.at(-1)?.textOnly, true);
  });
}

test('unknown text acknowledgement reports text creation even with an existing card', async () => {
  for (const textOnly of [false, true]) {
    const f = fixture(true);
    await f.bridge.command(f.command());
    f.failUpdate({ response: { status: 403 } });
    f.fail(new Error('text acknowledgement lost'));
    const command = f.command({ type: 'deliver', replyTo: 'om_1', cardID: 'om_card', text: 'done', deliveryID: 'request', revision: 1, final: true, textOnly });
    await f.bridge.command(command);
    await f.bridge.command(command);
    assert.equal(f.sent.length, 1);
    assert.equal(f.events.at(-1)?.status, 'unknown');
    assert.equal(f.events.at(-1)?.deliveryKind, 'textCreate');
    assert.equal(f.events.at(-1)?.textOnly, true);
  }
});

test('SDK raw HTTP 429 preserves Retry-After and does not fall back', async () => {
  const f = fixture(true);
  await f.bridge.command(f.command());
  f.failUpdate({ response: { status: 429, headers: { 'retry-after': '12' } } });
  await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_1', cardID: 'om_card', text: 'done', deliveryID: 'request', revision: 1, final: true }));
  assert.equal(f.sent.length, 0);
  assert.equal(f.events.at(-1)?.status, 'rate_limited');
  assert.equal(f.events.at(-1)?.deliveryKind, 'cardUpdate');
  assert.equal(f.events.at(-1)?.retryAfter, 12);
});

test('rate-limit business codes take precedence over SDK wrappers and HTTP 400', () => {
  for (const code of [99991400, 230020]) {
    const raw = { response: { status: 400, data: { code }, headers: { 'retry-after': '9' } } };
    assert.deepEqual(deliveryFailure(raw), { code: 'rate_limited', retryAfter: 9 });
    assert.deepEqual(deliveryFailure({ code: 'permission_denied', cause: raw }), { code: 'rate_limited', retryAfter: 9 });
  }
});

function realSender(failure?: unknown, returnFailure = false) {
  const events: Record<string, unknown>[] = [];
  const calls: { kind: string; content: string }[] = [];
  const bridge = new Bridge(event => events.push(event as Record<string, unknown>), {
    create: opts => {
      const sdk = createLarkChannel(opts);
      sdk.connect = async () => {};
      sdk.disconnect = async () => {};
      sdk.rawClient.im.v1.message.reply = async args => {
        assert.ok(args);
        calls.push({ kind: 'reply', content: args.data.content });
        if (failure) {
          if (returnFailure) return failure as never;
          throw failure;
        }
        return { data: { message_id: 'om_card' } };
      };
      sdk.rawClient.im.v1.message.create = async args => {
        assert.ok(args);
        calls.push({ kind: 'create', content: args.data.content });
        return { data: { message_id: 'om_created' } };
      };
      return sdk;
    },
    register: (() => Promise.reject(new Error('unused'))) as never,
  });
  const command = (partial: Partial<Command> = {}): Command => ({
    version: 1, generation: 'binding', type: 'connect', appID: 'cli_test', appSecret: 'secret', ownerID: 'ou_owner', chatID: 'oc_1', ...partial,
  });
  return { bridge, events, calls, command };
}

test('real SDK card and text sends cannot turn a rate-limited reply into create', async () => {
  for (const code of [230020, 99991400]) {
    for (const textOnly of [false, true]) {
      for (const returnFailure of [false, true]) {
        const raw = returnFailure ? { code, msg: 'offline rate limit' }
          : { response: { status: 429, data: { code }, headers: { 'retry-after': '30' } } };
        const f = realSender(raw, returnFailure);
        await f.bridge.command(f.command());
        await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_source', text: 'done', deliveryID: 'request', revision: 1, final: true, textOnly }));
        assert.deepEqual(f.calls.map(c => c.kind), ['reply']);
        assert.equal(f.events.at(-1)?.status, 'rate_limited');
        assert.equal(f.events.at(-1)?.retryAfter, returnFailure ? undefined : 30);
        await f.bridge.close();
      }
    }
  }
});

test('real SDK preserves normal replies and withdrawn-target fallback', async () => {
  for (const withdrawn of [false, true]) {
    const f = realSender(withdrawn ? { response: { status: 400, data: { code: 230011 } } } : undefined);
    await f.bridge.command(f.command());
    await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_source', text: 'done', deliveryID: 'request', revision: 1, final: true }));
    assert.deepEqual(f.calls.map(c => c.kind), withdrawn ? ['reply', 'create'] : ['reply']);
    assert.equal(f.events.at(-1)?.status, 'ok');
    await f.bridge.close();
  }
});

test('bounded final previews use one real SDK text send including the footer', async () => {
  const suffix = '\n\n（内容已截断，请在 CtrlX 查看完整回复。）';
  for (const character of ['x', '中', '👩🏽‍💻']) {
    const text = character.repeat(Math.floor((20_000 - Buffer.byteLength(suffix)) / Buffer.byteLength(character))) + suffix;
    const f = realSender();
    await f.bridge.command(f.command());
    await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_source', text, deliveryID: 'request', revision: 1, final: true, textOnly: true }));
    assert.equal(f.calls.length, 1);
    assert.equal(JSON.parse(f.calls[0].content).text, text);
    assert.equal(f.events.at(-1)?.status, 'ok');
    await f.bridge.close();
  }
});

test('non-final card rejection switches mode without creating text', async () => {
  const f = fixture(true);
  await f.bridge.command(f.command());
  f.failUpdate({ response: { status: 403 } });
  await f.bridge.command(f.command({ type: 'deliver', replyTo: 'om_1', cardID: 'om_card', text: 'running', deliveryID: 'request', revision: 1, final: false }));
  assert.equal(f.updated.length, 1);
  assert.equal(f.sent.length, 0);
  assert.equal(f.events.at(-1)?.status, 'ok');
  assert.equal(f.events.at(-1)?.textOnly, true);
});
