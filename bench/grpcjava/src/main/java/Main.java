import io.grpc.MethodDescriptor;
import io.grpc.Server;
import io.grpc.ServerServiceDefinition;
import io.grpc.netty.NettyServerBuilder;
import io.grpc.stub.ServerCalls;
import io.grpc.stub.StreamObserver;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/** Cleartext unary gRPC server using grpc-java. The message is the raw bytes Hello, World!. */
public final class Main {
    private static final byte[] BODY = "Hello, World!".getBytes(StandardCharsets.UTF_8);

    public static void main(String[] args) throws IOException, InterruptedException {
        int port = 18101;
        for (int i = 0; i < args.length; i++) {
            if ("--port".equals(args[i]) && i + 1 < args.length) {
                port = Integer.parseInt(args[++i]);
            }
        }
        MethodDescriptor<byte[], byte[]> method = MethodDescriptor.<byte[], byte[]>newBuilder()
            .setType(MethodDescriptor.MethodType.UNARY)
            .setFullMethodName("Greeter/SayHello")
            .setRequestMarshaller(new Bytes())
            .setResponseMarshaller(new Bytes())
            .build();
        ServerServiceDefinition service = ServerServiceDefinition.builder("Greeter")
            .addMethod(method, ServerCalls.asyncUnaryCall(Main::sayHello))
            .build();
        Server server = NettyServerBuilder.forPort(port).addService(service).build().start();
        server.awaitTermination();
    }

    private static void sayHello(byte[] request, StreamObserver<byte[]> observer) {
        observer.onNext(BODY);
        observer.onCompleted();
    }

    private static final class Bytes implements MethodDescriptor.Marshaller<byte[]> {
        public InputStream stream(byte[] value) {
            return new ByteArrayInputStream(value);
        }

        public byte[] parse(InputStream stream) {
            try {
                return stream.readAllBytes();
            } catch (IOException error) {
                throw new RuntimeException(error);
            }
        }
    }
}
