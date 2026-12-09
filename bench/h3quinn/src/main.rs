use std::fs::File;
use std::io::BufReader;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Instant;

use bytes::{Buf, Bytes};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};

#[tokio::main]
async fn main() {
    let mut mode = String::from("server");
    let mut addr: SocketAddr = "127.0.0.1:18092".parse().unwrap();
    let mut url = String::from("https://127.0.0.1:18092/plaintext");
    let mut cert = String::new();
    let mut key = String::new();
    let mut name = String::from("quinn");
    let mut connections: usize = 64;
    let mut warmup: u64 = 1;
    let mut duration: u64 = 3;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--mode" => mode = args.next().expect("mode"),
            "--addr" => addr = args.next().expect("addr").parse().expect("addr"),
            "--url" => url = args.next().expect("url"),
            "--cert" => cert = args.next().expect("cert"),
            "--key" => key = args.next().expect("key"),
            "--name" => name = args.next().expect("name"),
            "--connections" => connections = args.next().expect("connections").parse().expect("connections"),
            "--warmup" => warmup = args.next().expect("warmup").parse().expect("warmup"),
            "--duration" => duration = args.next().expect("duration").parse().expect("duration"),
            other => panic!("unknown argument: {other}"),
        }
    }

    let result = if mode == "server" {
        serve(addr, &cert, &key).await
    } else {
        load(&name, &url, connections, warmup, duration).await
    };
    if let Err(err) = result {
        eprintln!("{err}");
        std::process::exit(1);
    }
}

async fn serve(addr: SocketAddr, cert: &str, key: &str) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let endpoint = quinn::Endpoint::server(server_config(cert, key)?, addr)?;
    while let Some(incoming) = endpoint.accept().await {
        tokio::spawn(async move {
            let Ok(conn) = incoming.await else { return };
            let Ok(mut h3_conn) = h3::server::Connection::new(h3_quinn::Connection::new(conn)).await else {
                return;
            };
            loop {
                let Ok(Some(resolver)) = h3_conn.accept().await else { break };
                let Ok((req, mut stream)) = resolver.resolve_request().await else { break };
                let status = if req.uri().path() == "/plaintext" { 200 } else { 404 };
                let resp = http::Response::builder().status(status).body(()).unwrap();
                if stream.send_response(resp).await.is_err() {
                    break;
                }
                let payload: &'static [u8] = if status == 200 { b"Hello, World!" } else { b"" };
                if stream.send_data(Bytes::from_static(payload)).await.is_err() {
                    break;
                }
                let _ = stream.finish().await;
            }
        });
    }
    Ok(())
}

async fn load(
    name: &str,
    url: &str,
    connections: usize,
    warmup: u64,
    duration: u64,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let start = Instant::now();
    let warm_until = start + std::time::Duration::from_secs(warmup);
    let end = warm_until + std::time::Duration::from_secs(duration);
    let url = url.to_string();
    let mut tasks = Vec::with_capacity(connections);
    for _ in 0..connections.max(1) {
        let url = url.clone();
        tasks.push(tokio::spawn(async move {
            let mut samples = Vec::new();
            let mut requests: u64 = 0;
            let mut errors: u64 = 0;
            while Instant::now() < end {
                let t0 = Instant::now();
                let err = one_get(&url).await;
                let t1 = Instant::now();
                if err.is_err() {
                    if t1 >= warm_until {
                        errors += 1;
                    }
                    continue;
                }
                if t1 < warm_until {
                    continue;
                }
                requests += 1;
                samples.push(t1.duration_since(t0).as_micros() as i64);
            }
            (requests, errors, samples)
        }));
    }
    let mut requests = 0u64;
    let mut errors = 0u64;
    let mut samples = Vec::new();
    for task in tasks {
        let (r, e, s) = task.await?;
        requests += r;
        errors += e;
        samples.extend(s);
    }
    samples.sort_unstable();
    let secs = duration.max(1) as f64;
    println!(
        "{name:<16} {:<24} {:>10.0} req/s   p50 {:>6.2} ms   p99 {:>6.2} ms   errors {errors}",
        "h3-plaintext-handshake",
        requests as f64 / secs,
        pct(&samples, 50),
        pct(&samples, 99),
    );
    Ok(())
}

