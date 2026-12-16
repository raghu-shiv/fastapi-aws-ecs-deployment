from fastapi.testclient import TestClient

from app.main import app


def test_root_returns_service_information():
    with TestClient(app) as client:
        response = client.get("/")

    assert response.status_code == 200
    body = response.json()
    assert body["message"] == "FastAPI is running"
    assert body["service"] == "fastapi-api"


def test_health_endpoint():
    with TestClient(app) as client:
        response = client.get("/health")

    assert response.status_code == 200
    assert response.json() == {"status": "healthy"}


def test_liveness_endpoint():
    with TestClient(app) as client:
        response = client.get("/health/live")

    assert response.status_code == 200
    assert response.json() == {"status": "alive"}


def test_readiness_endpoint():
    with TestClient(app) as client:
        response = client.get("/health/ready")

    assert response.status_code == 200
    assert response.json() == {"status": "ready"}


def test_status_endpoint():
    with TestClient(app) as client:
        response = client.get("/api/v1/status")

    assert response.status_code == 200
    body = response.json()
    assert body["service"] == "fastapi-api"
    assert body["status"] == "operational"


def test_config_does_not_expose_secret_value():
    with TestClient(app) as client:
        response = client.get("/api/v1/config")

    assert response.status_code == 200
    body = response.json()
    assert "secret_configured" in body
    assert "app_secret_key" not in body
    assert "secret_value" not in body


def test_request_id_header_is_returned():
    request_id = "tutorial-request-123"

    with TestClient(app) as client:
        response = client.get("/health", headers={"X-Request-ID": request_id})

    assert response.status_code == 200
    assert response.headers["X-Request-ID"] == request_id
