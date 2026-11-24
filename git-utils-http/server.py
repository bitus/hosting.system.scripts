#!/usr/bin/env python3
"""git-utils-http -- a thin, authenticated HTTP door to the git-utils CLI.

Every response carries the CLI's own JSON document unmodified plus its exit
code, so the CD service that calls this reasons in git-utils' code space and
there is one contract, not two. Nothing here knows how to update a checkout;
it knows how to run `git-utils` and say what happened.

Standard library only. Configuration comes from the environment (the unit's
EnvironmentFile= puts .env there); this file never reads .env itself, which
is what lets the test suite run it as a plain process with variables exported.

Spec: Fixes/2026-09-28/01-Description.md, "The HTTP service"; the read-only
token, the folders and the log endpoints are Fixes/2026-11-23.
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
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

log = logging.getLogger("git-utils-http")

# --- constants ---------------------------------------------------------------

# git-utils' CHARSET: what a repo key may contain. Checked before anything
# else happens to a request, so a key that fails is 400, not 404 -- it could
# never have been a key. "." and ".." are made of allowed characters and are
# refused by name: they are the two strings that mean something else to
# every path-shaped consumer downstream.
#
# Every pattern that validates a VALUE ends in \Z, never $: in Python `$`
# also matches just before a trailing newline, so "key\n" passed a pattern
# that was written to mean "these characters and nothing else". A path
# cannot carry a newline; a JSON body and a decoded query string can.
KEY_RE = re.compile(r"^(?!\.{1,2}\Z)[A-Za-z0-9._-]+\Z")
# What the update body may name. A tag cannot begin with "-", so it can never
# be read as a flag by the CLI; a commit id is bare hex.
COMMIT_RE = re.compile(r"^[0-9a-f]{7,40}\Z")
TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*\Z")
MAX_BODY = 64 * 1024

# A folder is addressed by its position among a record's locations: the
# `index` that `repo folders` prints. No sign, no leading zero. Past
# INDEX_DIGITS no record has that many locations, and int() of a very long
# string is an error in itself, so such an index is simply out of range.
INDEX_RE = re.compile(r"^(0|[1-9][0-9]*)\Z")
INDEX_DIGITS = 9

# The log endpoint's parameters, in the order they are handed to the CLI,
# and the CLI's own rules for each (git-utils: LOG_TAIL_MAX, LOG_TS_REGEX,
# LOG_DUR_REGEX). [0-9], never \d: \d also matches digits from other scripts,
# and int() would then happily read them.
LOG_PARAMS = ("tail", "since", "until", "service", "filter")
LOG_TAIL_RE = re.compile(r"^[0-9]{1,6}\Z")
LOG_TAIL_MAX = 1000
LOG_TS_RE = re.compile(
    r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})\Z")
LOG_DUR_RE = re.compile(r"^([0-9]+[hms])+\Z")
# The one rule that is the server's own: the CLI has no limit on a filter.
LOG_FILTER_MAX = 256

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

# The self-restart watcher: how often the source file is polled, and how
# long it must have been unchanged before the drain begins. `reset --hard`
# writes files one at a time; exiting on the first change can load a
# half-written tree.
WATCH_POLL = 5.0
WATCH_QUIET = 5.0
# What the watcher exits with. Non-zero on purpose: Restart=on-failure
# restarts it, while a deliberate `systemctl stop` is not fought.
EXIT_RESTART = 3

# What a route asks for, and what a token carries. A scope belongs to the
# ROUTE, not to the method: `resolve` is a POST that only reads. None in the
# route table means the route is public.
SCOPE_READ, SCOPE_WRITE = "read", "write"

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
        # The second token may only read. None, never b"", when it is not
        # configured: an empty secret would be matched by an empty bearer,
        # and with None there is no second token to match at all.
        token_ro = env.get("HTTP_TOKEN_READONLY") or ""
        if token_ro == "":
            self.token_ro = None
        else:
            if len(token_ro) < 32:
                raise ConfigError("HTTP_TOKEN_READONLY must be at least 32 characters, or empty")
            # Two names for one secret would make the scope meaningless --
            # and granted() answers "write" when both match.
            if hmac.compare_digest(token_ro.encode(), self.token):
                raise ConfigError("HTTP_TOKEN_READONLY must differ from HTTP_TOKEN")
            self.token_ro = token_ro.encode()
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


def _shown(args):
    """Arguments as they are written to the log.

    Until the log endpoint every value that reached an argv came from a tight
    character set. A filter is free text, and a newline in one must not be
    able to begin a line of its own in the journal."""
    return " ".join(a.encode("unicode_escape").decode("ascii") for a in args)


def run_git_utils(cfg, args, wall, on_done=None, state=None):
    """Run git-utils with `args` and wait up to `wall` seconds for the answer.

    The wall clock bounds the RESPONSE, never the work. A git-utils command
    is never killed from outside -- a build killed midway is worse than a
    build that finishes late, and a `reset --hard` killed midway is a corrupt
    checkout -- so on expiry the process is handed to a reaper thread that
    waits for it to finish. `on_done` (the per-key lock release) fires
    exactly once, from whichever thread actually saw the end, and a run
    that outlived its request is counted as in flight until then, so a
    drain cannot exit under it.
    """
    argv = [cfg.git_utils] + list(args) + ["--output-format", "json"]
    log.info("run: %s", _shown(argv[1:]))
    started = time.monotonic()
    proc = subprocess.Popen(
        argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True,
    )
    try:
        out, err = proc.communicate(timeout=wall)
    except subprocess.TimeoutExpired:
        log.warning("still running after %ds: %s", wall, _shown(argv[1:]))
        if state is not None:
            state.inflight_inc()

        def reap():
            try:
                o, e = proc.communicate()
                log.info("finished after %.1fs, exit %d: %s",
                         time.monotonic() - started, proc.returncode, _shown(argv[1:]))
                if e.strip():
                    log.debug("stderr: %s", e.rstrip())
            finally:
                if on_done:
                    on_done()
                if state is not None:
                    state.inflight_dec()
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
    """What the request threads, the reapers and the watcher share."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.draining = False
        self.exit_code = 0
        self._locks = {}
        self._locks_guard = threading.Lock()
        self._inflight = 0
        self._idle = threading.Condition()

    def lock_for(self, key):
        """One lock per repo key, created on first use. update and redeploy
        both take it non-blocking; held means 409. GETs never take it."""
        with self._locks_guard:
            return self._locks.setdefault(key, threading.Lock())

    # In flight: requests being handled, plus subprocesses that outlived
    # their request. The drain waits for both to reach zero.
    def inflight_inc(self):
        with self._idle:
            self._inflight += 1

    def inflight_dec(self):
        with self._idle:
            self._inflight -= 1
            self._idle.notify_all()

    def wait_idle(self):
        with self._idle:
            while self._inflight > 0:
                self._idle.wait()


