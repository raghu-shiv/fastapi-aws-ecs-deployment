from functools import lru_cache

from pydantic import Field, SecretStr, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Application settings loaded from environment variables or a local .env file."""

    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        case_sensitive=False,
        extra="ignore",
    )

    app_name: str = "Production FastAPI Service"
    app_version: str = "1.0.0"
    app_environment: str = "development"
    log_level: str = "INFO"
    app_secret_key: SecretStr | None = Field(default=None, repr=False)

    @model_validator(mode="after")
    def validate_production_secret(self):
        if self.app_environment.lower() == "production":
            if self.app_secret_key is None or not self.app_secret_key.get_secret_value():
                raise ValueError(
                    "APP_SECRET_KEY must be configured when APP_ENVIRONMENT=production"
                )
        return self

    @property
    def secret_configured(self) -> bool:
        return (
            self.app_secret_key is not None
            and bool(self.app_secret_key.get_secret_value())
        )


@lru_cache
def get_settings() -> Settings:
    return Settings()
