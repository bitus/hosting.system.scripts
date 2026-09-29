#!/usr/bin/env python3
"""git-utils-http -- a thin, authenticated HTTP door to the git-utils CLI.

Every response carries the CLI's own JSON document unmodified plus its exit
code, so the CD service that calls this reasons in git-utils' code space and
there is one contract, not two. Nothing here knows how to update a checkout;
it knows how to run `git-utils` and say what happened.

Standard library only. Configuration comes from the environment (the unit's
EnvironmentFile= puts .env there); this file never reads .env itself, which
is what lets the test suite run it as a plain process with variables exported.

Spec: Fixes/2026-09-28/01-Description.md, "The HTTP service".
"""

import hmac
import json
import logging
import os
import re
import shutil
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

log = logging.getLogger("git-utils-http")

# --- constants ---------------------------------------------------------------

# git-utils' CHARSET: what a repo key may contain. Checked before anything
# else happens to a request, so a key that fails is 400, not 404 -- it could
# never have been a key. "." and ".." are made of allowed characters and are
# refused by name: they are the two strings that mean something else to
# every path-shaped consumer downstream.
KEY_RE = re.compile(r"^(?!\.{1,2}$)[A-Za-z0-9._-]+$")
# What the update body may name. A tag cannot begin with "-", so it can never
# be read as a flag by the CLI; a commit id is bare hex.
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}$")
TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
MAX_BODY = 64 * 1024

# The git-utils exit codes this layer has an opinion about. Everything else
# is "host-side failure" when it produced no document.
EXIT_ARGS = 2
EXIT_NOTFOUND = 5
EXIT_NOCOMPOSE = 14
EXIT_NOTRUNNING = 16

# Seconds added to a budget git-utils honours internally, so that a value it
# was told is never the thing the server times out on: the passed-down value
# is the deadline for the work, the wall clock is the deadline for the answer.
GRACE = 10

# The record fields never sent over the wire: they are paths, and the CD
# service has no use for the host's filesystem layout.
STRIPPED_FIELDS = ("private_key", "public_key")


# --- config ------------------------------------------------------------------

class ConfigError(Exception):
    pass


class Config:
    """Every HTTP_* variable with its default, validated once at start.

    Invalid configuration exits 2 before the socket is opened: a service that
    starts with a bad token or an unreadable certificate would serve requests
    it cannot answer safely, and systemd's Restart=on-failure would loop it.
    """

    def __init__(self, env):
        self.bind = env.get("HTTP_BIND") or "0.0.0.0"
        self.port = self._int(env, "HTTP_PORT", 4000, 1, 65535)
        token = env.get("HTTP_TOKEN") or ""
        if len(token) < 32:
            raise ConfigError("HTTP_TOKEN must be at least 32 characters")
        self.token = token.encode()
        self.timeout = self._int(env, "HTTP_TIMEOUT", 180, 1)
        self.timeout_update = self._int(env, "HTTP_TIMEOUT_UPDATE", self.timeout, 1)
        self.timeout_redeploy = self._int(env, "HTTP_TIMEOUT_REDEPLOY", self.timeout, 1)

        cert = env.get("HTTP_TLS_CERTIFICATE") or ""
        key = env.get("HTTP_TLS_CERTIFICATE_KEY") or ""
        if bool(cert) != bool(key):
            raise ConfigError("HTTP_TLS_CERTIFICATE and HTTP_TLS_CERTIFICATE_KEY must both be set or both be empty")
        for path in (cert, key):
            if path and not os.access(path, os.R_OK):
                raise ConfigError("cannot read %s" % path)
        self.tls_cert = cert
        self.tls_key = key

        # The unit names the symlink setup installed; outside a unit, PATH.
        self.git_utils = env.get("GIT_UTILS") or shutil.which("git-utils") or ""
        if not self.git_utils or not os.access(self.git_utils, os.X_OK):
            raise ConfigError("git-utils not found; set GIT_UTILS")

    @staticmethod
    def _int(env, name, default, lo, hi=None):
        raw = env.get(name) or ""
        if raw == "":
            return default
        try:
            value = int(raw)
        except ValueError:
            raise ConfigError("%s must be an integer, not %r" % (name, raw))
        if value < lo or (hi is not None and value > hi):
            raise ConfigError("%s out of range: %d" % (name, value))
        return value


