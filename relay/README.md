# WAI Mobile Bridge Relay (v2)

轻量公网 WebSocket 密文转发器，支持 Mac 桌面端与多台移动设备（iPhone + Apple Watch 蜂窝直连）独立端到端加密通信。

## 安全模型
- 所有业务消息均在端侧用 X25519 + HKDF-SHA256 + ChaCha20-Poly1305 加密，本服务仅读取外层路由字段（`deviceId`、`targetDeviceId`、`connId`）。
- 本服务在内存里为每台 iPhone 存一份「已关闭侧聊」首页密文（`historyCache`，单份上限 256KB），只接受岛侧写入，设备上线即下发，解绑时由岛侧清除。该密文用设备长期密钥派生的子密钥加密，没有前向保密，只含会话标题与时间。
- 握手阶段拒绝带 `Origin` 头的浏览器连接；默认仅绑定 `127.0.0.1`，公网部署必须由 Caddy / Nginx 终止 TLS 并配置高熵 `WAISLAND_RELAY_TOKEN`。

## 本地运行
```bash
cd relay
npm install
node relay.mjs 8787
```

## VPS 生产部署（systemd）

1. 将 `relay/` 目录上传到服务器 `/opt/waisland-relay` 并安装依赖：
```bash
sudo mkdir -p /opt/waisland-relay
sudo useradd --system --no-create-home --shell /usr/sbin/nologin waisland || true
# 上传 relay.mjs 与 package.json 后：
cd /opt/waisland-relay && sudo npm install --omit=dev
sudo chown -R waisland:waisland /opt/waisland-relay
```

2. 生成高熵 token 并写入环境变量文件：
```bash
echo "WAISLAND_RELAY_TOKEN=$(openssl rand -hex 24)" | sudo tee /etc/waisland-relay.env > /dev/null
sudo chmod 600 /etc/waisland-relay.env
```

3. 安装并启动 systemd 服务：
```bash
sudo cp /opt/waisland-relay/waisland-relay.service /etc/systemd/system/waisland-relay.service
sudo systemctl daemon-reload
sudo systemctl enable --now waisland-relay
sudo systemctl status waisland-relay
```

## 反向代理配置（二选一）

### 方式 A：Caddy（推荐，自动签发并续期 Let's Encrypt TLS 证书）
Caddy 原生透传 WebSocket 升级头，只需在 `/etc/caddy/Caddyfile` 中加入：

```caddyfile
relay.example.com {
    @bridge path /bridge*
    handle @bridge {
        reverse_proxy 127.0.0.1:8787 {
            flush_interval -1
        }
    }
    respond 404
}
```

重载生效：
```bash
sudo caddy validate --config /etc/caddy/Caddyfile
sudo systemctl reload caddy
```

### 方式 B：Nginx（可挂在现有 HTTPS 域名的子路径下）
在已有 `server { listen 443 ssl http2; ... }` 块中添加：

```nginx
location /bridge {
    # 避免将 query 中的 token 写入明文访问日志
    access_log off;

    proxy_pass http://127.0.0.1:8787;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;

    # 配合 relay 30s 心跳，避免空闲长连接被默认 60s 超时掐断
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_buffering off;
}
```

重载生效：
```bash
sudo nginx -t && sudo systemctl reload nginx
```

## 客户端配置
在 WAI 桌面端 **设置 ▸ 移动设备** 中填入：
```text
wss://<你的域名>/bridge?token=<WAISLAND_RELAY_TOKEN>
```
保存连接后点击「开始配对」，用 iPhone 扫码即可自动带入中转地址、配对码与本机指纹。
