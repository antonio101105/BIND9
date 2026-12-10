#!/usr/bin/env bash
# ==============================================================================
# Ejecuta la batería E2E en un contenedor Docker con BIND9 real
# ==============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if ! command -v docker >/dev/null 2>&1; then
    echo "[ERR] docker no está instalado." >&2
    exit 1
fi

if ! docker info >/dev/null 2>&1; then
    echo "[ERR] El daemon de Docker no está en ejecución. Inicia Docker Desktop/daemon e inténtalo de nuevo." >&2
    exit 1
fi

IMAGE_TAG="bind9-gen-test:local"
echo "[INFO] Construyendo imagen de pruebas ($IMAGE_TAG)..."
docker build -t "$IMAGE_TAG" -f "$ROOT_DIR/docker/Dockerfile.test" "$ROOT_DIR"

echo "[INFO] Ejecutando suite E2E con BIND9 real..."
docker run --rm -v "$ROOT_DIR:/workspace:ro" "$IMAGE_TAG"
