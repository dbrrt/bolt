import kotlinx.coroutines.runBlocking
import kotlinx.io.Buffer
import kotlinx.io.Source
import kotlinx.io.readByteArray
import kotlinx.rpc.grpc.annotations.Grpc
import kotlinx.rpc.grpc.marshaller.GrpcMarshaller
import kotlinx.rpc.grpc.marshaller.GrpcMarshallerConfig
import kotlinx.rpc.grpc.marshaller.WithGrpcMarshaller
import kotlinx.rpc.grpc.server.GrpcServer
import kotlinx.rpc.registerService

@WithGrpcMarshaller(Raw.Marshaller::class)
class Raw(val bytes: ByteArray) {
    object Marshaller : GrpcMarshaller<Raw> {
        override fun encode(value: Raw, config: GrpcMarshallerConfig?): Source {
            return Buffer().apply { write(value.bytes) }
        }

        override fun decode(source: Source, config: GrpcMarshallerConfig?): Raw {
            return Raw(source.readByteArray())
        }
    }
}

@Grpc(protoServiceName = "Greeter")
interface Greeter {
    @Grpc.Method(name = "SayHello")
    suspend fun sayHello(message: Raw): Raw
}

class GreeterImpl : Greeter {
    override suspend fun sayHello(message: Raw): Raw {
        return Raw("Hello, World!".encodeToByteArray())
    }
}

fun main(args: Array<String>) {
    var port = 18097
    val at = args.indexOf("--port")
    if (at >= 0 && at + 1 < args.size) port = args[at + 1].toInt()
    val server = GrpcServer(port) {
        services {
            registerService<Greeter> { GreeterImpl() }
        }
    }
    server.start()
    runBlocking { server.awaitTermination() }
}
