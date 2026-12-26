#!/bin/sh

set -e

cd "$(dirname "$0")"

#@ Download to a temporary file first, so an interrupted download is never mistaken for a finished one.
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

download() {
    curl -fL -o "$TMP_DIR/download" "$1"
    mv "$TMP_DIR/download" "$2"
}


mkdir -p whispertron/models/
#MODEL="ggml-base.en"
#MODEL="ggml-large-v3-turbo-q5_0"
MODEL="ggml-small.en-q5_1"
ENCODER="ggml-small.en-encoder"


MODEL_FILE_PATH="whispertron/models/model.bin"
if [ -f "$MODEL_FILE_PATH" ]; then
    echo "Whisper model already downloaded."
else
    echo "Downloading Whisper model."
    download "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODEL.bin?download=true" "$MODEL_FILE_PATH"
fi


#@ whisper.cpp derives this path from the model path: model.bin -> model-encoder.mlmodelc
ENCODER_PATH="whispertron/models/model-encoder.mlmodelc"
if [ -d "$ENCODER_PATH" ]; then
    echo "Whisper encoder model already downloaded."
else
    echo "Downloading Whisper encoder model."
    download "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$ENCODER.mlmodelc.zip?download=true" "$TMP_DIR/encoder.zip"
    unzip -q -d "$TMP_DIR" "$TMP_DIR/encoder.zip"
    rm -f "$ENCODER_PATH"
    mv "$TMP_DIR/$ENCODER.mlmodelc" "$ENCODER_PATH"
fi


FRAMEWORK_FILE="whisper-v1.8.2-xcframework.zip"
if [ -f "$FRAMEWORK_FILE" ]; then
    echo "Whisper framework already downloaded."
else
    echo "Downloading Whisper xcframework."
    download "https://github.com/ggml-org/whisper.cpp/releases/download/v1.8.2/whisper-v1.8.2-xcframework.zip" "$FRAMEWORK_FILE"
    rm -rf whisper_xcframework
    unzip -d whisper_xcframework "$FRAMEWORK_FILE"
fi

#@ Info.plist includes this value, and the app shows it in its menu: 2026-12-26-abc1234
BUILD="$(date +%Y-%m-%d)-$(git describe --always --dirty --exclude '*' 2>/dev/null || echo unknown)"

build() {
    xcodebuild -project whispertron.xcodeproj -scheme whispertron -configuration Release ARCHS=arm64 WHISPERTRON_BUILD="$BUILD" "$@"
}

build build

#@ Ask Xcode for the exact path, because several DerivedData folders can match whispertron-*.
APP="$(build -showBuildSettings 2>/dev/null | sed -n 's/^ *BUILT_PRODUCTS_DIR = //p' | head -n 1)/whispertron.app"
if [ ! -d "$APP" ]; then
    echo "Could not find the built app at $APP" >&2
    exit 1
fi

#@ The install command deletes the old app first, because ditto merges into an existing one.
cat <<END

To install or update, quit whispertron, then run:

    rm -rf /Applications/whispertron.app && ditto "$APP" /Applications/whispertron.app

If the app does not insert text, reset its accessibility permission, then reopen it and grant the permission again:

    tccutil reset Accessibility com.keminglabs.whispertron

To try the build without installing it:

    open "$APP"
END
