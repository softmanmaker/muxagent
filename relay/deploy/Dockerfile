FROM alpine:3.23
COPY --chmod=0555 muxagent-relay /usr/local/bin/muxagent-relay
USER 65534:65534
ENTRYPOINT ["/usr/local/bin/muxagent-relay"]
