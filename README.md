# FastAPI on AWS ECS Fargate

A small production-oriented FastAPI service for the **Develop With Shiven** tutorial:
Deploy FastAPI to AWS ECS Fargate with Docker, ECR, an Application Load Balancer,
and GitHub Actions.

## Features

- FastAPI application with versioned API routes
- Pydantic Settings for environment-based configuration
- Structured JSON application logs
- Request IDs and request-duration logging
- Liveness, readiness, and load-balancer health endpoints
- Secret-safe configuration metadata endpoint
- Docker image runs as a non-root user
- Docker health check without adding curl/wget to the image
- Docker Compose for local container testing
- Pytest test suite

## Requirements

- Python 3.12
- Docker Desktop with Docker Compose
- Git
- PowerShell (commands below are PowerShell-compatible)

## Project layout

```text
app/
  __init__.py
  config.py
  logging_config.py
  main.py
tests/
  test_main.py
Dockerfile
compose.yaml
requirements.txt
requirements-dev.txt
.env.example
```

## 1. Create a virtual environment

Open PowerShell in the project directory:

```powershell
py -3.12 -m venv .venv
.\.venv\Scripts\Activate.ps1
python -m pip install --upgrade pip
pip install -r requirements-dev.txt
```

If PowerShell blocks activation for this terminal, run:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\.venv\Scripts\Activate.ps1
```

## 2. Configure local environment

```powershell
Copy-Item .env.example .env
```

The sample `.env` is for local development only. Never commit `.env` or place real
production secrets in source control.

## 3. Run tests

```powershell
python -m pytest
```

Expected result: all tests pass.

## 4. Run the API locally

```powershell
uvicorn app.main:app --reload --host 127.0.0.1 --port 8000
```

Open these URLs:

| URL | Purpose |
|---|---|
| http://127.0.0.1:8000/ | Service information |
| http://127.0.0.1:8000/health | ALB/container health check |
| http://127.0.0.1:8000/health/live | Liveness |
| http://127.0.0.1:8000/health/ready | Readiness |
| http://127.0.0.1:8000/api/v1/status | Application status |
| http://127.0.0.1:8000/api/v1/config | Safe configuration metadata |
| http://127.0.0.1:8000/docs | Interactive API documentation |

Stop the development server with `Ctrl+C`.

## 5. Test with PowerShell

```powershell
Invoke-RestMethod http://127.0.0.1:8000/health
Invoke-RestMethod http://127.0.0.1:8000/api/v1/status
Invoke-RestMethod http://127.0.0.1:8000/api/v1/config
```

Test request ID propagation:

```powershell
$response = Invoke-WebRequest `
  -Uri http://127.0.0.1:8000/health `
  -Headers @{"X-Request-ID" = "local-test-001"}

$response.Headers["X-Request-ID"]
```

## 6. Build and run with Docker Compose

Make sure Docker Desktop is running.

```powershell
docker compose up --build -d
docker compose ps
docker compose logs -f api
```

Test the container:

```powershell
Invoke-RestMethod http://localhost:8000/health
Invoke-RestMethod http://localhost:8000/api/v1/status
```

Inspect the Docker health status:

```powershell
docker inspect fastapi-api-local --format '{{.State.Health.Status}}'
```

Stop the container:

```powershell
docker compose down
```

## 7. Build and run with Docker directly

```powershell
docker build -t fastapi-aws-ecs-deployment:local .
docker run --rm -d `
  --name fastapi-api-container `
  -p 8000:8000 `
  -e APP_ENVIRONMENT=development `
  -e APP_SECRET_KEY=local-only-secret `
  fastapi-aws-ecs-deployment:local
```

Test it:

```powershell
Invoke-RestMethod http://localhost:8000/health
docker logs fastapi-api-container
docker inspect fastapi-api-container --format '{{.State.Health.Status}}'
```

Stop it:

```powershell
docker stop fastapi-api-container
```

## Configuration reference

| Variable | Default | Description |
|---|---|---|
| `APP_NAME` | Production FastAPI Service | Application display name |
| `APP_VERSION` | 1.0.0 | Application version |
| `APP_ENVIRONMENT` | development | Runtime environment |
| `LOG_LEVEL` | INFO | Python logging level |
| `APP_SECRET_KEY` | unset locally | Example secret, required in production |

When `APP_ENVIRONMENT=production`, the application refuses to start unless
`APP_SECRET_KEY` is configured. The application never returns the secret value
from an API endpoint or writes it to logs.

In AWS, inject `APP_SECRET_KEY` from AWS Secrets Manager through the ECS task
definition. Do not bake secrets into the Docker image.

## Health endpoint guidance

- `/health`: lightweight endpoint for the ALB target group and container health check.
- `/health/live`: indicates the process is alive.
- `/health/ready`: currently indicates the app is ready. Add dependency checks here
  if the application later depends on a database, cache, or other service.

Do not make a liveness check depend on a remote service; a transient dependency
failure should not cause an unnecessary application restart.

## Logging

Application logs are emitted as one JSON object per line to stdout. In ECS,
the `awslogs` log driver can forward stdout/stderr to CloudWatch Logs.

Request logs include request ID, method, path, status code, and duration. Query
strings and request bodies are deliberately not logged to reduce the risk of
recording credentials or personal data.

## Production notes

This project is the application layer for the tutorial, not a complete security
or availability blueprint by itself.

Before using it for a real workload:

- Put the ALB behind HTTPS with an ACM certificate and a domain.
- Run at least two ECS tasks across Availability Zones where availability requires it.
- Set task CPU and memory based on load testing.
- Restrict IAM permissions to the minimum required.
- Configure secret rotation and redeployment behavior.
- Add metrics, alarms, tracing, and dependency-aware readiness checks as needed.
- Review dependency versions and rebuild images regularly.

## Next phase

The next phase adds the ECR repository, VPC networking, ECS Fargate service,
Application Load Balancer, IAM roles, Secrets Manager, CloudWatch, and GitHub
Actions OIDC deployment workflow.
