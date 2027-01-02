#!/usr/bin/env bash
# What an FWB or crew lab alert says to the person woken by it: a plain first
# line, a first step, an all-clear, and a runbook link that opens somewhere.
#
# The last block breaks a copy of the real input once per check and expects that
# check to object, so none of them can pass by looking at nothing.
set -euo pipefail

here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $1"; exit 1; }

# The release names and values files ArgoCD uses, read from its own list so a
# file added there is rendered here too.
render() {
  local app="$1" chart="$2" file
  shift 2
  local -a values=()
  while read -r file; do
    values+=(-f "$here/charts/$chart/$file")
  done < <(python3 - "$here/argocd/prd/config.yaml" "$app" <<'PY'
import sys, yaml
app = next(a for a in yaml.safe_load(open(sys.argv[1]))["apps"] if a["name"] == sys.argv[2])
print("\n".join(app["valueFiles"]))
PY
)
  [ "${#values[@]}" -gt 0 ] || fail "no values files for $app in argocd/prd/config.yaml"
  helm template "jdwillmsen-$app" "$here/charts/$chart" --namespace jdwillmsen-prd \
    "${values[@]}" "$@" > "$work/$chart.yaml"
}

# The browser checks are off in the live values; their rules are read all the same.
render minecraft-fwb-prd minecraft-fwb --set map.checks.enabled=true --set map.checks.secret.create=true \
  --set map.checks.networkPolicyEnforced=true \
  --set "map.checks.image.digest=sha256:$(printf '0%.0s' {1..64})"
render crew-lab-prd crew-lab

python3 - "$here" "$work/minecraft-fwb.yaml" "$work/crew-lab.yaml" <<'PY' || fail "alert text"
import copy, pathlib, re, sys, yaml

root = pathlib.Path(sys.argv[1])
DOC = "docs/alerts.md"
REPO = "https://github.com/jdwillmsen/jdw-deployments/blob/main/"
FIELDS = ("summary", "description", "action", "runbook_url", "resolved_summary")
# A reader told to pause a job is told when to switch it on again, or it stays
# paused: the backup's own alarm is silent while it is.
PAUSE = re.compile(r"\b(pause|pausing|suspend|suspending)\b", re.I)
RESUME = re.compile(r"\b(switch(ed)?\b[^.]*\bon again|switch(ed)?\b[^.]*\bback on)", re.I)
JARGON = re.compile(r"\b(pods?|containers?|metrics?|TPS|OOM\w*)\b", re.I)

def rules_in(path):
    for doc in yaml.safe_load_all(open(path)):
        if not doc:
            continue
        if doc["kind"] == "PrometheusRule":
            groups = doc["spec"]["groups"]
        elif doc["kind"] == "ConfigMap" and "loki_rule" in (doc["metadata"].get("labels") or {}):
            groups = [g for text in doc["data"].values() for g in yaml.safe_load(text)["groups"]]
        else:
            continue
        yield from (r for g in groups for r in g["rules"] if "alert" in r)


def prose(text):
    """Lines outside fenced code, where a leading # is a heading and not a comment."""
    fenced = False
    for line in text.split("\n"):
        if line.lstrip().startswith("```"):
            fenced = not fenced
        elif not fenced:
            yield line


