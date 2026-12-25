#!/usr/bin/env bash
# 生成发布专用的自签名证书,备份到本机,再上传到 GitHub(Secrets 与变量)。
# 私钥不进登录钥匙串,也不进仓库。换证书会让所有用户重新授权,所以只生成一次。
# 用法:tools/make-release-cert.sh        已有备份时不重新生成,只重新上传那一份
#       NO_UPLOAD=1 tools/make-release-cert.sh   只生成和备份
set -euo pipefail

REPO="DefensiveSniper/Waisland"
NAME="Waisland Release Signing"
DIR="${WAISLAND_CERT_DIR:-$HOME/.config/waisland/release-cert}"
P12="$DIR/waisland-release.p12"
OSSL=/usr/bin/openssl

umask 077
mkdir -p "$DIR"

if [ -f "$P12" ]; then
  echo "▶ 使用已有备份:$P12"
  read -rsp "输入它的密码:" P12_PASSWORD; echo
else
  read -rsp "给证书备份设一个密码(至少 12 位):" P12_PASSWORD; echo
  read -rsp "再输一遍:" again; echo
  [ "$P12_PASSWORD" = "$again" ] || { echo "✗ 两次输入不一致"; exit 1; }
  [ "${#P12_PASSWORD}" -ge 12 ] || { echo "✗ 密码太短"; exit 1; }
fi
export P12_PASSWORD

if [ ! -f "$P12" ]; then
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  cat > "$TMP/cfg.conf" <<CONF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CONF
  "$OSSL" req -x509 -newkey rsa:3072 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
    -days 7300 -nodes -config "$TMP/cfg.conf" 2>/dev/null
  "$OSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
    -out "$TMP/id.p12" -passout env:P12_PASSWORD -name "$NAME"
  mv "$TMP/id.p12" "$P12"
fi

CERT="$("$OSSL" pkcs12 -in "$P12" -nokeys -passin env:P12_PASSWORD 2>/dev/null)" ||
  { echo "✗ 密码不对,或备份文件已损坏"; exit 1; }
SHA1="$("$OSSL" x509 -noout -fingerprint -sha1 <<<"$CERT" | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f')"
echo "✓ 证书:$NAME"
echo "  $("$OSSL" x509 -noout -enddate <<<"$CERT")"
echo "  SHA-1:$SHA1"

if [ -z "${NO_UPLOAD:-}" ]; then
  base64 -i "$P12" | gh secret set WAISLAND_SIGN_P12 -R "$REPO"
  printf '%s' "$P12_PASSWORD" | gh secret set WAISLAND_SIGN_P12_PASSWORD -R "$REPO"
  gh variable set WAISLAND_SIGN_CERT_SHA1 -R "$REPO" --body "$SHA1"
fi

echo "✓ 备份在 $P12"
echo "  把它复制到这台 Mac 之外的地方,密码存进密码管理器。GitHub 上的 Secrets 取不回来。"