# --- request handling ---------------------------------------------------------

class BadRequest(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    server_version = "git-utils-http"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    # (method, pattern, scope, handler). Order matters: `resolve` is a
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

    def granted(self):
        """The scope the presented token carries, or None.

        Both comparisons are made before either result is used, so how long
        the answer takes says nothing about which token came close.
        """
        header = self.headers.get("Authorization") or ""
        if not header.startswith("Bearer "):
            return None
        given = header[len("Bearer "):].strip().encode()
        cfg = self.state.cfg
        full = hmac.compare_digest(given, cfg.token)
        ro = cfg.token_ro is not None and hmac.compare_digest(given, cfg.token_ro)
        if full:
            return SCOPE_WRITE
        return SCOPE_READ if ro else None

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
        # Split by hand, not by urlsplit: the path is matched AS SENT, as it
        # always was. urlsplit would also route "http://host/health" (an
        # absolute-form target) and "/health#x" as /health. The query is
        # kept raw for the one route that reads it; every other route
        # ignores it, as before.
        path, _, self.query = self.path.partition("?")
        status = None
        used = None
        matched_other_method = False
        self.state.inflight_inc()
        try:
            for route_method, pattern, scope, fn in self.ROUTES:
                m = pattern.match(path)
                if not m:
                    continue
                if route_method != method:
                    matched_other_method = True
                    continue
                if scope is not None:
                    used = self.granted()
                    # 401 gives no hint about which token was wrong. 403
                    # does say why: the caller has already proved it holds a
                    # valid credential, and "read-only" is no secret to it.
                    if used is None:
                        status = self.fail(401, "unauthorized")
                        break
                    if scope == SCOPE_WRITE and used != SCOPE_WRITE:
                        status = self.fail(403, "read-only token")
                        break
                # A restart is pending: nothing new is started, but reads
                # continue -- the CD service may be polling for precisely
                # the result the drain is waiting on.
                if method == "POST" and self.state.draining:
                    status = self.fail(503, "restarting; try again shortly")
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
        finally:
            self.state.inflight_dec()
        # The scope that was used -- never the token. "-" is a public route,
        # or a request that presented nothing valid.
        log.info("%s %s -> %d in %.1fs scope=%s", method, path, status,
                 time.monotonic() - started, used or "-")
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


def _write_route(self, key, args, wall):
    """The shape shared by update and redeploy: take the key's lock without
    waiting, run, and let whoever sees the end release it."""
    state = self.state
    lock = state.lock_for(key)
    if not lock.acquire(blocking=False):
        return self.fail(409, "an update or redeploy is already running for '%s'" % key)
    outcome = run_git_utils(state.cfg, args, wall, on_done=lock.release, state=state)
    return self.outcome_response(outcome)


def r_update(self, m):
    """POST /repositories/:key/update -- repo update <key> [--ref | --latest].

    An empty body is a plain `repo update`, which HONOURS the record's pin;
    `latest: true` is how the caller releases it. commit_id and tag are
    validated here so that nothing shaped like a flag can reach an argv."""
    key = m.group("key")
    if not KEY_RE.match(key):
        return self.fail(400, "invalid repo key")
    body = self.read_body()
    commit = _one_of(body, ("commit_id", "commit-id"))
    tag = body.get("tag")
    latest = body.get("latest")
    given = [v for v in (commit, tag, latest) if v is not None]
    if len(given) > 1:
        raise BadRequest("give at most one of commit_id, tag, latest")
    args = ["repo", "update", key]
    if commit is not None:
        if not isinstance(commit, str) or not COMMIT_RE.match(commit):
            raise BadRequest("commit_id must be 7 to 40 lowercase hex characters")
        args += ["--ref", commit]
    elif tag is not None:
        if not isinstance(tag, str) or not TAG_RE.match(tag):
            raise BadRequest("tag must start with a letter or digit and contain only [A-Za-z0-9._/-]")
        args += ["--ref", tag]
    elif latest is not None:
        if latest is not True:
            raise BadRequest("latest must be true when given")
        args += ["--latest"]
    return _write_route(self, key, args, self.state.cfg.timeout_update)


def r_redeploy(self, m):
    """POST /repositories/:key/redeploy -- repo redeploy <key> [-i].

    -t is per folder and bounds only the pull, so the wall clock is
    locations x timeout + GRACE; the count comes from `repo folders`, whose
    failure (an unknown key, say) answers for the whole request."""
    key = m.group("key")
    if not KEY_RE.match(key):
        return self.fail(400, "invalid repo key")
    body = self.read_body()
    pull = _one_of(body, ("pull_images", "pull-images"))
    if pull is not None and not isinstance(pull, bool):
        raise BadRequest("pull_images must be true or false")
    cfg = self.state.cfg
    count, failed = _count_lines(cfg, ["repo", "folders", key], "repo folders")
    if failed is not None:
        return self.outcome_response(failed)
    args = ["repo", "redeploy", key, "-t", str(cfg.timeout_redeploy)]
    if pull:
        args.append("-i")
    return _write_route(self, key, args, cfg.timeout_redeploy * max(count, 1) + GRACE)


def r_folders(self, m):
    """GET /repositories/:key/folders -- repo folders <key>.

    The array as the CLI prints it, each element carrying its `index`: that
    is how the log endpoint is told which folder to read."""
    key = m.group("key")
    if not KEY_RE.match(key):
        return self.fail(400, "invalid repo key")
    cfg = self.state.cfg
    outcome = run_git_utils(cfg, ["repo", "folders", key], cfg.timeout + GRACE)
    return self.outcome_response(outcome)


def log_switches(raw_query):
    """The log endpoint's query string as `folder log` switches.

    Everything is refused here that the CLI would refuse by its shape, so
    that a 400 costs no subprocess and nothing unchecked reaches an argv.
    Each value travels as --name=value: one argument, which the CLI cannot
    read as a flag whatever it begins with. What a value MEANS -- whether
    the 30th of February exists -- is left to the CLI, whose exit 2 is a 400
    as well.

    keep_blank_values, or `filter=` would be dropped and an empty filter
    could not be told from an absent one. A raw `+` decodes to a space, so a
    zone offset sent unencoded fails the timestamp rule: a visible 400, not
    a silently shifted time."""
    query = urllib.parse.parse_qs(raw_query, keep_blank_values=True)
    for name in query:
        if name not in LOG_PARAMS:
            raise BadRequest("unknown parameter: %s" % name[:64])
    switches = []
    for name in LOG_PARAMS:
        values = query.get(name, [])
        if len(values) > 1 and name != "service":
            raise BadRequest("%s may be given only once" % name)
        for value in values:
            _log_value_check(name, value)
            switches.append("--%s=%s" % (name, value))
    return switches


def _log_value_check(name, value):
    if "\x00" in value:
        # cannot travel in an argv at all; unchecked it is an exception, and a 500
        raise BadRequest("invalid %s" % name)
    if name == "tail":
        if not LOG_TAIL_RE.match(value) or not 1 <= int(value) <= LOG_TAIL_MAX:
            raise BadRequest("tail must be a whole number from 1 to %d" % LOG_TAIL_MAX)
    elif name in ("since", "until"):
        if not (LOG_TS_RE.match(value) or LOG_DUR_RE.match(value)):
            raise BadRequest(
                "invalid %s: expected a timestamp with a zone, such as 2026-11-23T18:00:55Z, "
                "or a duration such as 10m or 1h30m (a + in a zone offset must be sent as %%2B)" % name)
    elif name == "service":
        if value == "":
            raise BadRequest("service must not be empty")
    elif name == "filter":
        if value == "":
            raise BadRequest("filter must not be empty")
        if len(value) > LOG_FILTER_MAX:
            raise BadRequest("filter must be at most %d characters" % LOG_FILTER_MAX)


def r_log(self, m):
    """GET /repositories/:key/folders/:index/log -- folder log <path>.

    Two invocations: `repo folders` to turn the index into a path, then
    `folder log` on that path. An index is a position, not an identity --
    locations are kept sorted, so a clone or a move between the two calls
    can shift it -- and the answer says which folder was read: result.path.

    No lock is taken and nothing is written, so this is served while an
    update holds the key and during a drain, like every GET."""
    key = m.group("key")
    if not KEY_RE.match(key):
        return self.fail(400, "invalid repo key")
    raw_index = m.group("index")
    if not INDEX_RE.match(raw_index):
        return self.fail(400, "invalid folder index")
    switches = log_switches(self.query)
    cfg = self.state.cfg
    folders = run_git_utils(cfg, ["repo", "folders", key], cfg.timeout + GRACE)
    if folders.exit_code != 0 or not isinstance(folders.document, list):
        if folders.timed_out or folders.document is None:
            return self.outcome_response(folders)    # the unknown key's 404 is here
        return self.fail(500, "unexpected answer from repo folders")
    listed = folders.document
    position = int(raw_index) if len(raw_index) <= INDEX_DIGITS else len(listed)
    if position >= len(listed):
        return self.fail(404, "no folder at index %s for '%s'" % (raw_index[:INDEX_DIGITS + 1], key))
    entry = listed[position]
    path = entry.get("path") if isinstance(entry, dict) else None
    # Absolute, so it cannot be read as a flag either. The store holds
    # nothing else; this is the check that says so.
    if not isinstance(path, str) or not path.startswith("/"):
        return self.fail(500, "unexpected answer from repo folders")
    outcome = run_git_utils(cfg, ["folder", "log", path, "-t", str(cfg.timeout)] + switches,
                            cfg.timeout + GRACE)
    return self.outcome_response(outcome)


def _count_lines(cfg, args, what):
    """(count, None) from a line-per-item git-utils listing, or (0, Outcome)
    when it could not run.

    `repo list` and `repo folders` print one line per item in their plain
    form, so these are the raw invocations in the file -- no --output-format
    -- and a failure (no store, unknown key) answers for the whole request."""
    argv = [cfg.git_utils] + list(args)
    log.info("run: %s", _shown(args))
    try:
        out = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True,
                             text=True, timeout=cfg.timeout + GRACE)
    except subprocess.TimeoutExpired:
        return 0, Outcome(timed_out=True, error="%s still running after %d s" % (what, cfg.timeout + GRACE))
    if out.returncode != 0:
        return 0, Outcome(exit_code=out.returncode, error=_last_line(out.stderr))
    return len([l for l in out.stdout.splitlines() if l.strip()]), None


