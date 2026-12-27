# /etc/nginx/conf.d/morok-panel.conf - admin UI, REST API and subscriptions (https).
# Reached only through the stream block, with a PROXY protocol header.

server {
    listen 127.0.0.1:7443 ssl@HTTP2_PARAM@ proxy_protocol default_server;
    @HTTP2_DIRECTIVE@
    server_name @ADMIN_DOMAIN@;
    server_tokens off;

    ssl_certificate     /etc/letsencrypt/live/@ADMIN_DOMAIN@/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/@ADMIN_DOMAIN@/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:MOROK_SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;

    # The peer is the local stream block; the visitor's address is in the PROXY header.
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    client_max_body_size 2m;

    location / {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        # Overwritten, not appended: a client-supplied X-Forwarded-For must never reach the panel.
        proxy_set_header X-Forwarded-For $proxy_protocol_addr;
        proxy_set_header X-Real-IP $proxy_protocol_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 60s;
    }
}
