"""Cleartext unary gRPC server using grpcio.

The message is the raw bytes Hello, World!. This is not a ranking claim.
"""

import argparse
from concurrent import futures

import grpc

BODY = b"Hello, World!"


def say_hello(_request, _context):
    return BODY


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--address", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=18100)
    args = parser.parse_args()
    method = grpc.unary_unary_rpc_method_handler(
        say_hello,
        request_deserializer=lambda payload: payload,
        response_serializer=lambda payload: payload,
    )
    server = grpc.server(futures.ThreadPoolExecutor(max_workers=512))
    server.add_generic_rpc_handlers(
        (grpc.method_handlers_generic_handler("Greeter", {"SayHello": method}),)
    )
    server.add_insecure_port(f"{args.address}:{args.port}")
    server.start()
    server.wait_for_termination()


if __name__ == "__main__":
    main()
