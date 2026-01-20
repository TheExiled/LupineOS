#!/bin/bash
set -e

# Configuration
IMAGE_REPO="ghcr.io/theexiled/lupineos"
IMAGE_TAG="latest"
VERSION="41"
VARIANT="silverblue" # Safe base for installer
ISO_NAME="lupineos-${VERSION}"
FINAL_OUTPUT_DIR="$(pwd)/iso-result"

# Optimization: Build in RAM (/dev/shm) to save SSD wear and speed up I/O
BUILD_DIR=$(mktemp -d -p /dev/shm iso-build-XXXXX)

# Ensure cleanup happens even if script fails
cleanup() {
    echo ">> 🧹 Cleaning up RAM drive..."
    rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

# Ensure final output directory exists
mkdir -p "$FINAL_OUTPUT_DIR"

echo ">> 🐺 LupineOS ISO Generator"
echo "--------------------------------"
echo "Image:   $IMAGE_REPO:$IMAGE_TAG"
echo "Builder: $BUILD_DIR (RAM)"
echo "Output:  $FINAL_OUTPUT_DIR"
echo "--------------------------------"

# Parse Arguments
if [[ "$1" == "--local" ]]; then
    IMAGE_REPO="localhost/lupineos"
fi

# 1. Pull or Prepare Image
# 1. Pull or Prepare Image

# Default for arguments
BUILDER_REPO_ARG=""

if [[ "$IMAGE_REPO" == "localhost/lupineos" ]]; then
    # LOCAL BUILD MODE
    echo ">> 🏗️  Building LOCAL image from Containerfile..."
    if ! podman build -t "$IMAGE_REPO:$IMAGE_TAG" .; then
        echo "❌ Build failed! Check the errors above."
        exit 1
    fi
    
    echo ">> 📦 Exporting built image to OCI archive..."
    podman save --format oci-archive -o "$BUILD_DIR/source_image.oci" "$IMAGE_REPO:$IMAGE_TAG"
    
    # For local OCI, we TRY to see if builder handles "oci-archive:..." without prepending docker://
    # If builder forces docker://, this might still fail, but we remove our manual prefix anyway.
    BUILDER_REPO_ARG="oci-archive:/build/output/source_image.oci"
else
    # STANDARD REMOTE PULL
    echo ">> ⬇️  Pulling latest image..."
    podman pull "$IMAGE_REPO:$IMAGE_TAG"
    
    # FIX: Builder concatenates REPO + NAME + TAG.
    # Current IMAGE_REPO is "ghcr.io/theexiled/lupineos". IMAGE_NAME is "lupineos".
    # This creates "ghcr.io/theexiled/lupineos/lupineos:latest" -> WRONG.
    # We must strip the name for the builder argument.
    # e.g. "ghcr.io/theexiled"
    BUILDER_REPO_ARG="${IMAGE_REPO%/*}" 
fi

# ... [Socket Logic] ...



# Determine Socket Path (Robust Check for Host/Container)
CANDIDATES=(
    "/run/podman/podman.sock"                        # Standard System Socket (Root)
    "/run/host/run/podman/podman.sock"               # Distrobox Host System Socket
    "/run/host/run/user/$(id -u)/podman/podman.sock" # Distrobox Host User (Current ID)
    "/run/user/$(id -u)/podman/podman.sock"          # Native User (Current ID)
    "${XDG_RUNTIME_DIR:-/tmp}/podman/podman.sock"    # XDG Standard
    "/run/user/1000/podman/podman.sock"              # Fallback: User 1000 (Native)
    "/run/host/run/user/1000/podman/podman.sock"     # Fallback: User 1000 (Distrobox)
    "/var/run/docker.sock"                           # Global Fallback
)

SOCK_PATH=""
echo ">> 🔍 detailed socket search:"
for path in "${CANDIDATES[@]}"; do
    if [ -e "$path" ]; then
        echo "   [FOUND] $path"
        SOCK_PATH="$path"
        break
    else
        echo "   [MISSING] $path"
    fi
done

if [ -z "$SOCK_PATH" ]; then
     echo "⚠️  Socket missing. Attempting to start Podman service (Best Effort)..."
     podman system service -t 0 &>/dev/null &
     sleep 2
     # Re-check native path
     if [ -e "/run/user/$(id -u)/podman/podman.sock" ]; then
        SOCK_PATH="/run/user/$(id -u)/podman/podman.sock"
     fi
fi

if [ -z "$SOCK_PATH" ]; then
    SOCK_PATH="/var/run/docker.sock" # Final Default
    echo "⚠️  Podman socket not found. Defaulting to: $SOCK_PATH"
else
    echo ">> 🔌 Using Podman socket: $SOCK_PATH"
fi

# Determine Auth File (Fixes 403 Forbidden on GHCR)
# We need to pass host credentials to the builder container
AUTH_MOUNT=""
# Check User's auth.json (assuming sudo preserves $HOME or we find it via /var/home)
REAL_USER="${SUDO_USER:-$(whoami)}"
USER_HOME="/var/home/$REAL_USER"
AUTH_CANDIDATES=(
    "$USER_HOME/.config/containers/auth.json"
    "$USER_HOME/.docker/config.json"
    "/run/user/$(id -u $REAL_USER)/containers/auth.json"
    "/run/user/1000/containers/auth.json"      # Explicit Fallback for User 1000
    "/root/.config/containers/auth.json"
)

for auth in "${AUTH_CANDIDATES[@]}"; do
    if [ -f "$auth" ]; then
        echo ">> 🔑 Found auth credentials: $auth"
        
        # COPY the auth file to the build directory to avoid permission/SELinux issues
        # with mounting from /run/user or ~/.config into a privileged container.
        cp "$auth" "$BUILD_DIR/auth.json"
        
        # Mount the COPIED file
        AUTH_MOUNT="--volume $BUILD_DIR/auth.json:/run/containers/0/auth.json:ro --env REGISTRY_AUTH_FILE=/run/containers/0/auth.json"
        break
    fi
done

if [ -z "$AUTH_MOUNT" ]; then
    echo "⚠️  No auth.json found. Build may fail if pulling private images."
    echo "   Please run: podman login ghcr.io"
fi

# Note: --privileged is required for loopback device access
# DEBUG: Removed --rm, naming container 'iso-builder' to copy artifact out
podman rm -f iso-builder 2>/dev/null || true

podman run --name iso-builder --privileged \
  --security-opt label=disable \
  --volume "$SOCK_PATH:/var/run/docker.sock" \
  $AUTH_MOUNT \
  ghcr.io/jasonn3/build-container-installer:latest \
  VERSION="$VERSION" \
  IMAGE_REPO="$BUILDER_REPO_ARG" \
  IMAGE_NAME="lupineos" \
  IMAGE_TAG="$IMAGE_TAG" \
  VARIANT="$VARIANT" \
  ISO_NAME="$ISO_NAME"

echo ">> 📦 Copying ISO from container..."
# Try to copy from common potential paths
podman cp iso-builder:/build-container-installer/$ISO_NAME "$BUILD_DIR/" 2>/dev/null || \
podman cp iso-builder:/output/$ISO_NAME "$BUILD_DIR/" 2>/dev/null || \
podman cp iso-builder:/$ISO_NAME "$BUILD_DIR/" 2>/dev/null || \
echo "⚠️  Could not find ISO in container. Check 'podman logs iso-builder'"

# Clean up container
podman rm iso-builder

echo ">> 📦 Moving ISO to disk..."

# The builder seems to output the file as exactly $ISO_NAME (no extension)
if [ -f "$BUILD_DIR/$ISO_NAME" ]; then
    mv "$BUILD_DIR/$ISO_NAME" "$FINAL_OUTPUT_DIR/$ISO_NAME.iso"
else
    # Fallback if it did add extension
    mv "$BUILD_DIR"/*.iso "$FINAL_OUTPUT_DIR/" 2>/dev/null || true
fi
mv "$BUILD_DIR"/*CHECKSUM "$FINAL_OUTPUT_DIR/" 2>/dev/null || true

echo ">> ✅ ISO Generation Complete!"
echo "   File: $FINAL_OUTPUT_DIR/$ISO_NAME.iso"
ls -lh "$FINAL_OUTPUT_DIR/$ISO_NAME.iso"
