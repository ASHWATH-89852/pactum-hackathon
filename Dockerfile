FROM ruby:3.2-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends sqlite3 \
    && rm -rf /var/lib/apt/lists/*

RUN gem install webrick --no-document

WORKDIR /app

COPY bin ./bin
COPY lib ./lib
COPY public ./public
COPY test ./test
COPY README.md .env.example ./

RUN mkdir -p /app/data /app/uploads \
    && chmod +x /app/bin/server

ENV HOST=0.0.0.0
ENV PORT=4567
ENV DB_PATH=/app/data/promise_ledger.sqlite3

EXPOSE 4567

CMD ["/app/bin/server"]
