use std::time::Duration;

use platform_catalog_pricing::application::catalog_service::CatalogService;

use super::fixture::TestFixture;

pub async fn verify(fixture: &TestFixture) {
    let unreachable_reader = sqlx::postgres::PgPoolOptions::new()
        .acquire_timeout(Duration::from_millis(250))
        .connect_lazy("postgres://invalid:invalid@127.0.0.1:1/invalid")
        .expect("lazy PostgreSQL pool");
    let service = CatalogService::new(fixture.database.runtime_pool.clone(), unreachable_reader);
    let result = service.list_plans(fixture.actor).await;
    assert!(
        result.is_err(),
        "list_plans must use the read pool instead of the writer"
    );
}
