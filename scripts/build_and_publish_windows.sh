#!/usr/bin/env bash
# scripts/build_and_publish_windows.sh
set -euo pipefail

: "${FEISHU_APP_ID:?missing FEISHU_APP_ID}"
: "${FEISHU_APP_SECRET:?missing FEISHU_APP_SECRET}"
: "${FEISHU_DOCUMENT_ID:?missing FEISHU_DOCUMENT_ID}"
: "${FEISHU_WIN_BLOCK_ID:?missing FEISHU_WIN_BLOCK_ID}"
: "${SCOOP_SSH_PRIVATE_KEY:?missing SCOOP_SSH_PRIVATE_KEY}"
: "${SCOOP_GIT_NAME:?missing SCOOP_GIT_NAME}"
: "${SCOOP_GIT_EMAIL:?missing SCOOP_GIT_EMAIL}"
: "${GH_TOKEN:?missing GH_TOKEN}"
: "${GITHUB_REPOSITORY:?missing GITHUB_REPOSITORY}"

ROOT="${GITHUB_WORKSPACE:-$PWD}"
WORKDIR="$ROOT/.ci-work-windows"
SCOOPREPO="$WORKDIR/scoop-repo"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

get_feishu_token() {
  curl -fsS -X POST \
    "https://open.feishu.cn/open-apis/auth/v3/tenant_access_token/internal" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg id "${FEISHU_APP_ID}" --arg secret "${FEISHU_APP_SECRET}" \
      '{app_id:$id, app_secret:$secret}')" \
  | jq -r '.tenant_access_token'
}

get_feishu_document_blocks() {
  local page_token=""
  local items="[]"
  local response=""
  while :; do
    local curl_args=(
      -fsS -G
      -H "Authorization: Bearer ${FEISHU_TOKEN}"
      "https://open.feishu.cn/open-apis/docx/v1/documents/${FEISHU_DOCUMENT_ID}/blocks"
      --data-urlencode "page_size=500"
      --data-urlencode "document_revision_id=-1"
    )
    if [[ -n "$page_token" ]]; then
      curl_args+=(--data-urlencode "page_token=${page_token}")
    fi
    response="$(curl "${curl_args[@]}")"
    if [[ "$(jq -r '.code // -1' <<<"$response")" != "0" ]]; then
      echo "Failed to query document blocks: $(jq -r '.msg // "unknown error"' <<<"$response")" >&2
      exit 1
    fi
    items="$(jq -cn --argjson acc "$items" --argjson res "$response" \
      '$acc + ($res.data.items // [])')"
    if [[ "$(jq -r '.data.has_more // false' <<<"$response")" != "true" ]]; then
      break
    fi
    page_token="$(jq -r '.data.page_token // empty' <<<"$response")"
    if [[ -z "$page_token" ]]; then
      break
    fi
  done
  printf '%s' "$items"
}

