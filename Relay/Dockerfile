# Build from the repository root, because the relay uses the shared HealthPaneKit package:
#   docker build -f Relay/Dockerfile -t healthpane-relay .

FROM swift:6.2-noble AS build
WORKDIR /src
COPY HealthPaneKit HealthPaneKit
COPY Relay Relay
WORKDIR /src/Relay
RUN swift build -c release --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/healthpane-relay" /healthpane-relay

FROM ubuntu:noble
# A fixed user ID, so a host folder mounted into the container can be given to this user (docs/self-hosting.md).
RUN useradd --system --uid 10001 --create-home relay && mkdir /data && chown relay /data
COPY --from=build /healthpane-relay /usr/local/bin/healthpane-relay
USER relay
ENV RELAY_DATABASE=/data/relay.sqlite
VOLUME /data
EXPOSE 8080
CMD ["healthpane-relay"]
