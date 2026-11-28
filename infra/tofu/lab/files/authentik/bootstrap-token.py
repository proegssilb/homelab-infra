# Run inside `ak shell` by the push (tofu/lab/authentik.tf), after the line `KEY = '...'` that
# the push prepends (Bitwarden env/AUTHENTIK_TOKEN, never written into this file).
# Makes sure the API token Tofu's authentik provider uses exists: needed on a fresh database
# (rebuild from scratch); an existing token is left as it is.
from authentik.core.models import Token, TokenIntents, User

_, created = Token.objects.get_or_create(
    identifier="tofu-bootstrap",
    defaults={
        "user": User.objects.get(username="akadmin"),
        "intent": TokenIntents.INTENT_API,
        "expiring": False,
        "key": KEY,  # noqa: F821 (prepended by the push)
    },
)
print("tofu-bootstrap token:", "created" if created else "already there")