# --- the runner --------------------------------------------------------------

class Outcome:
    """What one git-utils invocation came to.

    `document` is the parsed JSON when stdout held one -- the first thing the
    status mapping asks -- and `exit_code` is None only when the process did
    not finish within the wall clock.
    """

    __slots__ = ("exit_code", "document", "error", "timed_out")

    def __init__(self, exit_code=None, document=None, error="", timed_out=False):
        self.exit_code = exit_code
        self.document = document
        self.error = error
        self.timed_out = timed_out


def _last_line(text):
    for line in reversed(text.splitlines()):
        if line.strip():
            return line.strip()
    return ""


def run_git_utils(cfg, args, wall, on_done=None):
    """Run git-utils with `args` and wait up to `wall` seconds for the answer.

    The wall clock bounds the RESPONSE, never the work. A git-utils command
    is never killed from outside -- a build killed midway is worse than a
    build that finishes late, and a `reset --hard` killed midway is a corrupt
    checkout -- so on expiry the process is handed to a reaper thread that
    waits for it to finish, and `on_done` (the per-key lock release, from
    phase 6) fires from whichever thread actually saw the end.
    """
    argv = [cfg.git_utils] + list(args) + ["--output-format", "json"]
    log.info("run: %s", " ".join(argv[1:]))
    started = time.monotonic()
    proc = subprocess.Popen(
        argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True,
    )
    try:
        out, err = proc.communicate(timeout=wall)
    except subprocess.TimeoutExpired:
        log.warning("still running after %ds: %s", wall, " ".join(argv[1:]))

        def reap():
            o, e = proc.communicate()
            log.info("finished after %.1fs, exit %d: %s",
                     time.monotonic() - started, proc.returncode, " ".join(argv[1:]))
            if e.strip():
                log.debug("stderr: %s", e.rstrip())
            if on_done:
                on_done()
        threading.Thread(target=reap, name="reaper", daemon=False).start()
        return Outcome(timed_out=True, error="still running after %d s" % wall)

    if err.strip():
        log.debug("stderr: %s", err.rstrip())
    log.info("exit %d after %.1fs", proc.returncode, time.monotonic() - started)
    if on_done:
        on_done()
    document = None
    if out.strip():
        try:
            document = json.loads(out)
        except ValueError:
            document = None
    return Outcome(exit_code=proc.returncode, document=document, error=_last_line(err))


def http_status(outcome):
    """The specification's table, as one function.

    For a GET the exit code is the repo's HEALTH, not the request's outcome:
    a healthy query about an unhealthy repo is a 200 whose body says what is
    wrong. So the first question is "did git-utils emit a document", and only
    when it did not does the code pick the status. The one exception is 14/16
    from redeploy -- every location skipped -- which carries a document and is
    still a 409, because nothing happened.
    """
    if outcome.timed_out:
        return 504
    if outcome.exit_code in (EXIT_NOCOMPOSE, EXIT_NOTRUNNING):
        return 409
    if outcome.document is not None:
        return 200
    if outcome.exit_code == EXIT_NOTFOUND:
        return 404
    if outcome.exit_code == EXIT_ARGS:
        return 400
    return 500


# --- state shared across requests -------------------------------------------

class State:
    def __init__(self, cfg):
        self.cfg = cfg
        self.draining = False          # phase 6: set by the watcher


# --- request handling ---------------------------------------------------------

