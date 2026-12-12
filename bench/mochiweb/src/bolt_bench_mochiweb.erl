-module(bolt_bench_mochiweb).

-export([main/1]).

-define(PLAINTEXT, <<"Hello, World!">>).
-define(DOCUMENT, <<"{\"message\":\"Hello, World!\"}">>).

main([PortStr]) ->
    Port = list_to_integer(PortStr),
    case mochiweb_http:start([
        {name, bolt_bench_mochiweb},
        {ip, "127.0.0.1"},
        {port, Port},
        %% The other bench servers disable Nagle. MochiWeb leaves it on.
        {nodelay, true},
        {loop, fun loop/1}
    ]) of
        {ok, _Pid} ->
            receive stop -> ok end;
        {error, Reason} ->
            io:format(standard_error, "mochiweb start failed: ~p~n", [Reason]),
            erlang:halt(1)
    end.

loop(Req) ->
    case mochiweb_request:get(path, Req) of
        "/plaintext" ->
            mochiweb_request:ok({"text/plain; charset=utf-8", ?PLAINTEXT}, Req);
        "/document" ->
            mochiweb_request:ok({"application/json", ?DOCUMENT}, Req);
        _ ->
            mochiweb_request:not_found(Req)
    end.
