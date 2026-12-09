use std::env;

use actix_web::http::header::CONTENT_TYPE;
use actix_web::{get, App, HttpResponse, HttpServer, Responder};

const BODY: &str = "Hello, World!";
const DOCUMENT: &str = "{\"message\":\"Hello, World!\"}";

#[get("/plaintext")]
async fn plaintext() -> impl Responder {
    HttpResponse::Ok()
        .insert_header((CONTENT_TYPE, "text/plain; charset=utf-8"))
        .body(BODY)
}

#[get("/document")]
async fn document() -> impl Responder {
    HttpResponse::Ok()
        .insert_header((CONTENT_TYPE, "application/json"))
        .body(DOCUMENT)
}

#[actix_web::main]
async fn main() -> std::io::Result<()> {
    let mut port: u16 = 18088;
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--port" {
            port = args.next().expect("port").parse().expect("port number");
        }
    }
    HttpServer::new(|| App::new().service(plaintext).service(document))
        .bind(("127.0.0.1", port))?
        .run()
        .await
}
