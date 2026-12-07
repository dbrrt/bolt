import http2 from 'node:http2';

const message = Buffer.concat([Buffer.from([0, 0, 0, 0, 13]), Buffer.from('Hello, World!')]);
const args = process.argv.slice(2);
let address = '127.0.0.1';
let port = 18095;

for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--address') address = args[++i];
  else if (args[i] === '--port') port = Number(args[++i]);
}

const server = http2.createServer();
server.on('session', (session) => {
  session.on('error', () => {});
});
server.on('stream', (stream, headers) => {
  stream.on('error', () => {});
  if (headers[':method'] !== 'POST' || headers[':path'] !== '/Greeter/SayHello') {
    stream.respond({ ':status': 404 });
    stream.end();
    return;
  }
  stream.on('end', () => {
    stream.respond({
      ':status': 200,
      'content-type': 'application/grpc',
    }, { waitForTrailers: true });
    stream.on('wantTrailers', () => {
      stream.sendTrailers({ 'grpc-status': '0' });
    });
    stream.end(message);
  });
  stream.resume();
});

server.listen(port, address);