class BadRequest(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    server_version = "git-utils-http"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # (method, pattern, needs auth, handler). Order matters: `resolve` is a
    # literal segment and must be tried before the `:key` pattern that would
    # otherwise swallow it.
    ROUTES = None  # filled in below the class, so the methods exist

    # -- plumbing ------------------------------------------------------------

    def log_message(self, fmt, *args):
        # BaseHTTPRequestHandler's default writes to stderr with its own format
        # and includes nothing sensitive, but every line here goes through one
        # logger, and the request line is already logged by _dispatch.
        return

    def respond(self, status, ok, exit_code, result=None, error=None):
        body = {"ok": ok, "exit_code": exit_code}
        if result is not None:
            body["result"] = result
        if error:
            body["error"] = error
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        return status

    def fail(self, status, error):
        return self.respond(status, False, None, error=error)

    def outcome_response(self, outcome, transform=None):
        status = http_status(outcome)
        result = outcome.document
        if result is not None and transform is not None:
            result = transform(result)
        return self.respond(status, outcome.document is not None, outcome.exit_code,
                            result=result, error=outcome.error or None)

    def authorized(self):
        header = self.headers.get("Authorization") or ""
        if not header.startswith("Bearer "):
            return False
        given = header[len("Bearer "):].strip().encode()
        return hmac.compare_digest(given, self.state.cfg.token)

    def read_body(self):
        """The request body as a JSON object; {} when there is none."""
        raw_len = self.headers.get("Content-Length") or "0"
        try:
            length = int(raw_len)
        except ValueError:
            raise BadRequest("invalid Content-Length")
        if length > MAX_BODY:
            # not read: the client gets its answer without the server buffering
            # a body it has already decided to refuse
            raise BadRequest(413)
        if length == 0:
            return {}
        data = self.rfile.read(length)
        try:
            body = json.loads(data)
        except ValueError:
            raise BadRequest("body is not valid JSON")
        if not isinstance(body, dict):
            raise BadRequest("body must be a JSON object")
        return body

    def _dispatch(self, method):
        started = time.monotonic()
        path = self.path.split("?", 1)[0]
        status = None
        matched_other_method = False
        try:
            for route_method, pattern, needs_auth, fn in self.ROUTES:
                m = pattern.match(path)
                if not m:
                    continue
                if route_method != method:
                    matched_other_method = True
                    continue
                if needs_auth and not self.authorized():
                    status = self.fail(401, "unauthorized")
                    break
                status = fn(self, m)
                break
            else:
                if matched_other_method:
                    status = self.fail(405, "method not allowed")
                else:
                    status = self.fail(404, "no such route")
        except BadRequest as e:
            if e.args and e.args[0] == 413:
                status = self.fail(413, "body too large")
            else:
                status = self.fail(400, str(e))
        except Exception:  # a bug must not take the thread down silently
            log.exception("unhandled error on %s %s", method, path)
            status = self.fail(500, "internal error")
        log.info("%s %s -> %d in %.1fs", method, path, status, time.monotonic() - started)
        if method == "POST":
            self.close_connection = True

    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def do_PUT(self):
        self._dispatch("PUT")

    def do_DELETE(self):
        self._dispatch("DELETE")

    def do_PATCH(self):
        self._dispatch("PATCH")

    @property
    def state(self):
        return self.server.state

    # -- routes ---------------------------------------------------------------

    def r_health(self, m):
        """Unauthenticated liveness: so the CD service can tell "host down"
        from "token wrong", and can see a restart coming. Reveals nothing else."""
        return self.respond(200, True, None, result={"draining": self.state.draining})

    def r_list(self, m):
        """GET /repositories -- repo status --all, HTTP_TIMEOUT per repo.

        The wall clock is repos x timeout + GRACE, so the count comes first;
        a `repo list` that cannot run answers for the whole request."""
        cfg = self.state.cfg
        count, failed = _count_repos(cfg)
        if failed is not None:
            return self.outcome_response(failed)
        wall = cfg.timeout * max(count, 1) + GRACE
        outcome = run_git_utils(cfg, ["repo", "status", "--all", "-t", str(cfg.timeout)], wall)
        return self.outcome_response(outcome)

    def r_status(self, m):
        """GET /repositories/:key -- repo status <key>."""
        key = m.group("key")
        if not KEY_RE.match(key):
            return self.fail(400, "invalid repo key")
        cfg = self.state.cfg
        outcome = run_git_utils(cfg, ["repo", "status", key, "-t", str(cfg.timeout)],
                                cfg.timeout + GRACE)
        return self.outcome_response(outcome)

    def r_resolve(self, m):
        """POST /repositories/resolve -- the bridge from a webhook to a key.

        Either {key} (alias id) or {org, name, branch}; all three of the
        second form are required, because `repo info org/name` would fill the
        branch from GH_DEFAULT_BRANCH and answer about the wrong record on a
        host that runs two branches of one repo."""
        body = self.read_body()
        key = _one_of(body, ("key", "id"))
        org, name, branch = body.get("org"), body.get("name"), body.get("branch")
        if key is not None and any(v is not None for v in (org, name, branch)):
            raise BadRequest("give either key or org/name/branch, not both")
        if key is not None:
            if not isinstance(key, str) or not KEY_RE.match(key):
                raise BadRequest("invalid repo key")
            target = key
        else:
            if not all(isinstance(v, str) and v for v in (org, name, branch)):
                raise BadRequest("org, name and branch are all required")
            for part in (org, name, branch):
                if not KEY_RE.match(part):
                    raise BadRequest("invalid characters in org, name or branch")
            target = "%s/%s/%s" % (org, name, branch)
        cfg = self.state.cfg
        outcome = run_git_utils(cfg, ["repo", "info", target], cfg.timeout + GRACE)
        return self.outcome_response(outcome, transform=_strip_paths)


def _count_repos(cfg):
    """(count, None) from `repo list`, or (0, Outcome) when it could not run.

    `repo list` takes no --output-format -- one "<key> <url>" line per repo is
    all it prints -- so this is the one raw invocation in the file, and its
    failure (no store, say) answers for the whole request."""
    argv = [cfg.git_utils, "repo", "list"]
    log.info("run: repo list")
    try:
        out = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                             text=True, timeout=cfg.timeout + GRACE)
    except subprocess.TimeoutExpired:
        return 0, Outcome(timed_out=True, error="repo list still running after %d s" % (cfg.timeout + GRACE))
    if out.returncode != 0:
        return 0, Outcome(exit_code=out.returncode, error=_last_line(out.stderr))
    return len([l for l in out.stdout.splitlines() if l.strip()]), None


