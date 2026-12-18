import { createLarkChannel, registerApp, LarkChannelError, type LarkChannel, type NormalizedMessage } from '@larksuite/channel';

export interface Command {
  version: number;
  type: string;
  generation: string;
  appID?: string;
  appSecret?: string;
  ownerID?: string;
  chatID?: string;
  replyTo?: string;
  cardID?: string;
  text?: string;
  deliveryID?: string;
  revision?: number;
  final?: boolean;
  textOnly?: boolean;
}

export function inbound(msg: NormalizedMessage) {
  // senderId can fall back to a user_id or union_id. Require app-scoped open_id evidence.
  const raw = msg.raw as { sender?: { sender_id?: { open_id?: string } } } | undefined;
  const openID = raw?.sender?.sender_id?.open_id;
  if (msg.chatType !== 'p2p' || msg.senderType !== 'user' || !openID?.startsWith('ou_') || openID !== msg.senderId) return;
  let text = '';
  if (msg.rawContentType === 'text') {
    // Use only this message's original text. The normalized content can contain quoted history.
    const event = msg.raw as { message?: { content?: string } };
    try {
      const content: unknown = JSON.parse(event.message?.content ?? '');
      if (typeof content === 'object' && content !== null && 'text' in content && typeof content.text === 'string') text = content.text;
    } catch { return; }
  }
  return {
    messageId: msg.messageId, chatId: msg.chatId, chatType: msg.chatType,
    senderId: openID, senderType: msg.senderType, createTime: msg.createTime,
    text, rawContentType: msg.rawContentType, hasResources: msg.resources.length > 0,
    replyToMessageId: msg.replyToMessageId,
  };
}

export function card(text: string) {
  return {
    config: { wide_screen_mode: true, update_multi: true },
    header: { title: { tag: 'plain_text', content: 'CtrlX · Orbie' } },
    elements: [{ tag: 'div', text: { tag: 'plain_text', content: text } }],
  };
}

export function deliveryFailure(error: unknown) {
  type Failure = { code?: string | number; data?: { code?: number }; status?: number; response?: { status?: number; data?: { code?: number }; headers?: Record<string, unknown> }; cause?: Failure };
  const failure = error as Failure | undefined;
  const raw = failure?.response ? failure : failure?.cause ?? failure;
  const status = raw?.response?.status ?? raw?.status;
  const businessCode = raw?.response?.data?.code ?? raw?.data?.code ?? (typeof raw?.code === 'number' ? raw.code : undefined);
  let code = typeof failure?.code === 'string' ? failure.code : 'unknown';
  if (status === 429 || businessCode === 99991400 || businessCode === 230020) code = 'rate_limited';
  else if (status === 401 || status === 403) code = 'permission_denied';
  else if ([230011, 230017].includes(businessCode ?? -1) || status === 404) code = 'target_revoked';
  else if (status === 400 || businessCode === 230001 || businessCode === 230002) code = 'format_error';
  const header = raw?.response?.headers?.['retry-after'];
  let retryAfter: number | undefined;
  if (typeof header === 'string' || typeof header === 'number') {
    const numeric = Number(header);
    const seconds = Number.isFinite(numeric) ? numeric : (Date.parse(String(header)) - Date.now()) / 1000;
    if (Number.isFinite(seconds)) retryAfter = Math.max(0, seconds);
  }
  return { code, retryAfter };
}

// SDK 0.7.1 classifies 230020 as a revoked reply target and retries with create.
// Normalize at the public API boundary, before its outbound fallback sees the error.
function normalizeOutboundRateLimits(channel: LarkChannel) {
  async function send<T>(operation: () => Promise<T>): Promise<T> {
    let response: T;
    try { response = await operation(); }
    catch (error) {
      if (deliveryFailure(error).code === 'rate_limited') {
        throw new LarkChannelError('rate_limited', 'Feishu rate limit', { cause: error });
      }
      throw error;
    }
    if (deliveryFailure(response).code === 'rate_limited') {
      throw new LarkChannelError('rate_limited', 'Feishu rate limit', { cause: response });
    }
    return response;
  }
  const api = channel.rawClient.im.v1.message;
  const reply = api.reply.bind(api), create = api.create.bind(api), patch = api.patch.bind(api);
  api.reply = (...args) => send(() => reply(...args));
  api.create = (...args) => send(() => create(...args));
  api.patch = (...args) => send(() => patch(...args));
}

