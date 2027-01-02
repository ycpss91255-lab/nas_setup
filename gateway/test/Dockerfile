ARG UBUNTU=26.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && apt-get install -y --no-install-recommends bats python3 curl jq util-linux
WORKDIR /repo
