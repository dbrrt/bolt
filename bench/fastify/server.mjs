import Fastify from 'fastify';

const PLAINTEXT_BODY = 'Hello, World!';
const args = process.argv.slice(2);
let address = '127.0.0.1';
let port = 8081;

for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--address') {
    address = args[++i];
  } else if (args[i] === '--port') {
    port = Number(args[++i]);
  }
}

const app = Fastify({ logger: false });

app.get('/plaintext', (_req, reply) => {
  reply.header('content-type', 'text/plain; charset=utf-8').send(PLAINTEXT_BODY);
});

app.get('/document', (_req, reply) => {
  reply.header('content-type', 'application/json').send({ message: PLAINTEXT_BODY });
});

await app.listen({ host: address, port });
console.log(`fastify benchmark server on http://${address}:${port}/`);
