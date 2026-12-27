# /etc/nginx/conf.d/morok-selfsteal.conf - the Reality "dest": a real site with a real certificate.
# Only Xray talks to it (plain TLS on loopback, no PROXY protocol) when a visitor is not a Reality
# client. TLS 1.3 and HTTP/2 are required so the handshake looks like a normal modern site.

server {
    listen 127.0.0.1:9443 ssl@HTTP2_PARAM@;
    @HTTP2_DIRECTIVE@
    server_name @SELFSTEAL_DOMAIN@;
    server_tokens off;
    access_log off;

    ssl_certificate     /etc/letsencrypt/live/@SELFSTEAL_DOMAIN@/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/@SELFSTEAL_DOMAIN@/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:MOROK_SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    root /var/www/morok-decoy;
    index index.html;
    location / { try_files $uri $uri/ =404; }
    error_page 404 /404.html;
    location = /404.html { internal; }
}
