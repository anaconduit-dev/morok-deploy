# /etc/nginx/modules-enabled/99-morok-stream.conf
# nginx owns public 443 and routes by the TLS SNI without terminating anything:
#   Self-Steal domain -> Xray (Reality inbound on loopback); whatever Xray does not recognise as its
#                        client is forwarded to the decoy vhost on 127.0.0.1:9443 (Reality "dest")
#   host domain / anything else -> decoy vhost on 127.0.0.1:7443
# Both upstreams get the real client address in a PROXY protocol header (enable "accept proxy
# protocol" on the Xray inbound).

stream {
    map $ssl_preread_server_name $morok_upstream {
        hostnames;
        @SELFSTEAL_DOMAIN@  morok_reality;
        @HOST_DOMAIN@       morok_http;
        default             morok_http;
    }

    upstream morok_reality { server 127.0.0.1:@REALITY_PORT@; }
    upstream morok_http    { server 127.0.0.1:7443; }

    server {
        listen 443;
        @IPV6@listen [::]:443;
        ssl_preread on;
        proxy_pass $morok_upstream;
        proxy_protocol on;
        proxy_connect_timeout 5s;
        proxy_timeout 1h;
        proxy_socket_keepalive on;
    }
}
