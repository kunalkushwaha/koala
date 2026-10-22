# L08B: W09B4's setup on Linux, before its body (l08_run_suite.sh). The
# login-Keychain items are the manager's encrypted secret files, checked with
# the `security` shim; the setup's canaries, with this registry's password.
#   SECRET_NAME, LOGIN_FILE, keychain_leftovers   as the setup defined them
#   $RUN/secret-value, $RUN/registry-password      the canaries
#   $RUN/registry-audit.jsonl                      the registry's audit log
TAG="${TOKEN:0:8}"
SECRET_NAME="w09b4-$TAG"; LOGIN_FILE="$RUN/login-id"
python3 -c 'import secrets,sys; open(sys.argv[1],"w").write("w09b4-secret-" + secrets.token_hex(16))' "$RUN/secret-value"
cp /home/koala-test/registry-password "$RUN/registry-password"
chmod 600 "$RUN/secret-value" "$RUN/registry-password"
ln -sf /root/registry/audit.jsonl "$RUN/registry-audit.jsonl"
keychain_leftovers() {  # prints any Koala keychain item this run created
  [[ -n "$SECRET_NAME" ]] && security find-generic-password -s dev.koala.guest-secret.v1 -a "$SECRET_NAME" >/dev/null 2>&1 \
    && echo "secret $SECRET_NAME"
  if [[ -n "$LOGIN_FILE" && -s "$LOGIN_FILE" ]]; then
    security find-generic-password -s dev.koala.registry.v1 -a "$(cat "$LOGIN_FILE")" >/dev/null 2>&1 \
      && echo "registry-login $(cat "$LOGIN_FILE")"
  fi
  return 0
}