def slug(heading):
    """The anchor GitHub gives a heading: its rendered text, lowercased,
    punctuation dropped and each space turned into a hyphen."""
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", heading).replace("`", "").strip().lower()
    return re.sub(r"[^\w\- ]", "", text).replace(" ", "-")


def anchors(text):
    seen, out = {}, set()
    for line in prose(text):
        m = re.match(r"#{1,6}\s+(.*?)(?:\s+#+)?\s*$", line)
        if m:
            s = slug(m[1])
            n = seen.get(s, 0)
            seen[s] = n + 1
            out.add(f"{s}-{n}" if n else s)
    return out


def entries(text):
    """Each ### heading of the alert page with the text under it."""
    found, name = {}, None
    for line in prose(text):
        if line.startswith("### "):
            name = line[4:].strip()
            assert name not in found, f"two entries headed {name!r}"
            found[name] = []
        elif re.match(r"#{1,2} ", line):
            name = None
        elif name:
            found[name].append(line)
    return {k: "\n".join(v) for k, v in found.items()}


def link_problem(source, target, files):
    path, _, anchor = target.partition("#")
    if not path:
        path = source
    else:
        path = str((root / source).parent.joinpath(path).resolve().relative_to(root.resolve()))
    if path not in files:
        if not (root / path).is_file():
            return f"{source}: link to a file that is not there: {target}"
        files[path] = (root / path).read_text()
    if anchor and anchor not in anchors(files[path]):
        return f"{source}: link to an anchor that is not there: {target}"


def check(rules, page):
    problems, files, linked = [], {DOC: page}, {}
    for r in rules:
        name, notes = r["alert"], r.get("annotations") or {}
        url = notes.get("runbook_url", "")
        if not url:
            problems.append(f"{name}: no runbook_url")
        elif not url.startswith(REPO):
            problems.append(f"{name}: runbook_url is not a page on main: {url}")
        else:
            problem = link_problem("README.md", url[len(REPO):], files)
            if problem:
                problems.append(f"{name}: {problem}")
            if url[len(REPO):].partition("#")[0] == DOC:
                linked.setdefault(url.partition("#")[2], []).append(r)
        for field in ("description", "action"):
            text = " ".join(notes.get(field, "").split())
            if PAUSE.search(text) and not RESUME.search(text):
                problems.append(f"{name}: {field} says to pause, not when to switch on again")
            # Pausing only the backup leaves the daily restart to reopen a damaged world.
            if PAUSE.search(text) and "restart jobs" not in text:
                problems.append(f"{name}: {field} pauses without naming the restart jobs")
        for field in ("summary", "resolved_summary"):
            word = JARGON.search(notes.get(field, ""))
            if word:
                problems.append(f"{name}: {field} says {word[0]!r}")
        wanted = REPO + DOC + "#" + slug(notes.get("summary", ""))
        if url and url != wanted:
            problems.append(f"{name}: runbook_url is not its own entry: {url}")
        problems += [f"{name}: no {f}" for f in FIELDS if not notes.get(f, "").strip()]
    for heading, body in entries(page).items():
        text = " ".join(body.split())
        if PAUSE.search(text) and not RESUME.search(text):
            problems.append(f"{DOC}: entry {heading!r} says to pause, not when to switch on again")
        if PAUSE.search(text) and "restart jobs" not in text:
            problems.append(f"{DOC}: entry {heading!r} pauses without naming the restart jobs")
        mine = linked.get(slug(heading), [])
        if not mine:
            problems.append(f"{DOC}: entry with no rule: {heading}")
        for r in mine:
            if f"`{r['alert']}`" not in body:
                problems.append(f"{DOC}: entry {heading!r} does not name {r['alert']}")
            if r["annotations"].get("summary") != heading:
                problems.append(f"{r['alert']}: summary differs from its entry heading {heading!r}")
    for target in re.findall(r"\]\(([^)]+)\)", "\n".join(prose(page))):
        if not re.match(r"[a-z]+:", target):
            problem = link_problem(DOC, target, files)
            if problem:
                problems.append(problem)
    return problems


rules = [r for path in sys.argv[2:] for r in rules_in(path)]
page = (root / DOC).read_text()

# A rule behind a switch this render leaves off would pass by not being read.
written = {name for chart in ("minecraft-fwb", "crew-lab")
           for f in (root / "charts" / chart / "templates").iterdir()
           for name in re.findall(r"^\s*- alert:\s*(\S+)", f.read_text(), re.M)}
unread = written - {r["alert"] for r in rules}
assert not unread, f"written in a chart but not rendered here: {sorted(unread)}"

problems = check(rules, page)
if problems:
    sys.exit("\n".join(problems))

def broken(change):
    copied = copy.deepcopy(rules)
    change(copied[0]["annotations"])
    return check(copied, page)


cases = {f"a rule without {f}": (broken(lambda a, f=f: a.pop(f)), f"no {f}") for f in FIELDS}
for word in ("pod", "Containers", "metric", "TPS", "OOM-killed"):
    for field in ("summary", "resolved_summary"):
        cases[f"{word} in {field}"] = (
            broken(lambda a: a.update({field: f"The {word} is broken"})), f"{field} says")
for field in ("description", "action"):
    cases[f"a pause with no way back in {field}"] = (
        broken(lambda a: a.update({field: "Pause the nightly backup."})), f"{field} says to pause")
cases["a pause with no way back on the page"] = (
    check(rules, page.replace("switched on again", "left").replace("switch it on again", "leave it")
          .replace("switch them on again", "leave them")), "says to pause, not when to switch on again")
for verb in ("Pause", "Suspend"):
    for field in ("description", "action"):
        cases[f"{verb} of the backup alone in {field}"] = (
            broken(lambda a: a.update({field: f"{verb} the nightly backup. Switch it on again."})),
            f"{field} pauses without naming the restart jobs")
cases["a page entry that pauses the backup alone"] = (
    check(rules, page.replace("restart jobs", "other jobs")), "pauses without naming the restart jobs")
cases["a runbook link to a missing anchor"] = (
    broken(lambda a: a.update(runbook_url=REPO + DOC + "#nowhere")), "anchor that is not there")
cases["a rule pointing at another section"] = (
    broken(lambda a: a.update(runbook_url=REPO + DOC + "#crew-lab")), "not its own entry")
cases["a page link to a missing anchor"] = (
    check(rules, page + "\n[x](../charts/minecraft-fwb/README.md#nowhere)\n"), "anchor that is not there")
cases["an entry with no rule"] = (
    check(rules, page + "\n### Nobody raises this\n"), "entry with no rule")
for label, (got, wanted) in cases.items():
    assert any(wanted in p for p in got), f"not caught: {label}: {got}"
    print(f"caught: {label}")
print(f"OK: {len(rules)} rules, {len(entries(page))} entries")
PY
