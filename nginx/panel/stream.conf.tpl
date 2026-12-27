# /etc/nginx/modules-enabled/99-morok-stream.conf
# nginx owns public 443 and routes by the TLS SNI without terminating anything:
#   admin domain -> https vhost on 127.0.0.1:7443 (terminates TLS, proxies to the panel)
#   gRPC domain  -> the panel's gRPC server (mTLS with the panel's own CA must reach it untouched)
#   anything else -> connection refused (nothing listens on the discard port)
# The real client address travels to the vhost in a PROXY protocol header.

stream {
    map $ssl_preread_server_name $morok_upstream {
        hostnames;
        @GRPC_DOMAIN@   morok_grpc;
        @ADMIN_DOMAIN@  morok_http;
        default         morok_reject;
    }

    upstream morok_grpc   { server 127.0.0.1:7445; }
    upstream morok_http   { server 127.0.0.1:7443; }
    upstream morok_reject { server 127.0.0.1:9; }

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

    # The gRPC server does not speak PROXY protocol: this hop removes the header again.
    server {
        listen 127.0.0.1:7445 proxy_protocol;
        proxy_pass 127.0.0.1:@GRPC_PORT@;
        proxy_socket_keepalive on;
        proxy_timeout 1h;
    }
}
