#!/usr/bin/env python3
"""Resumable fetch of ONE container image (linux/amd64) from any OCI registry (docker.io, ghcr.io, registry.k8s.io, ...),
with anonymous Bearer tokens taken from the registry's WWW-Authenticate challenge.
  - downloads one layer at a time, resumes each layer with HTTP Range across retries AND runs,
  - verifies every blob's sha256 (blobs kept in $HR_CACHE/blobs/sha256),
  - writes $HR_CACHE/oci/<name>-<digest12>.tar, an OCI layout with an io.containerd.image.name annotation,
    which `ctr -n k8s.io images import` loads into the kind node WITH the original digests
    (needed for charts that pin images by digest).
Usage:
  fetch-oci.py probe REF   -> prints one JSON line {ref, name, top_digest, manifest_digest, size}
  fetch-oci.py fetch REF   -> downloads, writes the tar, prints one JSON line {..., tar}
Exit 0 on success, 1 on failure. IPv4 only unless HERMES_FETCH_IPV6=1.
"""
import hashlib, io, json, os, re, socket, sys, tarfile, time, urllib.error, urllib.parse, urllib.request

CACHE = os.environ.get("HR_CACHE") or os.path.join(os.path.expanduser("~"), ".cache", "hermes-reviewer")
BLOBS = os.path.join(CACHE, "blobs", "sha256")
OCI_OUT = os.path.join(CACHE, "oci")
ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])

if not os.environ.get("HERMES_FETCH_IPV6"):
    _gai = socket.getaddrinfo

    def _ipv4_only(host, port, family=0, type=0, proto=0, flags=0):
        return _gai(host, port, socket.AF_INET, type, proto, flags)

    socket.getaddrinfo = _ipv4_only


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def parse_ref(ref):
    """-> (registry_host, repo, tag_or_None, digest_or_None, normalized_name)"""
    r = ref.strip()
    digest = None
    if "@" in r:
        r, digest = r.split("@", 1)
    first = r.split("/", 1)[0]
    if "/" in r and ("." in first or ":" in first or first == "localhost"):
        host, rest = r.split("/", 1)
    else:
        host, rest = "docker.io", r
    tag = None
    if ":" in rest.rsplit("/", 1)[-1]:
        rest, tag = rest.rsplit(":", 1)
    if host == "docker.io" and "/" not in rest:
        rest = "library/" + rest
    if not tag and not digest:
        tag = "latest"
    name = f"{host}/{rest}" + (f":{tag}" if tag else "") + (f"@{digest}" if digest else "")
    api_host = "registry-1.docker.io" if host == "docker.io" else host
    return api_host, rest, tag, digest, name


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


OPENER = urllib.request.build_opener(_NoRedirect)


class Registry:
    def __init__(self, host, repo):
        self.host, self.repo, self.token = host, repo, None

    def _challenge_token(self, hdr):
        m = dict(re.findall(r'(\w+)="([^"]*)"', hdr or ""))
        realm = m.get("realm")
        if not realm:
            return None
        q = {"scope": m.get("scope") or f"repository:{self.repo}:pull"}
        if m.get("service"):
            q["service"] = m["service"]
        with urllib.request.urlopen(realm + "?" + urllib.parse.urlencode(q), timeout=60) as r:
            j = json.load(r)
        return j.get("token") or j.get("access_token")

    def open(self, path, headers=None, timeout=60):
        hdrs = dict(headers or {})
        for _ in range(2):
            h = dict(hdrs)
            if self.token:
                h["Authorization"] = "Bearer " + self.token
            req = urllib.request.Request(f"https://{self.host}{path}", headers=h)
            try:
                return OPENER.open(req, timeout=timeout)
            except urllib.error.HTTPError as e:
                if e.code == 401:
                    self.token = self._challenge_token(e.headers.get("WWW-Authenticate"))
                    if not self.token:
                        raise
                    continue
                if e.code in (301, 302, 303, 307, 308):  # blob redirect to a CDN: follow WITHOUT the token
                    return urllib.request.urlopen(urllib.request.Request(e.headers["Location"], headers=hdrs), timeout=timeout)
                raise
        raise RuntimeError(f"auth failed for {self.host}/{self.repo}")


def retry(fn, what, attempts=30):
    delay = 5
    for i in range(1, attempts + 1):
        try:
            return fn()
        except Exception as e:  # noqa: BLE001
            log(f"  {what}: attempt {i} failed: {e}; retry in {delay}s")
            time.sleep(delay)
            delay = min(delay * 2, 60)
    raise RuntimeError(f"{what} failed after {attempts} attempts")


def get_manifest(reg, ref):
    def f():
        with reg.open(f"/v2/{reg.repo}/manifests/{ref}", {"Accept": ACCEPT}) as r:
            raw = r.read()
            return r.headers.get("Docker-Content-Digest") or "sha256:" + hashlib.sha256(raw).hexdigest(), \
                r.headers.get("Content-Type", ""), raw
    return retry(f, f"manifest {ref}")


def save_bytes(digest, data):
    if "sha256:" + hashlib.sha256(data).hexdigest() != digest:
        raise RuntimeError(f"digest mismatch for {digest}")
    p = os.path.join(BLOBS, digest.split(":", 1)[1])
    if not os.path.exists(p):
        with open(p, "wb") as f:
            f.write(data)


def sha256_file(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 22), b""):
            h.update(chunk)
    return "sha256:" + h.hexdigest()


