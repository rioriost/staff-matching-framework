use staff_matching_api_bff::{build_app, AppState};
use std::net::SocketAddr;
use tracing_subscriber::{layer::SubscriberExt, util::SubscriberInitExt};

#[tokio::main]
async fn main() {
    tracing_subscriber::registry()
        .with(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,staff_matching_api_bff=debug".into()),
        )
        .with(tracing_subscriber::fmt::layer())
        .init();

    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(8080);

    let state = AppState::new_seeded();

    let args: Vec<String> = std::env::args().collect();
    let migrate_only = args.iter().any(|a| a == "--migrate-only");
    let run_migrations_on_boot = std::env::var("RUN_MIGRATIONS_ON_BOOT")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);

    if migrate_only || run_migrations_on_boot {
        let apply_seed = state.execution_mode.is_demo();
        let report = state
            .horizon_repo
            .run_migrations(apply_seed)
            .await
            .expect("HorizonDB migration failed");
        tracing::info!(
            "HorizonDB migrations applied (ddl={}, seed={}, verified_schemas={:?})",
            report.ddl_applied,
            report.seed_applied,
            report.verified_schemas
        );
        if migrate_only {
            return;
        }
    }

    let app = build_app(state);

    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    tracing::info!(
        "Staff Matching SaaS Headless BFF listening on http://{}",
        addr
    );

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("Failed to bind TCP listener");
    axum::serve(listener, app)
        .await
        .expect("Axum server terminated unexpectedly");
}
