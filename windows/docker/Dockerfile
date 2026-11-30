FROM ghcr.io/srl-labs/vrnetlab-base:0.3.0

ARG IMAGE
ARG VERSION=windows11
ENV VERSION=${VERSION}

RUN apt-get update -qy \
    && apt-get install -y --no-install-recommends swtpm swtpm-tools \
    && rm -rf /var/lib/apt/lists/*

COPY $IMAGE* /
COPY *.py /

EXPOSE 22 3389 5000 10000-10099
