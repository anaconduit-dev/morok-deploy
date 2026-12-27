#!/bin/sh
# Installed as /etc/letsencrypt/renewal-hooks/deploy/morok-reload-nginx.sh.
# certbot runs it after a certificate was actually renewed.
set -e
nginx -t
systemctl reload nginx
