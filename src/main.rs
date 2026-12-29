use axum::{extract::Query, response::Json, routing::get, Router};
use serde::{Deserialize, Serialize};
use std::hint::black_box;
use std::net::SocketAddr;
use std::time::Instant;

#[derive(Deserialize)]
struct WorkParams {
    n: Option<u64>,
}

#[derive(Serialize)]
struct WorkResult {
    iterations: u64,
    result: u64,
    elapsed_us: u64,
}

#[derive(Serialize)]
struct HealthResult {
    status: &'static str,
    pid: u32,
}

async fn work(Query(params): Query<WorkParams>) -> Json<WorkResult> {
    let n = params.n.unwrap_or(100_000);
    let start = Instant::now();
    let result = compute(n);
    let elapsed_us = start.elapsed().as_micros() as u64;
    Json(WorkResult {
        iterations: n,
        result,
        elapsed_us,
    })
}

async fn health() -> Json<HealthResult> {
    Json(HealthResult {
        status: "ok",
        pid: std::process::id(),
    })
}

#[inline(never)]
fn compute(n: u64) -> u64 {
    let mut acc: u64 = 0;
    for i in 0..n {
        let x = black_box(i);
        acc = acc.wrapping_add(x.wrapping_mul(x));
    }
    black_box(acc)
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(8080);

    let app = Router::new()
        .route("/work", get(work))
        .route("/health", get(health));

    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    eprintln!("throttle-lab listening on {addr}");

    let listener = tokio::net::TcpListener::bind(addr).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
