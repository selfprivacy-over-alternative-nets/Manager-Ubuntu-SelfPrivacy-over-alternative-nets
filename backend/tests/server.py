# The REAL server's configuration in a VM (backend flake: checks.x86_64-linux.server, dev-dashboard req 207): upstream SelfPrivacy's
# server configuration (our fork: selfprivacy-nixos-config) + nixos/sp-server.nix, for the made-up example.org, as our install
# line installs it: Tor on, Nextcloud with an onion address of its own (req 214). Helpers: tests/server_lib.py.

machine.start()
machine.wait_for_unit("multi-user.target", timeout=900)
machine.wait_for_unit("nginx.service")
machine.wait_for_unit("kanidm.service")
machine.wait_for_unit("selfprivacy-api.service")

with subtest("the API answers through nginx (the ACME module's self-signed certificate)"):
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://api.example.org/api/version", timeout=300)

with subtest("the API's first start adds no input the stick's flake.lock does not pin (dev-dashboard req 215)"):
    first_start_adds_no_input()

with subtest("monitoring runs from the first start and answers the app's Resource usage (dev-dashboard req 218)"):
    monitoring_answers()

with subtest("Tor (dev-dashboard req 209, 214): an onion service only; the API's onion answers the API, for its address only"):
    machine.wait_for_unit("tor.service")
    api_onion = onion_of("selfprivacy-api")
    machine.succeed("test \"$(stat -c %a:%U /var/lib/tor/onion/selfprivacy-api)\" = 700:tor")
    onion_answers("selfprivacy-api", "/api/version")
    token = machine.succeed("jq -r .api.token /etc/selfprivacy/secrets.json").strip()
    answer = json.loads(machine.succeed(
        f"curl --fail --silent --show-error --insecure --header 'Authorization: Bearer {token}' "
        f"--header 'Content-Type: application/json' --data '{{\"query\": \"{{ api {{ version }} }}\"}}' "
        f"{at_onion('selfprivacy-api', api_onion)}/graphql"))
    assert answer.get("data", {}).get("api", {}).get("version"), answer
    # what the public name keeps to itself, the onion too
    assert http_code(f"{at_onion('selfprivacy-api', api_onion)}/internal") == "403"
    # no SOCKS port: the server is no Tor client
    machine.fail("ss -Hltn | awk '{ print $4 }' | grep -qE ':9050$'")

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

with subtest("Nextcloud has an onion address of its own (its `onion` setting), answering for that address only"):
    nc_onion = onion_of("nextcloud")
    assert nc_onion != api_onion, "Nextcloud and the API share an onion address"
    status = json.loads(onion_answers("nextcloud", "/status.php"))
    assert status.get("installed") is True, status
    # Nextcloud trusts the onion name (trusted_domains: *.onion; nginx lets only the real address through)
    page = machine.succeed(f"curl --silent --insecure --output /dev/null --write-out '%{{http_code}}' {at_onion('nextcloud', nc_onion)}/login").strip()
    assert page in ("200", "302", "303"), f"Nextcloud's login page over its onion: {page}"

with subtest("the API knows Nextcloud: enabled and running"):
    services = {s["id"]: s for s in graphql("query { services { allServices { id isEnabled status } } }")["services"]["allServices"]}
    print("services:", {k: (v["isEnabled"], v["status"]) for k, v in services.items()})
    assert services.get("nextcloud", {}).get("isEnabled") is True, services
    assert services["nextcloud"]["status"] == "ACTIVE", services

with subtest("the API tells the app both onion addresses: its own (Server ▸ Settings) and Nextcloud's link"):
    told = api_tor()
    print("the API on Tor:", told)
    assert told["tor"] == {"enable": True, "onionAddress": api_onion}, told
    assert told["onionUrls"].get("nextcloud") == f"https://{nc_onion}", told
    others = {k: v for k, v in told["onionUrls"].items() if k not in ("nextcloud", "selfprivacy-api")}
    assert not any(others.values()), f"an onion link for a service without an onion: {others}"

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
    machine.succeed(": > /var/lib/selfprivacy-onion/nextcloud/key.pem")
    machine.crash()
    machine.start()
    machine.wait_for_unit("nginx.service", timeout=600)
    machine.wait_for_unit("selfprivacy-api.service")
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://api.example.org/api/version", timeout=300)
    machine.succeed("test -s /var/lib/acme/.minica/key.pem && test -s /var/lib/acme/example.org/cert.pem")
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://cloud.example.org/status.php", timeout=300)

with subtest("after the power cut: the same onion addresses, a damaged certificate made again, and both still answer"):
    machine.wait_for_unit("tor.service")
    assert onion_of("selfprivacy-api") == api_onion, "a new address for the API after the power cut"
    assert onion_of("nextcloud") == nc_onion, "a new address for Nextcloud after the power cut"
    onion_answers("selfprivacy-api", "/api/version")
    onion_answers("nextcloud", "/status.php")

with subtest("the server's screen names the second way in"):
    machine.succeed("grep -q 'Over Tor too' /etc/issue")

with subtest("no unit failed"):
    no_failed_units()
