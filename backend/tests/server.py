# The REAL server's configuration in a VM (backend flake: checks.x86_64-linux.server, dev-dashboard req 207):
# upstream SelfPrivacy's server configuration + nixos/sp-server.nix, for the made-up example.org.
import json
import re

def graphql(query: str) -> dict:
    token = machine.succeed("jq -r .api.token /etc/selfprivacy/secrets.json").strip()
    body = json.dumps({"query": query}).replace("'", "'\\''")
    answer = json.loads(machine.succeed(
        "curl --fail --silent --show-error --insecure "
        f"--header 'Authorization: Bearer {token}' --header 'Content-Type: application/json' "
        f"--data '{body}' https://api.example.org/graphql"))
    assert "errors" not in answer, answer
    return answer["data"]


machine.start()
machine.wait_for_unit("multi-user.target", timeout=900)
machine.wait_for_unit("nginx.service")
machine.wait_for_unit("kanidm.service")
machine.wait_for_unit("selfprivacy-api.service")

with subtest("the API answers through nginx (the ACME module's self-signed certificate)"):
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://api.example.org/api/version", timeout=300)

with subtest("the second way in, Tor (dev-dashboard req 209): an onion service only; its web server on 127.0.0.1:7443 answers the API"):
    # (the VM has no internet: Tor cannot publish the address, but makes the key and writes the address all the same)
    machine.wait_for_unit("tor.service")
    machine.wait_for_unit("selfprivacy-onion-cert.service")
    machine.wait_until_succeeds("test -s /var/lib/tor/hidden_service/hostname", timeout=120)
    onion = machine.succeed("cat /var/lib/tor/hidden_service/hostname").strip()
    assert re.fullmatch(r"[a-z2-7]{56}\.onion", onion), f"not an onion address: {onion!r}"
    machine.succeed("test \"$(stat -c %a:%U /var/lib/tor/hidden_service)\" = 700:tor")
    at = f"--connect-to ::127.0.0.1:7443 https://{onion}"   # (curl resolves no .onion name: RFC 7686)
    machine.succeed(f"curl --fail --silent --show-error --insecure {at}/api/version")
    token = machine.succeed("jq -r .api.token /etc/selfprivacy/secrets.json").strip()
    answer = json.loads(machine.succeed(
        f"curl --fail --silent --show-error --insecure --header 'Authorization: Bearer {token}' "
        f"--header 'Content-Type: application/json' --data '{{\"query\": \"{{ api {{ version }} }}\"}}' {at}/graphql"))
    assert answer.get("data", {}).get("api", {}).get("version"), answer
    machine.succeed(f"openssl s_client -connect 127.0.0.1:7443 -servername {onion} </dev/null 2>/dev/null"
                    f" | openssl x509 -noout -ext subjectAltName | grep -qF 'DNS:{onion}'")
    # no SOCKS port (the server is no Tor client); the onion's web server on loopback only (not 8443: upstream's ocserv)
    machine.fail("ss -Hltn | awk '{ print $4 }' | grep -qE ':9050$'")
    machine.succeed("test \"$(ss -Hltn 'sport = :7443' | awk '{ print $4 }' | sort -u)\" = 127.0.0.1:7443")

with subtest("the Tailscale route's one name (made up here) reaches the API; a name nobody set up gets upstream's 404"):
    # Funnel hands nginx the visitor's name, <machine>.<tailnet>.ts.net (nixos/sp-server.nix)
    machine.succeed("curl --fail --silent --show-error --insecure --resolve server.example-tailnet.ts.net:443:127.0.0.1"
                    " https://server.example-tailnet.ts.net/api/version")
    code = machine.succeed("curl --silent --insecure --output /dev/null --write-out '%{http_code}'"
                           " --resolve nobody.example.net:443:127.0.0.1 https://nobody.example.net/api/version").strip()
    assert code == "404", code