select_file_block() {
  local block_id="$1"
  jq -r --arg block_id "$block_id" '
    map(select(.block_id == $block_id and .block_type == 23))
    | last
    | if . == null then empty else [(.file.name // ""), (.file.token // "")] | @tsv end
  '
}

get_file_modified_time() {
  local file_token="$1"
  local response
  response="$(curl -fsS -X POST \
    "https://open.feishu.cn/open-apis/drive/v1/metas/batch_query" \
    -H "Authorization: Bearer ${FEISHU_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg token "$file_token" \
      '{request_docs:[{doc_token:$token,doc_type:"file"}],with_url:false}')")"
  if [[ "$(jq -r '.code // -1' <<<"$response")" != "0" ]]; then
    echo "Failed to query file metadata for ${file_token}: $(jq -r '.msg // "unknown error"' <<<"$response")" >&2
    exit 1
  fi
  jq -r '.data.metas[0].latest_modify_time // .data.metas[0].create_time // empty' <<<"$response"
}

extract_version_from_name() {
  local name="$1"
  local lower="${name,,}"
  local version
  if [[ "$lower" =~ flix-windows-([0-9][a-za-z0-9._-]*)-portable\.zip$ ]]; then
    version="${BASH_REMATCH[1]}"
  elif [[ "$lower" =~ flix-windows-portable-([0-9][a-za-z0-9._-]*)\.zip$ ]]; then
    version="${BASH_REMATCH[1]}"
  else
    echo "Cannot parse version from: $name" >&2
    exit 1
  fi

  while [[ "$version" =~ [._-]$ ]]; do
    version="${version%?}"
  done

  if [[ -z "$version" ]]; then
    echo "Cannot parse version from: $name" >&2
    exit 1
  fi

  echo "$version"
}

echo "[1/5] Query Feishu Windows document block and check version"
FEISHU_TOKEN="$(get_feishu_token)"
BLOCKS_JSON="$(get_feishu_document_blocks)"
read -r FILE_NAME FILE_TOKEN < <(printf '%s' "$BLOCKS_JSON" | select_file_block "$FEISHU_WIN_BLOCK_ID")
if [[ -z "${FILE_NAME:-}" || -z "${FILE_TOKEN:-}" ]]; then
  echo "No file block found for block_id ${FEISHU_WIN_BLOCK_ID} in document ${FEISHU_DOCUMENT_ID}"
  exit 1
fi
MODIFIED_TIME="$(get_file_modified_time "$FILE_TOKEN")"
if [[ -z "$MODIFIED_TIME" ]]; then
  echo "Failed to get modified time for file: $FILE_NAME"
  exit 1
fi

PKGVER="$(extract_version_from_name "$FILE_NAME")"
if [[ -z "$PKGVER" ]]; then
  exit 1
fi

echo "Selected file: $FILE_NAME"
echo "Version: $PKGVER"

export GH_TOKEN
PKGREL=1
RELEASE_TAG="windows-v${PKGVER}"

if gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  echo "Version $RELEASE_TAG exists on GitHub."
  RELEASE_BODY=$(gh release view "$RELEASE_TAG" --json body -q .body)
  TRACKING_JSON=$(echo "$RELEASE_BODY" | grep -oP '(?<=<!-- tracking: ).*(?= -->)' || true)

  if [[ -n "$TRACKING_JSON" ]]; then
    PREV_MOD_TIME=$(echo "$TRACKING_JSON" | jq -r .modified_time)
    PREV_PKGREL=$(echo "$TRACKING_JSON" | jq -r .pkgrel)

    if [[ "$MODIFIED_TIME" == "$PREV_MOD_TIME" ]]; then
      echo "File has not been modified (mtime: $MODIFIED_TIME). Skipping build."
      exit 0
    else
      echo "File has been silently modified by upstream (mtime: $PREV_MOD_TIME -> $MODIFIED_TIME). Bumping pkgrel."
      if [[ "$PREV_PKGREL" =~ ^[0-9]+$ ]]; then
        PKGREL=$((PREV_PKGREL + 1))
      else
        PKGREL=2
      fi
    fi
  else
    echo "No tracking info found in existing release. Forcing rebuild with bumped pkgrel."
    PKGREL=2
  fi
else
  echo "Version $RELEASE_TAG is new. Proceeding with build."
fi

echo "[2/5] Download Windows portable zip"
curl -fsS -X GET "https://open.feishu.cn/open-apis/drive/v1/medias/${FILE_TOKEN}/download" \
  -H "Authorization: Bearer ${FEISHU_TOKEN}" \
  -o "$WORKDIR/$FILE_NAME"

STD_NAME="Flix-Windows-portable-${PKGVER}.zip"
mv "$WORKDIR/$FILE_NAME" "$WORKDIR/$STD_NAME"

PKG_FILE="$WORKDIR/$STD_NAME"
PKG_BASENAME="$STD_NAME"
PKG_SHA256="$(sha256sum "$PKG_FILE" | awk '{print $1}')"
REPO_URL="https://github.com/${GITHUB_REPOSITORY}"
ASSET_URL="${REPO_URL}/releases/download/${RELEASE_TAG}/${PKG_BASENAME}"

echo "[3/5] Publish GitHub Release for Windows"
RELEASE_NOTES="Fetch from Feishu document ${FEISHU_DOCUMENT_ID} (block ${FEISHU_WIN_BLOCK_ID})

<!-- tracking: {\"modified_time\": \"${MODIFIED_TIME}\", \"pkgrel\": ${PKGREL}} -->"

if gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  gh release upload "$RELEASE_TAG" "$PKG_FILE" --clobber
  gh release edit "$RELEASE_TAG" --notes "$RELEASE_NOTES"
else
  gh release create "$RELEASE_TAG" "$PKG_FILE" \
    --title "Flix Windows ${PKGVER}" \
    --notes "$RELEASE_NOTES"
fi

echo "[4/5] Generate Scoop App Manifest"
mkdir -p "$WORKDIR/manifest"
cat > "$WORKDIR/manifest/flix.json" <<'EOFJSON'
{
    "version": "__PKGVER__-__PKGREL__",
    "description": "Flix - 像聊天一样传文件. 跨平台文件传输工具，支持局域网内设备间快速分享文件。",
    "homepage": "https://flix.center",
    "license": "Freeware",
    "shortcuts": [
        [
            "flix.exe",
            "..\\Flix"
        ]
    ],
    "installer": {
        "script": [
            ". \"$bucketsdir\\$bucket\\bin\\utils.ps1\"",
            "New-PersistDirectory \"$env:APPDATA\\com.ifreedomer\\flix\" \"$persist_dir\\AppData\" -Migrate"
        ]
    },
    "pre_uninstall": [
        "$bucket = $install.bucket",
        ". \"$bucketsdir\\$bucket\\bin\\utils.ps1\"",
        "Stop-App",
        "Remove-Junction \"$env:APPDATA\\com.ifreedomer\\flix\"",
        "Remove-EmptyDirectory \"$env:APPDATA\\com.ifreedomer\""
    ],
    "architecture": {
        "64bit": {
            "url": "__ASSET_URL__",
            "hash": "__PKG_SHA256__"
        }
    }
}
EOFJSON

sed -i \
  -e "s|__PKGVER__|${PKGVER}|g" \
  -e "s|__PKGREL__|${PKGREL}|g" \
  -e "s|__ASSET_URL__|${ASSET_URL}|g" \
  -e "s|__PKG_SHA256__|${PKG_SHA256}|g" \
  "$WORKDIR/manifest/flix.json"

echo "[5/5] Push to Scoop Bucket Repo"
eval "$(ssh-agent -s)"
install -d -m 700 ~/.ssh
printf '%s\n' "$SCOOP_SSH_PRIVATE_KEY" > ~/.ssh/id_ed25519
chmod 600 ~/.ssh/id_ed25519
ssh-add ~/.ssh/id_ed25519
ssh-keyscan github.com >> ~/.ssh/known_hosts

rm -rf "$SCOOPREPO"
git clone "ssh://git@github.com/Tobiichi-Origuchi/flix.git" "$SCOOPREPO"
cd "$SCOOPREPO"

cp "$WORKDIR/manifest/flix.json" ./bucket/

git config user.name "$SCOOP_GIT_NAME"
git config user.email "$SCOOP_GIT_EMAIL"

git add ./bucket/flix.json
if git diff --cached --quiet; then
  echo "Scoop bucket already up to date"
else
  git commit -m "Update Flix Windows to ${PKGVER}-${PKGREL}"
  git push
fi

echo "Done."
