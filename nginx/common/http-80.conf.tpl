# /etc/nginx/conf.d/morok-http.conf - port 80: ACME http-01 challenges and the redirect to https.
# Safe to install before any certificate exists (it references none).

server {
    listen 80;
    @IPV6@listen [::]:80;
    server_name @DOMAINS@;
    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/morok-acme;
        default_type text/plain;
        try_files $uri =404;
    }

    location / {
        return 301 https://$host$request_uri;
    }
}

# Any other Host (scanners hitting the bare IP): no answer at all.
server {
    listen 80 default_server;
    @IPV6@listen [::]:80 default_server;
    server_name _;
    return 444;
}
