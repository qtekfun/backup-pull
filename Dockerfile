FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
# upgrade: the base image is published less often than the fixes of its packages.
# Without versions: the pinned base decides the branch, and Alpine keeps only the last build of each package
# hadolint ignore=DL3018
RUN apk upgrade --no-cache && apk add --no-cache bash coreutils curl findutils grep openssh-client-default openssh-keygen rsync tzdata
COPY pull.sh /usr/local/bin/pull
RUN chmod 0755 /usr/local/bin/pull
ENTRYPOINT ["/usr/local/bin/pull"]
CMD ["loop"]
