import { Bridge, type Command } from './channel.js';
// The SDK also uses console internally. stdout is reserved for the Host protocol.
console.log = console.info = console.warn = console.error = console.debug = () => {};
const bridge = new Bridge(event => process.stdout.write(JSON.stringify(event) + '\n'));
let buffer = Buffer.alloc(0);
let queue = Promise.resolve();
let queued = 0;
process.stdin.on('data', (chunk: Buffer) => {
  buffer = Buffer.concat([buffer, chunk]);
  if (buffer.length > 1_048_576) process.exit(1);
  let end: number;
  while ((end = buffer.indexOf(10)) !== -1) {
    const line = buffer.subarray(0, end).toString('utf8');
    buffer = buffer.subarray(end + 1);
    if (++queued > 128) process.exit(1);
    queue = queue.then(async () => {
      try { await bridge.command(JSON.parse(line) as Command); }
      catch { process.exitCode = 1; await bridge.close(); process.exit(1); }
      finally { queued--; }
    });
  }
});
process.stdin.on('end', () => { void bridge.close().finally(() => process.exit()); });
process.on('SIGTERM', () => { void bridge.close().finally(() => process.exit()); });
