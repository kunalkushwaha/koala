"""The live view's password check, as a websockify auth plugin.

start.sh runs websockify with `--auth-plugin view_auth.ViewPassword --web-auth`,
so the noVNC page and its WebSocket both need HTTP basic authentication: the
user `koala` and the password in RESEARCH_VIEW_PASSWORD (the template's
`screen-secret`). Reading it from the environment keeps it off websockify's
command line.
"""
import hmac
import os

from websockify.auth_plugins import BasicHTTPAuth


class ViewPassword(BasicHTTPAuth):
    def __init__(self, src=None):
        super().__init__(src)

    def validate_creds(self, username, password):
        expected = os.environ.get("RESEARCH_VIEW_PASSWORD", "")
        if not expected or username != "koala":
            return False
        return hmac.compare_digest(password.encode(), expected.encode())
