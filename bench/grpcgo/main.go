package main

import (
	"context"
	"fmt"
	"net"
	"os"
	"strconv"

	"google.golang.org/grpc"
)

// rawCodec returns the handler bytes unchanged. application/grpc selects the
// proto codec; ForceServerCodec keeps this process on the raw unary message
// the sample counts: Hello, World!.
type rawCodec struct{}

func (rawCodec) Marshal(v any) ([]byte, error) {
	switch b := v.(type) {
	case []byte:
		return b, nil
	case *[]byte:
		return *b, nil
	default:
		return nil, fmt.Errorf("raw codec: %T", v)
	}
}

func (rawCodec) Unmarshal(data []byte, v any) error {
	p, ok := v.(*[]byte)
	if !ok {
		return fmt.Errorf("raw codec: %T", v)
	}
	*p = append([]byte(nil), data...)
	return nil
}

func (rawCodec) Name() string { return "proto" }

func sayHello(_ any, _ context.Context, dec func(any) error, _ grpc.UnaryServerInterceptor) (any, error) {
	var req []byte
	if err := dec(&req); err != nil {
		return nil, err
	}
	return []byte("Hello, World!"), nil
}

func main() {
	addr := "127.0.0.1:18094"
	for i := 1; i < len(os.Args); i++ {
		if os.Args[i] == "--port" && i+1 < len(os.Args) {
			i++
			port, err := strconv.Atoi(os.Args[i])
			if err != nil {
				os.Exit(2)
			}
			addr = "127.0.0.1:" + strconv.Itoa(port)
		}
	}
	lis, err := net.Listen("tcp", addr)
	if err != nil {
		os.Exit(1)
	}
	srv := grpc.NewServer(grpc.ForceServerCodec(rawCodec{}))
	srv.RegisterService(&grpc.ServiceDesc{
		ServiceName: "Greeter",
		HandlerType: (*interface{})(nil),
		Methods: []grpc.MethodDesc{{
			MethodName: "SayHello",
			Handler:    sayHello,
		}},
	}, struct{}{})
	if err := srv.Serve(lis); err != nil {
		os.Exit(1)
	}
}
