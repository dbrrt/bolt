import Fastify from 'fastify';

const PLAINTEXT_BODY = 'Hello, World!';
const args = process.argv.slice(2);
let address = '127.0.0.1';
let port = 8081;
let http2 = false;

for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--address') {
    address = args[++i];
  } else if (args[i] === '--port') {
    port = Number(args[++i]);
  } else if (args[i] === '--http2') {
    http2 = true;
  }
}

const opts = { logger: false, http2 };
if (http2) opts.http2SessionTimeout = 600000;
const app = Fastify(opts);

app.get('/plaintext', (_req, reply) => {
  reply.header('content-type', 'text/plain; charset=utf-8').send(PLAINTEXT_BODY);
});

app.get('/document', (_req, reply) => {
  reply.header('content-type', 'application/json').send({ message: PLAINTEXT_BODY });
});

await app.listen({ host: address, port });
console.log(`fastify benchmark server on http://${address}:${port}/${http2 ? ' (http2)' : ''}`);
