use staff_matching_api_bff::{
    auth::ExecutionMode, build_app, horizondb_repo::HorizonDbRepository, AppState,
};
use std::net::SocketAddr;
use tracing_subscriber::{layer::SubscriberExt, util::SubscriberInitExt};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::registry()
        .with(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,staff_matching_api_bff=debug".into()),
        )
        .with(tracing_subscriber::fmt::layer())
        .init();

    let mode = ExecutionMode::from_env()?;
    if std::env::args().any(|arg| arg == "--migrate-only") {
        let report = HorizonDbRepository::from_env().run_migrations(mode).await?;
        tracing::info!(
            "HorizonDB migrations applied (ddl={}, seed={}, verified_schemas={:?})",
            report.ddl_applied,
            report.seed_applied,
            report.verified_schemas
        );
        return Ok(());
    }

    let port = match std::env::var("PORT") {
        Ok(value) => value
            .parse::<u16>()
            .map_err(|_| "PORT must be a valid TCP port")?,
        Err(std::env::VarError::NotPresent) => 8080,
        Err(std::env::VarError::NotUnicode(_)) => {
            return Err("PORT must be a valid TCP port".into());
        }
    };
    let state = match mode {
        ExecutionMode::Demo => AppState::new_seeded(),
        ExecutionMode::Production => AppState::new_production(
            HorizonDbRepository::from_env(),
            std::env::var("BFF_AUTH_SECRET").map_err(|_| "Production requires BFF_AUTH_SECRET")?,
        )?,
    };
    let app = build_app(state);

    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    let listener = tokio::net::TcpListener::bind(addr).await?;
    tracing::info!(
        "Staff Matching SaaS Headless BFF listening on http://{}",
        listener.local_addr()?
    );
    axum::serve(listener, app).await?;
    Ok(())
}