with subtest("Nextcloud is installed and answers at cloud."):
    # nextcloud-setup is a oneshot that restarts after a failure: it must have RUN, to the end, and not be starting again
    machine.wait_until_succeeds(
        "[ \"$(systemctl show -p ExecMainExitTimestampMonotonic --value nextcloud-setup.service)\" != 0 ]"
        " && [ \"$(systemctl show -p Result --value nextcloud-setup.service)\" = success ]"
        " && [ \"$(systemctl show -p ActiveState --value nextcloud-setup.service)\" != activating ]", timeout=900)
    machine.succeed("nextcloud-occ ldap:show-config --output=json | jq -e 'to_entries[] | select(.value.ldapHost == \"ldaps://127.0.0.1\")'")
    machine.succeed("nextcloud-occ app:list --output=json | jq -e '.enabled.user_oidc and .enabled.user_ldap'")
    status = json.loads(machine.wait_until_succeeds(
        "curl --fail --silent --show-error --insecure https://cloud.example.org/status.php", timeout=300))
    assert status.get("installed") is True, status
    print("Nextcloud", status.get("versionstring"))

with subtest("the API knows Nextcloud: enabled and running"):
    services = {s["id"]: s for s in graphql("query { services { allServices { id isEnabled status } } }")["services"]["allServices"]}
    print("services:", {k: (v["isEnabled"], v["status"]) for k, v in services.items()})
    assert services.get("nextcloud", {}).get("isEnabled") is True, services
    assert services["nextcloud"]["status"] == "ACTIVE", services

with subtest("a user made through the API lives in Kanidm, in Nextcloud's group"):
    made = graphql('mutation { users { createUser(user: {username: "alice"}) { success code message } } }')
    assert made["users"]["createUser"]["success"] is True, made
    names = [u["username"] for u in graphql("query { users { allUsers { username } } }")["users"]["allUsers"]]
    assert "alice" in names, names
    # Kanidm's own answer (the API reads it there): alice is in sp.full_users, and through it in sp.nextcloud.users — the
    # group Nextcloud's LDAP login filter and its OpenID scopes ask for. (Nextcloud's `ldap:search` cannot show her: upstream's
    # user filter ends in (name=%s), which Nextcloud fills in only at a login.)
    alice = graphql('query { users { getUser(username: "alice") { directmemberof memberof } } }')["users"]["getUser"]
    print("alice:", alice)
    groups = {g.split("@")[0] for g in alice["memberof"] or []}
    assert {"sp.full_users", "sp.nextcloud.users"} <= groups, alice
    link = graphql('mutation { users { generatePasswordResetLink(username: "alice") { success passwordResetLink } } }')
    link = link["users"]["generatePasswordResetLink"]
    assert link["success"] is True and link["passwordResetLink"].startswith("https://auth.example.org/"), link

with subtest("Nextcloud's login button leads to Kanidm (it read Kanidm's OpenID settings over HTTPS)"):
    to = machine.succeed(
        "curl --silent --insecure --output /dev/null --write-out '%{http_code} %{redirect_url}' "
        "https://cloud.example.org/apps/user_oidc/login/1").strip()
    print("login:", to)
    code, _, where = to.partition(" ")
    assert code in ("302", "303") and where.startswith("https://auth.example.org/ui/oauth2"), to

with subtest("the plug pulled: empty certificate files (as a power cut leaves them) are made again, the API answers"):
    machine.succeed("for f in /var/lib/acme/.minica/key.pem /var/lib/acme/.minica/cert.pem /var/lib/acme/example.org/*.pem; do : > $f; done")
    machine.crash()
    machine.start()
    machine.wait_for_unit("nginx.service", timeout=600)
    machine.wait_for_unit("selfprivacy-api.service")
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://api.example.org/api/version", timeout=300)
    machine.succeed("test -s /var/lib/acme/.minica/key.pem && test -s /var/lib/acme/example.org/cert.pem")
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://cloud.example.org/status.php", timeout=300)

with subtest("after the power cut: the same onion address, and it still answers"):
    machine.wait_for_unit("tor.service")
    machine.wait_for_unit("selfprivacy-onion-cert.service")
    assert machine.succeed("cat /var/lib/tor/hidden_service/hostname").strip() == onion, "a new onion address after the power cut"
    machine.wait_until_succeeds(f"curl --fail --silent --show-error --insecure {at}/api/version", timeout=120)

with subtest("no unit failed"):
    failed = machine.succeed("systemctl list-units --failed --no-legend --plain")
    assert not failed.strip(), f"failed units:\n{failed}"
