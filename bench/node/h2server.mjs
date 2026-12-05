import http2 from 'node:http2';

const PLAINTEXT_BODY = 'Hello, World!';
const args = process.argv.slice(2);
let address = '127.0.0.1';
let port = 8085;

for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--address') {
    address = args[++i];
  } else if (args[i] === '--port') {
    port = Number(args[++i]);
  }
}

const server = http2.createServer();

server.on('stream', (stream, headers) => {
  const path = headers[':path'];
  if (path === '/plaintext') {
    stream.respond({
      ':status': 200,
      'content-type': 'text/plain; charset=utf-8',
    });
    stream.end(PLAINTEXT_BODY);
    return;
  }
  if (path === '/document') {
    const body = JSON.stringify({ message: PLAINTEXT_BODY });
    stream.respond({
      ':status': 200,
      'content-type': 'application/json',
    });
    stream.end(body);
    return;
  }
  stream.respond({ ':status': 404 });
  stream.end();
});

server.listen(port, address, () => {
  console.log(`node http2 benchmark server on http://${address}:${port}/`);
});
