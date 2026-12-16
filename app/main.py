import logging
import time
import uuid
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse

from app.config import get_settings
from app.logging_config import configure_logging

settings = get_settings()
configure_logging(settings.log_level)
logger = logging.getLogger("fastapi_api")


@asynccontextmanager
async def lifespan(app: FastAPI):
    logger.info(
        "Application starting",
        extra={"service": "fastapi-api"},
    )
    yield
    logger.info(
        "Application shutting down",
        extra={"service": "fastapi-api"},
    )


app = FastAPI(
    title=settings.app_name,
    version=settings.app_version,
    description="A small production-oriented API used in the Develop With Shiven AWS deployment tutorial.",
    lifespan=lifespan,
)


@app.middleware("http")
async def request_logging_middleware(request: Request, call_next):
    request_id = request.headers.get("X-Request-ID") or str(uuid.uuid4())
    start_time = time.perf_counter()

    try:
        response = await call_next(request)
    except Exception:
        duration_ms = round((time.perf_counter() - start_time) * 1000, 2)
        logger.exception(
            "Request failed",
            extra={
                "service": "fastapi-api",
                "request_id": request_id,
                "method": request.method,
                "path": request.url.path,
                "duration_ms": duration_ms,
            },
        )
        raise

    duration_ms = round((time.perf_counter() - start_time) * 1000, 2)
    response.headers["X-Request-ID"] = request_id

    logger.info(
        "Request completed",
        extra={
            "service": "fastapi-api",
            "request_id": request_id,
            "method": request.method,
            "path": request.url.path,
            "status_code": response.status_code,
            "duration_ms": duration_ms,
        },
    )
    return response


@app.get("/", tags=["General"])
async def root():
    return {
        "message": "FastAPI is running",
        "service": "fastapi-api",
        "docs": "/docs",
        "health": "/health",
    }


@app.get("/health", tags=["Health"])
async def health():
    """ALB and container health-check endpoint."""
    return {"status": "healthy"}


@app.get("/health/live", tags=["Health"])
async def liveness():
    """Indicates that the application process is alive."""
    return {"status": "alive"}


@app.get("/health/ready", tags=["Health"])
async def readiness():
    """Readiness endpoint; extend this when external dependencies are added."""
    return {"status": "ready"}


@app.get("/api/v1/status", tags=["API"])
async def application_status():
    return {
        "service": "fastapi-api",
        "status": "operational",
        "environment": settings.app_environment,
        "version": settings.app_version,
    }


@app.get("/api/v1/config", tags=["API"])
async def application_config():
    """Expose safe configuration metadata only; never return secret values."""
    return {
        "app_name": settings.app_name,
        "environment": settings.app_environment,
        "version": settings.app_version,
        "secret_configured": settings.secret_configured,
    }


@app.exception_handler(Exception)
async def unhandled_exception_handler(request: Request, exc: Exception):
    logger.exception(
        "Unhandled application exception",
        extra={
            "service": "fastapi-api",
            "method": request.method,
            "path": request.url.path,
        },
    )
    return JSONResponse(
        status_code=500,
        content={"detail": "Internal server error"},
    )
