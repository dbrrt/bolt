import grpc from '@grpc/grpc-js';

const message = Buffer.from('Hello, World!');
const args = process.argv.slice(2);
let address = '127.0.0.1';
let port = 18095;

for (let i = 0; i < args.length; i += 1) {
  if (args[i] === '--address') address = args[++i];
  else if (args[i] === '--port') port = Number(args[++i]);
}

const sayHello = {
  path: '/Greeter/SayHello',
  requestStream: false,
  responseStream: false,
  requestSerialize: (value) => value,
  requestDeserialize: (bytes) => bytes,
  responseSerialize: (value) => value,
  responseDeserialize: (bytes) => bytes,
};

const server = new grpc.Server();
server.addService({ sayHello }, {
  sayHello(_call, callback) {
    callback(null, message);
  },
});

server.bindAsync(`${address}:${port}`, grpc.ServerCredentials.createInsecure(), (err) => {
  if (err) process.exit(1);
});
