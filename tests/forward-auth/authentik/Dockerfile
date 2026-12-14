# The identity provider of tests/forward-auth.sh with its blueprint, from the
# image of the Authentik release tests/forward-auth.sh names
# (tests/authentik-release.py); Authentik carries no tag latest, and the proxy
# outpost of tests/forward-auth/docker-compose.yml runs the same release
ARG AUTHENTIK_VERSION
FROM ghcr.io/goauthentik/server:${AUTHENTIK_VERSION}
COPY --chown=1000:1000 blueprints /blueprints/custom
USER 1000:1000
