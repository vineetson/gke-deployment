FROM python:3.12-slim
WORKDIR /app
COPY main.py .
ARG APP_VERSION=development
ENV APP_VERSION=$APP_VERSION
ENV PORT=8080
EXPOSE 8080
USER nobody
CMD ["python", "main.py"]
