# The dev-agent image for the compose dev profile: a seat for the genkan CLI
# and the keenetic tooling. The docker CLI is the base because bin/genkan
# reaches the database with docker exec, exactly as it does on a host; the
# rest is what bin/genkan-enforce and the keenetic client library need
# (curl, jq, python3 for the challenge-response hash).
FROM docker:27-cli
RUN apk add --no-cache bash curl jq python3
WORKDIR /repo
CMD ["sleep", "infinity"]
