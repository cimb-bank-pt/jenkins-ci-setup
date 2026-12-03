# GitHub webhook relay. Built by Cloud Build (gcloud run deploy --source).
FROM python:3.12-slim
RUN pip install --no-cache-dir uv==0.12.12
WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev
COPY relay.py routes.json ./
USER nobody
ENV PATH=/app/.venv/bin:$PATH
CMD ["sh", "-c", "exec uvicorn --factory relay:main --host 0.0.0.0 --port ${PORT:-8080} --no-access-log"]
