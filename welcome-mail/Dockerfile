FROM debian:bookworm-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl python3 python3-ldap python3-pyasn1 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY welcome.py share_link.py template.txt ./
CMD ["python3", "-B", "welcome.py"]
