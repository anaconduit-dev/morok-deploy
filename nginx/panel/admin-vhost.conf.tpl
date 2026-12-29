# /etc/nginx/conf.d/morok-panel.conf - admin UI, REST API and subscriptions (https).
# Reached only through the stream block, with a PROXY protocol header.
#
# Hidden admin UI: the panel (ADMIN_PATH set) serves the UI only under /<random path>/ and answers
# every other URL, except subscription links, with the made-up status 599. nginx turns that into the
# decoy site, so the root and any guessed path look like an ordinary website.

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

    proxy_intercept_errors on;
    error_page 599 = @decoy;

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

    # "/" gets the start page, other unknown paths the decoy's own 404 page.
    location @decoy {
        root /var/www/morok-decoy;
        error_page 404 /404.html;
        try_files $uri/index.html $uri =404;
    }
    location = /404.html {
        internal;
        root /var/www/morok-decoy;
    }
}