def _one_of(body, names):
    """The value under whichever of `names` is present; None if none is.

    Both spellings of a key are accepted everywhere; giving two of them is a
    400, because a caller that sends both has a bug worth hearing about."""
    present = [n for n in names if n in body]
    if len(present) > 1:
        raise BadRequest("give only one of: %s" % ", ".join(names))
    return body[present[0]] if present else None


def _strip_paths(doc):
    if isinstance(doc, dict):
        for field in STRIPPED_FIELDS:
            doc.pop(field, None)
    return doc


Handler.ROUTES = [
    ("GET",  re.compile(r"^/health$"),                        False, Handler.r_health),
    ("GET",  re.compile(r"^/repositories$"),                  True,  Handler.r_list),
    ("POST", re.compile(r"^/repositories/resolve$"),          True,  Handler.r_resolve),
    ("GET",  re.compile(r"^/repositories/(?P<key>[^/]+)$"),   True,  Handler.r_status),
]


# --- main ---------------------------------------------------------------------

def build_server(cfg):
    srv = ThreadingHTTPServer((cfg.bind, cfg.port), Handler)
    srv.daemon_threads = True
    srv.state = State(cfg)
    if cfg.tls_cert:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cfg.tls_cert, cfg.tls_key)
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    return srv


def main():
    logging.basicConfig(stream=sys.stderr, level=logging.INFO,
                        format="%(levelname)s %(message)s")
    try:
        cfg = Config(os.environ)
    except ConfigError as e:
        log.error("configuration: %s", e)
        return 2
    srv = build_server(cfg)
    log.info("listening on %s:%d (%s), git-utils at %s",
             cfg.bind, srv.server_address[1], "https" if cfg.tls_cert else "http", cfg.git_utils)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
