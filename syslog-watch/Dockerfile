FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY syslog_watch.py /tmp/
RUN cp /tmp/syslog_watch.py ./ && chmod 644 syslog_watch.py
CMD ["python3", "-B", "syslog_watch.py"]