async fn one_get(url: &str) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let mut endpoint = quinn::Endpoint::client("0.0.0.0:0".parse()?)?;
    endpoint.set_default_client_config(client_config()?);
    let host = url.trim_start_matches("https://");
    let host_port = host.split_once('/').map(|(host, _)| host).unwrap_or(host);
    let addr: SocketAddr = host_port.parse()?;
    let conn = endpoint.connect(addr, "localhost")?.await?;
    let (mut driver, mut send) = h3::client::new(h3_quinn::Connection::new(conn)).await?;
    let drive = tokio::spawn(async move {
        let _ = std::future::poll_fn(|cx| driver.poll_close(cx)).await;
    });
    let req = http::Request::builder().uri(url).body(())?;
    let mut stream = send.send_request(req).await?;
    stream.finish().await?;
    let resp = stream.recv_response().await?;
    if resp.status() != 200 {
        return Err(format!("status {}", resp.status()).into());
    }
    let mut body = Vec::new();
    while let Some(mut chunk) = stream.recv_data().await? {
        let n = chunk.remaining();
        body.extend_from_slice(&chunk.copy_to_bytes(n));
    }
    drive.abort();
    endpoint.close(0u32.into(), b"");
    if body != b"Hello, World!" {
        return Err("body".into());
    }
    Ok(())
}

fn pct(samples: &[i64], p: usize) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut idx = samples.len() * p / 100;
    if idx >= samples.len() {
        idx = samples.len() - 1;
    }
    samples[idx] as f64 / 1000.0
}

fn server_config(cert_path: &str, key_path: &str) -> Result<quinn::ServerConfig, Box<dyn std::error::Error + Send + Sync>> {
    rustls::crypto::ring::default_provider().install_default().ok();
    let mut tls = rustls::ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(load_certs(cert_path)?, load_key(key_path)?)?;
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let quic = quinn::crypto::rustls::QuicServerConfig::try_from(tls)?;
    Ok(quinn::ServerConfig::with_crypto(Arc::new(quic)))
}

fn client_config() -> Result<quinn::ClientConfig, Box<dyn std::error::Error + Send + Sync>> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls = rustls::ClientConfig::builder_with_provider(provider.clone())
        .with_protocol_versions(&[&rustls::version::TLS13])?
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(SkipVerify(provider)))
        .with_no_client_auth();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let quic = quinn::crypto::rustls::QuicClientConfig::try_from(tls)?;
    Ok(quinn::ClientConfig::new(Arc::new(quic)))
}

fn load_certs(path: &str) -> Result<Vec<CertificateDer<'static>>, Box<dyn std::error::Error + Send + Sync>> {
    let mut reader = BufReader::new(File::open(path)?);
    rustls_pemfile::certs(&mut reader).collect::<Result<Vec<_>, _>>().map_err(Into::into)
}

fn load_key(path: &str) -> Result<PrivateKeyDer<'static>, Box<dyn std::error::Error + Send + Sync>> {
    let mut reader = BufReader::new(File::open(path)?);
    rustls_pemfile::private_key(&mut reader)?
        .ok_or_else(|| "no private key".into())
}

#[derive(Debug)]
struct SkipVerify(Arc<rustls::crypto::CryptoProvider>);

impl rustls::client::danger::ServerCertVerifier for SkipVerify {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &rustls::pki_types::ServerName<'_>,
        _ocsp_response: &[u8],
        _now: rustls::pki_types::UnixTime,
    ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
        Ok(rustls::client::danger::ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}
