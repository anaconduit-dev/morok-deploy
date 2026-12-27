# /etc/nginx/conf.d/morok-host.conf - the node's own domain and the default for every other name:
# the same decoy site, so the server looks like an ordinary web host. Reached through the stream
# block with a PROXY protocol header.

server {
    listen 127.0.0.1:7443 ssl@HTTP2_PARAM@ proxy_protocol default_server;
    @HTTP2_DIRECTIVE@
    server_name @HOST_DOMAIN@;
    server_tokens off;
    access_log off;

    ssl_certificate     /etc/letsencrypt/live/@HOST_DOMAIN@/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/@HOST_DOMAIN@/privkey.pem;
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
