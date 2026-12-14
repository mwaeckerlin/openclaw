# The identity provider of tests/oidc.sh with the blueprint of its test client,
# from the image of the Authentik release tests/oidc.sh names
# (tests/authentik-release.py); Authentik carries no tag latest
ARG AUTHENTIK_VERSION
FROM ghcr.io/goauthentik/server:${AUTHENTIK_VERSION}
COPY --chown=1000:1000 blueprints /blueprints/custom
USER 1000:1000
