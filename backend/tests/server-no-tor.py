# The server with Tor OFF (backend flake: checks.x86_64-linux.server-no-tor; the install line's --no-tor, dev-dashboard req 214),
# then switched on and off again while it runs — what the rebuild after the app's switch does (the specialisation `tor` stands in
# for that rebuild: a test VM has no internet). Helpers: tests/server_lib.py.

machine.start()
machine.wait_for_unit("multi-user.target", timeout=900)
machine.wait_for_unit("nginx.service")
machine.wait_for_unit("selfprivacy-api.service")


def public_names_answer():
    machine.wait_until_succeeds("curl --fail --silent --show-error --insecure https://api.example.org/api/version", timeout=300)
    status = json.loads(machine.wait_until_succeeds(
        "curl --fail --silent --show-error --insecure https://cloud.example.org/status.php", timeout=300))
    assert status.get("installed") is True, status


def no_tor():
    machine.fail("systemctl cat tor.service")                       # not even the unit
    machine.fail("pgrep -x tor")
    machine.fail("ss -Hltn | awk '{ print $4 }' | grep -qE ':(9050|74[0-9][0-9])$'")
    machine.fail("grep -q 'Over Tor too' /etc/issue")


with subtest("Tor off: no Tor, no onion address, no onion web server — and the public names answer"):
    machine.wait_until_succeeds(
        "[ \"$(systemctl show -p Result --value nextcloud-setup.service)\" = success ]"
        " && [ \"$(systemctl show -p ActiveState --value nextcloud-setup.service)\" != activating ]", timeout=900)
    public_names_answer()
    no_tor()
    machine.fail("test -e /var/lib/tor")                               # Tor never ran on this server
    told = api_tor()
    assert told["tor"] == {"enable": False, "onionAddress": None}, told
    assert not any(told["onionUrls"].values()), told

with subtest("the app's switches, through the API: Tor on, Nextcloud's onion on — written into userdata.json"):
    assert change_tor(True)["onionAddress"] is None                    # no address until the rebuild has made one
    made = graphql('mutation { services { setServiceConfiguration(input: {serviceId: "nextcloud", configuration: {onion: true}})'
                   " { success code message } } }")["services"]["setServiceConfiguration"]
    assert made["success"] is True, made
    machine.succeed("jq -e '.modules.nextcloud.onion == true' /etc/nixos/userdata.json")

with subtest("Tor switched on while the server runs: both onions come, the public names keep answering"):
    machine.succeed("/run/current-system/specialisation/tor/bin/switch-to-configuration test >&2")
    machine.wait_for_unit("tor.service")
    api_onion = onion_of("selfprivacy-api")
    onion_answers("selfprivacy-api", "/api/version")
    nc_onion = onion_of("nextcloud")
    assert json.loads(onion_answers("nextcloud", "/status.php")).get("installed") is True
    public_names_answer()
    no_failed_units()
    told = api_tor()
    assert told["tor"] == {"enable": True, "onionAddress": api_onion}, told
    assert told["onionUrls"].get("nextcloud") == f"https://{nc_onion}", told

with subtest("Tor switched off again: Tor and the onion web servers go; the addresses are kept for the next time"):
    assert change_tor(False)["onionAddress"] is None                   # the API stops telling the address at once
    machine.succeed("/run/booted-system/bin/switch-to-configuration test >&2")
    machine.wait_until_fails("pgrep -x tor", timeout=60)
    no_tor()
    machine.succeed("test -s /var/lib/tor/onion/selfprivacy-api/hostname && test -s /var/lib/tor/onion/nextcloud/hostname")
    told = api_tor()
    assert told["tor"] == {"enable": False, "onionAddress": None}, told
    assert not any(told["onionUrls"].values()), told
    public_names_answer()
    no_failed_units()

with subtest("on again: the same two addresses"):
    # the running system has no Tor until the rebuild: no address yet (the app says it comes with the rebuild)
    assert change_tor(True)["onionAddress"] is None
    machine.succeed("/run/current-system/specialisation/tor/bin/switch-to-configuration test >&2")
    machine.wait_for_unit("tor.service")
    assert onion_of("selfprivacy-api") == api_onion and onion_of("nextcloud") == nc_onion, "new onion addresses after off and on"
    onion_answers("selfprivacy-api", "/api/version")
    onion_answers("nextcloud", "/status.php")
    told = api_tor()
    assert told["tor"] == {"enable": True, "onionAddress": api_onion}, told          # the address Tor kept
    assert told["onionUrls"].get("nextcloud") == f"https://{nc_onion}", told
    public_names_answer()
    no_failed_units()

with subtest("Tor on in userdata.json, but the running system has none (as after picking upstream's update channel): no address"):
    machine.succeed("/run/booted-system/bin/switch-to-configuration test >&2")     # a configuration without Tor
    machine.wait_until_fails("pgrep -x tor", timeout=60)
    machine.succeed("jq -e '.tor.enable == true' /etc/nixos/userdata.json")
    told = api_tor()
    assert told["tor"] == {"enable": True, "onionAddress": None}, told              # it would lead nowhere
    assert not any(told["onionUrls"].values()), told
    public_names_answer()
