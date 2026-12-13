#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
# ARCH LINUX OCR INSTALLER
# Installs Tesseract + Poppler + Python deps, then installs ocr.py as ~/.local/bin/ocr
# ============================================================================

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ocr.py"
DEST="$HOME/.local/bin/ocr"

echo "Installing OCR dependencies (tesseract, poppler, pillow, pytesseract)..."
sudo pacman -S --needed --noconfirm \
    tesseract tesseract-data-eng poppler python python-pillow python-pytesseract

mkdir -p "$(dirname "$DEST")"
install -m 755 "$SRC" "$DEST"
echo "Installed: $DEST  (usage: ocr scan.png | ocr doc.pdf -o out.txt --md)"
