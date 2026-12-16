FROM alpine:3.23.8
RUN apk add --no-cache dnsmasq=2.91-r1
RUN mkdir -p /var/lib/dnsmasq
ENTRYPOINT ["dnsmasq", "--keep-in-foreground", "--log-facility=-", "--conf-file=/etc/dnsmasq.conf"]