def _count_repos(cfg):
    return _count_lines(cfg, ["repo", "list"], "repo list")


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
    ("GET",  re.compile(r"^/health$"),                        None,        Handler.r_health),
    ("GET",  re.compile(r"^/repositories$"),                  SCOPE_READ,  Handler.r_list),
    ("POST", re.compile(r"^/repositories/resolve$"),          SCOPE_READ,  Handler.r_resolve),
    ("GET",  re.compile(r"^/repositories/(?P<key>[^/]+)$"),   SCOPE_READ,  Handler.r_status),
    ("GET",  re.compile(r"^/repositories/(?P<key>[^/]+)/folders$"),  SCOPE_READ,  r_folders),
    ("GET",  re.compile(r"^/repositories/(?P<key>[^/]+)/folders/(?P<index>[^/]+)/logs?$"),
                                                              SCOPE_READ,  r_log),
    ("POST", re.compile(r"^/repositories/(?P<key>[^/]+)/update$"),   SCOPE_WRITE, r_update),
    ("POST", re.compile(r"^/repositories/(?P<key>[^/]+)/redeploy$"), SCOPE_WRITE, r_redeploy),
]


# --- main ---------------------------------------------------------------------

def watch_self(srv, path):
    """Restart when this file changes on disk.

    The source lives in a checkout that git-utils may well manage -- on a
    host that deploys this repository through the CD service, an update
    replaces server.py under the running process, and Python keeps running
    the old code until restarted. So: poll the mtime; on a change wait for
    WATCH_QUIET of silence (a reset writes files one at a time); then DRAIN
    -- refuse new POSTs, keep serving GETs, wait for every request and every
    background subprocess to finish -- and exit EXIT_RESTART for systemd.

    Exiting under a running `git reset --hard` or `docker compose up` would
    take it down with the cgroup; the wait is what prevents that."""
    state = srv.state
    try:
        last = os.stat(path).st_mtime
    except OSError:
        log.warning("cannot stat %s; self-restart disabled", path)
        return
    changed_at = None
    while True:
        time.sleep(WATCH_POLL)
        try:
            now_mtime = os.stat(path).st_mtime
        except OSError:
            continue                       # mid-rewrite; look again
        if now_mtime != last:
            last = now_mtime
            changed_at = time.monotonic()
            log.info("%s changed; restarting after %.0fs of quiet", path, WATCH_QUIET)
            continue
        if changed_at is not None and time.monotonic() - changed_at >= WATCH_QUIET:
            break
    state.draining = True
    log.info("draining: new POSTs refused until restart")
    state.wait_idle()
    state.exit_code = EXIT_RESTART
    log.info("idle; exiting %d for systemd to restart", EXIT_RESTART)
    srv.shutdown()                         # returns serve_forever in main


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
    threading.Thread(target=watch_self, args=(srv, os.path.realpath(__file__)),
                     name="watcher", daemon=True).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    srv.server_close()
    return srv.state.exit_code


if __name__ == "__main__":
    sys.exit(main())
