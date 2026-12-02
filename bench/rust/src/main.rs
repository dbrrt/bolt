use std::env;
use std::net::SocketAddr;

use axum::http::header::CONTENT_TYPE;
use axum::response::IntoResponse;
use axum::routing::get;
use axum::{Json, Router};
use serde::Serialize;

const PLAINTEXT_BODY: &str = "Hello, World!";

#[derive(Serialize)]
struct Document<'a> {
    message: &'a str,
}

async fn plaintext() -> impl IntoResponse {
    (
        [(CONTENT_TYPE, "text/plain; charset=utf-8")],
        PLAINTEXT_BODY,
    )
}

async fn document() -> Json<Document<'static>> {
    Json(Document {
        message: PLAINTEXT_BODY,
    })
}

#[tokio::main]
async fn main() {
    let mut address = String::from("127.0.0.1");
    let mut port: u16 = 8082;

    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--address" => address = args.next().expect("missing --address value"),
            "--port" => {
                port = args
                    .next()
                    .expect("missing --port value")
                    .parse()
                    .expect("bad --port")
            }
            other => panic!("unknown argument: {other}"),
        }
    }

    let addr: SocketAddr = format!("{address}:{port}").parse().expect("bad address");
    let app = Router::new()
        .route("/plaintext", get(plaintext))
        .route("/document", get(document));

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("bind failed");
    println!("rust benchmark server on http://{addr}/");
    axum::serve(listener, app).await.expect("server failed");
}
