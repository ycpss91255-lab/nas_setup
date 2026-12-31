FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl python3 python3-ldap python3-pyasn1 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY welcome.py share_link.py template.txt ./
CMD ["python3", "-B", "welcome.py"]
