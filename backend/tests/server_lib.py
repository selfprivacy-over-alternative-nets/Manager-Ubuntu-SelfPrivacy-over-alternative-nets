# What both server VM tests (backend flake: checks.x86_64-linux.server and server-no-tor) use.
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


# The onions (selfprivacy-nixos-config tor/tor.nix): one per service, its address made by Tor in /var/lib/tor/onion/<id>,
# its web server on a loopback port of its own — the API's 7443, the next service's 7444. (The VM has no internet: Tor cannot
# publish an address, but makes the key and writes the address all the same.)
ONION_PORTS = {"selfprivacy-api": 7443, "nextcloud": 7444}


def onion_of(name: str) -> str:
    machine.wait_until_succeeds(f"test -s /var/lib/tor/onion/{name}/hostname", timeout=120)
    address = machine.succeed(f"cat /var/lib/tor/onion/{name}/hostname").strip()
    assert re.fullmatch(r"[a-z2-7]{56}\.onion", address), f"not an onion address: {address!r}"
    return address


def at_onion(name: str, address: str) -> str:
    # curl resolves no .onion name (RFC 7686): it is sent straight to the onion's web server, as Tor hands it over
    return f"--connect-to ::127.0.0.1:{ONION_PORTS[name]} https://{address}"


def http_code(args: str) -> str:
    return machine.succeed(f"curl --silent --insecure --output /dev/null --write-out '%{{http_code}}' {args}").strip()


def onion_answers(name: str, path: str) -> str:
    """The onion `name`: its own web server answers for its address, with a certificate for that address, and refuses
    any other name (421: nginx lets only that address through)."""
    machine.wait_for_unit(f"selfprivacy-onion-{name}.service")
    address = onion_of(name)
    port = ONION_PORTS[name]
    body = machine.wait_until_succeeds(f"curl --fail --silent --show-error --insecure {at_onion(name, address)}{path}", timeout=120)
    machine.succeed(f"openssl s_client -connect 127.0.0.1:{port} -servername {address} </dev/null 2>/dev/null"
                    f" | openssl x509 -noout -ext subjectAltName | grep -qF 'DNS:{address}'")
    other = "a" * 56 + ".onion"
    code = http_code(f"--connect-to ::127.0.0.1:{port} https://{other}{path}")
    assert code == "421", f"{name}'s onion answered {code} for another name"
    machine.succeed(f"test \"$(ss -Hltn 'sport = :{port}' | awk '{{ print $4 }}' | sort -u)\" = 127.0.0.1:{port}")
    return body


def api_tor() -> dict:
    """What the API says about Tor (our API fork, req 214): its switch and its onion address, each service's onion link."""
    data = graphql("query { system { settings { tor { enable onionAddress } } } services { allServices { id onionUrl } } }")
    return {"tor": data["system"]["settings"]["tor"],
            "onionUrls": {s["id"]: s["onionUrl"] for s in data["services"]["allServices"]}}


def change_tor(enable: bool) -> dict:
    """The app's Server ▸ Settings switch: the API writes it into userdata.json, for the next rebuild."""
    flag = "true" if enable else "false"
    answer = graphql(f"mutation {{ system {{ changeTorSettings(settings: {{enable: {flag}}}) "
                     "{ success code message enable onionAddress } } }")["system"]["changeTorSettings"]
    assert answer["success"] is True and answer["enable"] is enable, answer
    machine.succeed(f"jq -e '.tor.enable == {flag}' /etc/nixos/userdata.json")
    return answer


def no_failed_units():
    failed = machine.succeed("systemctl list-units --failed --no-legend --plain")
    assert not failed.strip(), f"failed units:\n{failed}"


def first_start_adds_no_input():
    """dev-dashboard req 215. The server's /etc/nixos/flake.nix is the stick's (backend/server/flake.nix). At its first start,
    before it answers, the API runs upstream's migrations; add_monitoring adds the monitoring module to that file when it lacks
    it, unlocked, and the server's first rebuild then locks it from GitHub. So: the migration found nothing to add or did it
    without an error (monitoring is on in userdata.json — since req 218 the installer's), and every input the file has after it
    is one the stick's flake.lock pins (SERVER_FLAKE_LOCK_INPUTS, which the flake puts in front of this file)."""
    machine.fail("journalctl --no-pager -u selfprivacy-api.service | grep -qF 'Error while migrating add_monitoring'")
    machine.succeed("jq -e '.modules.monitoring.enable == true' /etc/nixos/userdata.json")
    names = json.loads(machine.succeed(
        "nix --extra-experimental-features 'nix-command flakes' eval --impure --json"
        " --expr 'builtins.attrNames (import /etc/nixos/flake.nix).inputs'"))
    assert "sp-module-monitoring" in names, names
    unpinned = sorted(set(names) - set(SERVER_FLAKE_LOCK_INPUTS))
    assert not unpinned, f"the API's first start added inputs the stick's flake.lock does not pin: {unpinned}"


# What the app's Server ▸ Resource usage asks first (its GetOverallCpuAndNetworkMetrics, the CPU half; no range = the last 20 minutes)
RESOURCE_USAGE_QUERY = ("query { monitoring { cpuUsage(step: 60) { overallUsage { __typename"
                        " ... on MonitoringQueryError { error } ... on MonitoringValues { values { value } } } } } }")


def monitoring_answers():
    """dev-dashboard req 218: monitoring runs from the server's first start — no rebuild after it — because the installer turns it
    on in userdata.json (as spExampleUserdata does here). Its three services run, and the API answers the app's Resource usage with
    values, not "Prometheus is not running". (Until Prometheus has two samples, about a minute, the API's CPU query ends in an
    error of its own, "list index out of range": looked at again until then.)"""
    machine.succeed("jq -e '.modules.monitoring.enable == true' /etc/nixos/userdata.json")
    for unit in ("prometheus.service", "prometheus-node-exporter.service", "cadvisor.service"):
        machine.wait_for_unit(unit)
    token = machine.succeed("jq -r .api.token /etc/selfprivacy/secrets.json").strip()
    body = json.dumps({"query": RESOURCE_USAGE_QUERY}).replace("'", "'\\''")
    seen = []

    def answers(last_try):
        status, out = machine.execute(
            "curl --fail --silent --show-error --insecure "
            f"--header 'Authorization: Bearer {token}' --header 'Content-Type: application/json' "
            f"--data '{body}' https://api.example.org/graphql")
        try:
            answer = json.loads(out) if status == 0 else {}
        except ValueError:
            answer = {}
        if not answer:
            seen.append(f"curl {status}: {out.strip()[:120]}")
            return False
        usage = (((answer.get("data") or {}).get("monitoring") or {}).get("cpuUsage") or {}).get("overallUsage") or {}
        seen.append(usage.get("error") or answer.get("errors"))
        return usage.get("__typename") == "MonitoringValues"

    try:
        retry(answers, 240)   # (4 minutes: positional — the keyword is timeout_seconds in this nixpkgs, timeout in older ones)
    except Exception:
        raise AssertionError(f"the API does not answer the app's Resource usage; its last answers: {seen[-3:]}")