def fetch_blob(reg, digest, size, label):
    final = os.path.join(BLOBS, digest.split(":", 1)[1])
    part = final + ".part"
    if os.path.exists(final) and os.path.getsize(final) == size:
        return
    attempt, delay = 0, 5
    while True:
        have = os.path.getsize(part) if os.path.exists(part) else 0
        if have > size:
            os.remove(part)
            have = 0
        if have == size:
            if sha256_file(part) == digest:
                os.replace(part, final)
                return
            log(f"  {label}: checksum mismatch, starting this blob again")
            os.remove(part)
            continue
        attempt += 1
        if attempt > 2000:
            raise RuntimeError(f"blob {label} did not finish after 2000 attempts")
        start_have = have
        try:
            hdr = {"Range": f"bytes={have}-"} if have else {}
            with reg.open(f"/v2/{reg.repo}/blobs/{digest}", hdr, timeout=60) as r:
                mode = "ab"
                if have and getattr(r, "status", 206) != 206:
                    mode, have = "wb", 0
                with open(part, mode) as f:
                    last = time.time()
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                        have += len(chunk)
                        if time.time() - last > 30:
                            log(f"  {label}: {have / 1e6:.0f}/{size / 1e6:.0f} MB")
                            last = time.time()
        except urllib.error.HTTPError as e:
            if e.code == 416:
                continue
            log(f"  {label}: HTTP {e.code} (attempt {attempt}); retry in {delay}s")
            time.sleep(delay)
            delay = min(delay * 2, 60)
        except Exception as e:  # noqa: BLE001
            log(f"  {label}: {type(e).__name__}: {e} (attempt {attempt}); resume in {delay}s")
            time.sleep(delay)
            delay = min(delay * 2, 60)
        now = os.path.getsize(part) if os.path.exists(part) else 0
        if now > start_have:
            delay = 5


def resolve(ref):
    host, repo, tag, digest, name = parse_ref(ref)
    reg = Registry(host, repo)
    top_digest, top_type, raw = get_manifest(reg, digest or tag)
    top = json.loads(raw)
    if digest and top_digest != digest:
        raise RuntimeError(f"registry returned {top_digest} for {digest}")
    if "manifests" in top:
        m = next(x for x in top["manifests"]
                 if x.get("platform", {}).get("os") == "linux" and x["platform"].get("architecture") == "amd64")
        mdigest, mtype = m["digest"], m["mediaType"]
        _, _, mraw = get_manifest(reg, mdigest)
    else:
        mdigest, mtype, mraw = top_digest, top.get("mediaType") or top_type, raw
    manifest = json.loads(mraw)
    size = manifest["config"]["size"] + sum(l["size"] for l in manifest["layers"])
    return dict(reg=reg, name=name, top_digest=top_digest, top_type=top.get("mediaType") or top_type, top_raw=raw,
                is_index="manifests" in top, mdigest=mdigest, mtype=mtype, mraw=mraw, manifest=manifest, size=size)


def out_line(info, **extra):
    d = {"ref": sys.argv[2], "name": info["name"], "top_digest": info["top_digest"],
         "manifest_digest": info["mdigest"], "size": info["size"]}
    d.update(extra)
    print(json.dumps(d), flush=True)


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("probe", "fetch"):
        print(__doc__, file=sys.stderr)
        return 2
    os.makedirs(BLOBS, exist_ok=True)
    os.makedirs(OCI_OUT, exist_ok=True)
    info = retry(lambda: resolve(sys.argv[2]), f"resolve {sys.argv[2]}", attempts=8)
    if sys.argv[1] == "probe":
        out_line(info)
        return 0
    reg, manifest = info["reg"], info["manifest"]
    save_bytes(info["mdigest"], info["mraw"])
    if info["is_index"]:
        save_bytes(info["top_digest"], info["top_raw"])
    cfg = manifest["config"]
    fetch_blob(reg, cfg["digest"], cfg["size"], "config")
    layers = manifest["layers"]
    for i, l in enumerate(layers, 1):
        fetch_blob(reg, l["digest"], l["size"], f"layer {i}/{len(layers)} ({l['size'] / 1e6:.0f} MB)")
    safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", info["name"].split("@")[0])[-80:]
    out = os.path.join(OCI_OUT, f"{safe}-{info['top_digest'].split(':', 1)[1][:12]}.tar")
    if not os.path.exists(out):
        hexs = lambda d: d.split(":", 1)[1]  # noqa: E731
        if info["is_index"]:
            # Index digest is what a digest-pinned chart references. Only the amd64 child is present;
            # ctr import with --platform linux/amd64 walks only that child.
            entry = {"mediaType": info["top_type"], "digest": info["top_digest"], "size": len(info["top_raw"])}
            blobs = [info["top_digest"], info["mdigest"]]
        else:
            entry = {"mediaType": info["mtype"], "digest": info["mdigest"], "size": len(info["mraw"])}
            blobs = [info["mdigest"]]
        entry["annotations"] = {"io.containerd.image.name": info["name"]}
        index = {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": [entry]}
        with tarfile.open(out + ".part", "w") as t:
            for fname, obj in (("oci-layout", {"imageLayoutVersion": "1.0.0"}), ("index.json", index)):
                data = json.dumps(obj).encode()
                ti = tarfile.TarInfo(fname)
                ti.size = len(data)
                ti.mtime = int(time.time())
                t.addfile(ti, io.BytesIO(data))
            for d in blobs + [cfg["digest"]] + [l["digest"] for l in layers]:
                t.add(os.path.join(BLOBS, hexs(d)), arcname=f"blobs/sha256/{hexs(d)}")
        os.replace(out + ".part", out)
    out_line(info, tar=out)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001
        log(f"fetch-oci: {type(e).__name__}: {e}")
        sys.exit(1)
