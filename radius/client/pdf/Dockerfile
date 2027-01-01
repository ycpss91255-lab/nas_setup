FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends pandoc weasyprint fonts-noto-cjk && rm -rf /var/lib/apt/lists/*
ENV LANG=C.UTF-8 SOURCE_DATE_EPOCH=1704067200 PYTHONHASHSEED=0
COPY md2pdf.sh links.lua style.css /opt/kit-pdf/
ENTRYPOINT ["bash", "/opt/kit-pdf/md2pdf.sh"]
