#!/usr/bin/env bash
# Create a stable self-signed code-signing identity in the login keychain.
#
# Why: ad-hoc signatures (`codesign -s -`) have no stable identity, so macOS TCC
# keys Accessibility/Screen-Recording grants on the cdhash, which changes every
# rebuild — the grant silently stops working. A self-signed cert gives a stable
# designated requirement, so the grant persists. The cert is untrusted by
# Gatekeeper (CSSMERR_TP_NOT_TRUSTED) but codesign can still sign with it, and
# TCC honors it. Run once per machine. Idempotent.
set -euo pipefail

NAME="${WAISLAND_SIGN_ID:-Waisland Dev Signing}"
if security find-identity -p codesigning 2>/dev/null | grep -q "$NAME"; then
  echo "✅ identity '$NAME' already present — nothing to do"
  exit 0
fi

# Homebrew openssl supports -legacy (needed so macOS `security` can read the
# PKCS#12 MAC); fall back to system openssl otherwise.
OSSL=/usr/bin/openssl
[ -x /opt/homebrew/bin/openssl ] && OSSL=/opt/homebrew/bin/openssl
echo "▶ using $OSSL ($("$OSSL" version))"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg.conf" <<EOF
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
EOF

"$OSSL" req -x509 -newkey rsa:2048 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 3650 -nodes -config "$TMP/cfg.conf" >/dev/null 2>&1
# 临时 p12 密码随机生成(p12 只存活在 mktemp 目录、trap 即删)——不硬编码签名材料密码。
PW="$("$OSSL" rand -hex 16)"
"$OSSL" pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -out "$TMP/id.p12" -passout "pass:$PW" -name "$NAME" >/dev/null 2>&1 \
  || "$OSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
       -out "$TMP/id.p12" -passout "pass:$PW" -name "$NAME" >/dev/null 2>&1

# 仅授权 codesign 使用该私钥(-T /usr/bin/codesign),不再用 -A 全局授权——后者会让
# 任何进程都能用此 key 伪造 Waisland 签名并继承其 Accessibility/Automation TCC 授权。
# 首次 codesign 可能弹一次钥匙串授权,点「始终允许」即可(一次点击换掉全局授权隐患)。
security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PW" -T /usr/bin/codesign

echo "✅ created identity:"
security find-identity -p codesigning | grep "$NAME"
echo "   (CSSMERR_TP_NOT_TRUSTED is expected for a self-signed cert; signing still works)"
