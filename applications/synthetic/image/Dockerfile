FROM docker.io/library/alpine:3.22 AS certificates

# Retrieve the Amazon RDS trust bundle during image construction.
RUN apk add --no-cache curl \
    && curl --fail --silent --show-error --max-time 30 \
        --output /rds-global-bundle.pem \
        https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem \
    && grep -q '^-----BEGIN CERTIFICATE-----' /rds-global-bundle.pem

FROM docker.io/library/alpine:3.22

# Install the PostgreSQL client without the database server.
RUN apk add --no-cache postgresql16-client

COPY --from=certificates --chmod=0444 /rds-global-bundle.pem \
    /etc/ssl/certs/rds-global-bundle.pem

COPY --chmod=0555 run.sh /usr/local/bin/synthetic-job

USER 65534:65534

ENTRYPOINT ["/usr/local/bin/synthetic-job"]