type Channel = Pick<LarkChannel, 'connect' | 'disconnect' | 'on' | 'send' | 'updateCard'>;
type Dependencies = { create: typeof createLarkChannel; register: typeof registerApp };
export class Bridge {
  private channel?: Channel;
  private generation = '';
  private owner?: string;
  private chat?: string;
  private registration?: AbortController;
  private revisions = new Map<string, number>();
  constructor(private emit: (event: object) => void, private deps: Dependencies = { create: createLarkChannel, register: registerApp }) {}
  private event(type: string, data: object = {}) {
    this.emit({ version: 1, type, generation: this.generation, ...data });
  }
  async close() {
    this.registration?.abort();
    this.registration = undefined;
    const channel = this.channel;
    this.channel = undefined;
    this.generation = '';
    this.revisions.clear();
    await channel?.disconnect();
  }
  async command(cmd: Command) {
    if (cmd.version !== 1 || typeof cmd.generation !== 'string') throw new Error('protocol');
    if (cmd.type === 'connect' || cmd.type === 'register') {
      await this.close();
      this.generation = cmd.generation;
      if (cmd.type === 'register') {
        this.registration = new AbortController();
        const generation = this.generation;
        const registration = this.registration;
        void this.deps.register({
          signal: registration.signal,
          onQRCodeReady: info => { if (this.generation === generation) this.event('qr', { url: info.url, expiresIn: info.expireIn }); },
        }).then(result => {
          if (this.generation === generation) this.event('registered', { appID: result.client_id, appSecret: result.client_secret });
        }).catch(() => {
          if (this.generation === generation) this.event('connection', { status: 'error' });
        });
        return;
      }
      if (!cmd.appID?.startsWith('cli_') || !cmd.appSecret) throw new Error('credentials');
      this.owner = cmd.ownerID;
      this.chat = cmd.chatID;
      const generation = this.generation;
      const channel = this.deps.create({
        appId: cmd.appID, appSecret: cmd.appSecret, transport: 'websocket',
        includeRawEvent: true,
        policy: { dmMode: this.owner ? 'allowlist' : 'open', dmAllowlist: this.owner ? [this.owner] : [] },
        safety: { chatQueue: { enabled: true, mergeWhileBusy: false }, batch: { text: { maxMessages: 1, delayMs: 0 } }, staleMessageWindowMs: 300_000 },
        outbound: { retry: { maxAttempts: 1 }, textChunkLimit: 20_000 },
        logger: { trace() {}, debug() {}, info() {}, warn() {}, error() {} },
      });
      normalizeOutboundRateLimits(channel);
      this.channel = channel;
      channel.on('message', msg => {
        if (this.generation !== generation) return;
        const message = inbound(msg);
        if (!message || (this.owner && (message.senderId !== this.owner || message.chatId !== this.chat))) return;
        if (!this.owner && !message.text.startsWith('/pair ')) return;
        this.event('inbound', { inbound: message });
      });
      for (const name of ['reconnecting', 'reconnected', 'error'] as const) {
        channel.on(name, () => {
          if (this.generation === generation) this.event('connection', { status: name === 'reconnected' ? 'connected' : name });
        });
      }
      await channel.connect();
      this.event('connection', { status: 'connected' });
      return;
    }
    if (cmd.generation !== this.generation) return;
    if (cmd.type === 'disconnect') { await this.close(); return; }
    if (cmd.type !== 'deliver' || !this.channel || !this.owner || this.chat !== cmd.chatID
      || !cmd.replyTo?.startsWith('om_') || typeof cmd.text !== 'string'
      || Buffer.byteLength(cmd.text) > 20_000 || !cmd.deliveryID || !Number.isSafeInteger(cmd.revision)) return;
    const revision = cmd.revision!;
    if ((this.revisions.get(cmd.deliveryID) ?? -1) >= revision) return;
    this.revisions.set(cmd.deliveryID, revision);
    const channel = this.channel;
    let cardID = cmd.cardID;
    let textOnly = cmd.textOnly === true;
    let deliveryKind = textOnly ? 'textCreate' : cardID ? 'cardUpdate' : 'cardCreate';
    const result = (status: string, retryAfter?: number) => this.event('deliveryResult', {
      deliveryID: cmd.deliveryID, revision, status, cardID, textOnly, deliveryKind, retryAfter,
    });
    const sendText = async () => {
      textOnly = true;
      deliveryKind = 'textCreate';
      if (cmd.final) await channel.send(cmd.chatID!, { text: cmd.text! }, { replyTo: cmd.replyTo });
    };
    try {
      if (textOnly) await sendText();
      else if (cardID) await channel.updateCard(cardID, card(cmd.text));
      else cardID = (await channel.send(cmd.chatID!, { card: card(cmd.text) }, { replyTo: cmd.replyTo })).messageId;
      result('ok');
    } catch (error) {
      let failure = deliveryFailure(error);
      if (!textOnly && (failure.code === 'format_error' || failure.code === 'permission_denied')) {
        try {
          await sendText();
          result('ok');
          return;
        } catch (fallbackError) { failure = deliveryFailure(fallbackError); }
      }
      // A failed text POST may already have succeeded. Report its actual kind even after fallback.
      result(failure.code === 'rate_limited' ? 'rate_limited' : 'unknown', failure.retryAfter);
    }
  }
}
