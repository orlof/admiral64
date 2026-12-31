"""Checks the links in the directory wiki/. --publish publishes the pages to the GitHub wiki, which is a git repository of its own.
In the source, links work in the repository: Page.md#heading, ../file, images/x.png. In the wiki, a page name has no extension and files
are on github.com. The main heading of a page is left out of the wiki, because GitHub shows the page name."""
import pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
WIKI = ROOT / "wiki"
LINK = re.compile(r"(\]\()([^)\s]+)(\))")
MARK = "Published from repository"              # these commits tell whether the wiki has been edited elsewhere


def git(*a, cwd=ROOT):
    r = subprocess.run(["git", *map(str, a)], cwd=cwd, capture_output=True, text=True)
    if r.returncode: raise SystemExit(f"git {a[0]}: {r.stderr.strip()}")
    return r.stdout.strip()


def prose(text): return re.sub(r"^ *```.*?^ *```", "", text, flags=re.S | re.M)


def anchors(path):
    """Anchors of the headings, as on GitHub."""
    heads = re.findall(r"^#+ (.+)$", prose(path.read_text()), re.M)
    return {re.sub(r"[^\w\- ]", "", re.sub(r"\]\([^)]*\)", "", h).lower()).replace(" ", "-") for h in heads}


def broken(path):
    """Links of the file whose target or heading does not exist."""
    bad = []
    for _, url, _ in LINK.findall(prose(path.read_text())):
        if re.match(r"\w+:", url): continue
        name, _, frag = url.partition("#"); to = (path.parent / name).resolve() if name else path
        if not to.exists() or frag and frag not in anchors(to): bad.append(f"{path.relative_to(ROOT)}: {url}")
    return bad


def convert(path, web):
    """Text of the page in the wiki."""
    def link(m):
        url = m[2]; name, _, frag = url.partition("#")
        if name.startswith("../"):
            kind = "tree" if (WIKI / name).is_dir() else "blob"
            url = f"{web}/{kind}/main/{name[3:]}" + (f"#{frag}" if frag else "")
        elif name.endswith(".md") and ":" not in name: url = name[:-3] + (f"#{frag}" if frag else "")
        return m[1] + url + m[3]
    text = LINK.sub(link, path.read_text())
    return text if path.stem in ("Home", "_Sidebar") else re.sub(r"\A# .*\n+", "", text)


def publish(force):
    slug = re.search(r"github\.com[:/](.+?)(?:\.git)?$", git("remote", "get-url", "origin"))[1]
    remote = re.sub(r"(\.git)?$", ".wiki.git", git("remote", "get-url", "origin"), count=1)
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t) / "wiki"
        r = subprocess.run(["git", "clone", "-q", remote, t], capture_output=True, text=True)
        if r.returncode:
            raise SystemExit(f"{r.stderr.strip()}\nCannot read the wiki. If it does not exist yet, enable it (Settings > Features > Wikis) and create the first page at "
                             f"https://github.com/{slug}/wiki")
        log = git("log", "--format=%s", cwd=t).split("\n")
        if len(log) > 1 and not log[0].startswith(MARK) and not force:
            raise SystemExit(f"The wiki has been edited in the browser ({log[0]}). Move the change to wiki/ or overwrite it: python3 tools/wiki.py --publish --force")
        for p in t.iterdir():
            if p.name != ".git": shutil.rmtree(p) if p.is_dir() else p.unlink()
        shutil.copytree(WIKI / "images", t / "images")
        for p in WIKI.glob("*.md"): (t / p.name).write_text(convert(p, f"https://github.com/{slug}"))
        git("add", "-A", cwd=t)
        if not git("status", "--porcelain", cwd=t): print("The wiki is up to date"); return
        git("commit", "-q", "-m", f"{MARK} {git('rev-parse', '--short', 'HEAD')}", cwd=t); git("push", "-q", cwd=t)
    print(f"Published: https://github.com/{slug}/wiki")


if __name__ == "__main__":
    bad = sum(map(broken, [ROOT / "README.md", *sorted(WIKI.glob("*.md"))]), [])
    if bad: raise SystemExit("Broken links:\n" + "\n".join(bad))
    if "--publish" in sys.argv: publish("--force" in sys.argv)
    else: print("Links OK")
