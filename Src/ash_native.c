/*
 * ash_native.c - native ash integration for the ash zsh fork.
 *
 * This file is the "native hook" seam.  It is compiled into the main zsh
 * binary (see Src/zsh.mdd) and is called from the top-level command loop and
 * from execstring(), so command_start/command_end capture does not depend on
 * shell-level preexec/precmd functions being installed.
 *
 * Redaction and the event schema are NOT reimplemented here.  Events are sent
 * to the same ash_sink.py CLI the stock hooks use; that module owns
 * clean_and_redact(), session naming, locking and the JSONL format.
 *
 * Safety: the only agent entry point is the ash-ask builtin.  It checks the
 * ASH_AGENT_ENABLED opt-in gate before spawning anything and waits at most
 * ASH_ASK_TIMEOUT seconds.  Policy and execution are delegated to ash's own
 * Python path via ash/ash_exec_bridge.py under ASH_ZSH_ROOT: L1+ executes the
 * agent's proposal, L0 denies it.  Nothing is ever inserted into the command
 * line by the native layer.
 */

#include "zsh.mdh"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <string.h>
#include <strings.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>

#define ASH_MAX_TEXT      4096
#define ASH_MAX_OUTPUT    65536
#define ASH_MAX_QUERY     2000
#define ASH_DEFAULT_TIMEOUT 45
#define ASH_MAX_TIMEOUT   600

static char *ash_session;
static char *ash_last_cmd;
static char *ash_started_ms;
static int  ash_pending;

/* Fetch an environment value as a plain (unmetafied) zsh-owned string. */
static char *
ash_env(const char *name)
{
    char *v = zgetenv((char *) name);
    int len = 0;

    if (!v)
	return NULL;
    v = unmetafy(ztrdup(v), &len);
    return v;
}

static int
ash_env_is_on(const char *name)
{
    char *v = ash_env(name);
    int on = 0;

    if (v && (!strcmp(v, "1") || !strcasecmp(v, "true") ||
	      !strcasecmp(v, "yes")))
	on = 1;
    if (v)
	zsfree(v);
    return on;
}

/* Where the ash Python code lives.  ASH_ROOT wins; then $HOME. */
static char *
ash_root(void)
{
    char *v = ash_env("ASH_ROOT");
    char *home;
    char *out;
    int len;

    if (v && *v)
	return v;
    if (v)
	zsfree(v);
    home = ash_env("HOME");
    if (!home || !*home) {
	if (home)
	    zsfree(home);
	return ztrdup("/home/pankajgarkoti/Desktop/code/ash");
    }
    len = strlen(home) + strlen("/Desktop/code/ash") + 1;
    out = zalloc(len);
    snprintf(out, len, "%s/Desktop/code/ash", home);
    zsfree(home);
    return out;
}

/* Where this fork's Python bridge lives.  ASH_ROOT may point elsewhere. */
static char *
ash_zsh_root(void)
{
    char *v = ash_env("ASH_ZSH_ROOT");
    char *home;
    char *out;
    int len;

    if (v && *v)
	return v;
    if (v)
	zsfree(v);
    home = ash_env("HOME");
    if (!home || !*home) {
	if (home)
	    zsfree(home);
	return ztrdup("/home/pankajgarkoti/Desktop/code/ash-zsh");
    }
    len = strlen(home) + strlen("/Desktop/code/ash-zsh") + 1;
    out = zalloc(len);
    snprintf(out, len, "%s/Desktop/code/ash-zsh", home);
    zsfree(home);
    return out;
}

static long long
ash_now_ms(void)
{
    struct timeval tv;

    gettimeofday(&tv, NULL);
    return ((long long) tv.tv_sec * 1000) + (tv.tv_usec / 1000);
}

/* Send one event to the source-of-truth sink.  Never waits on a daemon. */
static void
ash_spawn_sink(const char *kind, const char *text, int have_exit,
	       int exit_code, const char *started)
{
    char rootbuf[PATH_MAX];
    char sinkbuf[PATH_MAX];
    char exitbuf[32];
    char *root = ash_root();
    char *argv[16];
    int n = 0;
    pid_t pid;
    sigset_t set, oldset;
    int nullfd;

    if (!root)
	return;
    snprintf(rootbuf, sizeof(rootbuf), "%s", root);
    zsfree(root);
    snprintf(sinkbuf, sizeof(sinkbuf), "%s/src/ash_sink.py", rootbuf);

    argv[n++] = (char *) "python3";
    argv[n++] = (char *) "-B";
    argv[n++] = sinkbuf;
    argv[n++] = (char *) "--session";
    argv[n++] = ash_session;
    argv[n++] = (char *) "--kind";
    argv[n++] = (char *) kind;
    argv[n++] = (char *) "--text";
    argv[n++] = (char *) text;
    if (have_exit) {
	snprintf(exitbuf, sizeof(exitbuf), "%d", exit_code);
	argv[n++] = (char *) "--exit";
	argv[n++] = exitbuf;
	if (started && *started) {
	    argv[n++] = (char *) "--started";
	    argv[n++] = (char *) started;
	}
    }
    argv[n] = NULL;

    /* Keep zsh's SIGCHLD reaper away from this child until we have waited. */
    sigemptyset(&set);
    sigaddset(&set, SIGCHLD);
    sigprocmask(SIG_BLOCK, &set, &oldset);
    pid = fork();
    if (pid == 0) {
	sigprocmask(SIG_SETMASK, &oldset, NULL);
	nullfd = open("/dev/null", O_RDWR);
	if (nullfd >= 0) {
	    dup2(nullfd, 0);
	    dup2(nullfd, 1);
	    dup2(nullfd, 2);
	    if (nullfd > 2)
		close(nullfd);
	}
	execvp(argv[0], argv);
	_exit(127);
    }
    if (pid > 0) {
	int status;
	while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
	    ;
    }
    sigprocmask(SIG_SETMASK, &oldset, NULL);
}

/**/
mod_export void
ash_native_init(void)
{
    char *s = ash_env("ASH_SESSION");
    char *shared = ash_env("ASH_SESSION_SHARED");
    char buf[256];

    if (s && *s) {
	if (shared && (!strcmp(shared, "1") ||
		       !strcasecmp(shared, "true") ||
		       !strcasecmp(shared, "yes"))) {
	    /* Explicit opt-in: one deliberately shared, pinned session name. */
	    ash_session = ztrdup(s);
	} else {
	    /* An env-pinned ASH_SESSION is namespaced per pid.  Two shells
	     * started with the same exported name must never silently share
	     * one transcript session; ASH_SESSION_SHARED=1 opts back in. */
	    snprintf(buf, sizeof(buf), "%s-%d", s, (int) getpid());
	    ash_session = ztrdup(buf);
	}
    } else {
	time_t now = time(NULL);
	struct tm *tm = localtime(&now);

	if (tm)
	    strftime(buf, sizeof(buf), "ash-%Y%m%d", tm);
	else
	    snprintf(buf, sizeof(buf), "ash-00000000");
	snprintf(buf + strlen(buf), sizeof(buf) - strlen(buf), "-%d",
		 (int) getpid());
	ash_session = ztrdup(buf);
    }
    if (s)
	zsfree(s);
    if (shared)
	zsfree(shared);
    /* Expose the exact session name to shell status/prompt integration. */
    setsparam("ASH_SESSION", ztrdup(ash_session));
}

/* Print the native per-process session id.  This is the single source of
 * truth for every fork-side writer: shell code must never pass a session
 * name an rc file could pin to a shared value. */
/**/
mod_export int
bin_ash_session(char *name, char **argv, UNUSED(Options ops), UNUSED(int func))
{
    if (argv && argv[0]) {
	zwarnnam(name, "usage: ash-session");
	return 1;
    }
    if (!ash_session) {
	zwarnnam(name, "ash session not initialised");
	return 1;
    }
    fprintf(stdout, "%s\n", ash_session);
    fflush(stdout);
    return 0;
}

/**/
mod_export void
ash_native_cmd_start(char *cmd)
{
    char *txt;
    int len;
    char buf[32];

    if (!ash_session || ash_env_is_on("ASH_NATIVE_DISABLED"))
	return;

    txt = unmetafy(ztrdup(cmd ? cmd : ""), &len);
    if (len > ASH_MAX_TEXT) {
	txt[ASH_MAX_TEXT] = '\0';
	len = ASH_MAX_TEXT;
    }
    if (ash_last_cmd)
	zsfree(ash_last_cmd);
    ash_last_cmd = ztrdup(txt);
    if (ash_started_ms)
	zsfree(ash_started_ms);
    snprintf(buf, sizeof(buf), "%lld", ash_now_ms());
    ash_started_ms = ztrdup(buf);
    ash_pending = 1;
    ash_spawn_sink("command_start", txt, 0, 0, NULL);
    zsfree(txt);
}

/**/
mod_export void
ash_native_cmd_end(int status)
{
    if (!ash_session || !ash_pending)
	return;
    ash_pending = 0;
    ash_spawn_sink("command_end", ash_last_cmd ? ash_last_cmd : "",
		   1, status, ash_started_ms);
}

/*
 * Run a child with a bounded wait.  Returns a zalloc'd NUL-terminated buffer,
 * or NULL on spawn failure / timeout.  SIGCHLD is blocked so zsh's job reaper
 * cannot consume the status before we do.
 */
static char *
ash_capture(char **cmdargv, int timeout, int *status_out)
{
    int fds[2];
    char *buf;
    pid_t pid;
    sigset_t set, oldset;
    struct timespec deadline, now;
    int len = 0, done = 0, killed = 0;
    char tmp[4096];

    if (pipe(fds) < 0)
	return NULL;
    fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL, 0) | O_NONBLOCK);
    sigemptyset(&set);
    sigaddset(&set, SIGCHLD);
    sigprocmask(SIG_BLOCK, &set, &oldset);
    pid = fork();
    if (pid == 0) {
	int nullfd;
	sigprocmask(SIG_SETMASK, &oldset, NULL);
	dup2(fds[1], 1);
	close(fds[0]);
	close(fds[1]);
	/* The bridge must not inherit the ZLE terminal on stdin: a provider
	 * that sees a TTY switches to interactive output and emits no ash tags. */
	nullfd = open("/dev/null", O_RDONLY);
	if (nullfd >= 0) {
	    dup2(nullfd, 0);
	    if (nullfd > 2)
		close(nullfd);
	}
	nullfd = open("/dev/null", O_WRONLY);
	if (nullfd >= 0) {
	    dup2(nullfd, 2);
	    if (nullfd > 2)
		close(nullfd);
	}
	execvp(cmdargv[0], cmdargv);
	_exit(127);
    }
    if (pid < 0) {
	close(fds[0]);
	close(fds[1]);
	sigprocmask(SIG_SETMASK, &oldset, NULL);
	return NULL;
    }
    close(fds[1]);
    buf = zalloc(ASH_MAX_OUTPUT + 1);
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += timeout;

    while (!done) {
	ssize_t r;
	struct pollfd pfd;

	while ((r = read(fds[0], tmp, sizeof(tmp))) > 0) {
	    if (len + r > ASH_MAX_OUTPUT)
		r = ASH_MAX_OUTPUT - len;
	    if (r > 0) {
		memcpy(buf + len, tmp, (size_t) r);
		len += (int) r;
	    }
	}
	if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK &&
	    errno != EINTR)
	    break;
	if (waitpid(pid, status_out, WNOHANG) == pid) {
	    done = 1;
	    break;
	}
	clock_gettime(CLOCK_MONOTONIC, &now);
	if (now.tv_sec > deadline.tv_sec ||
	    (now.tv_sec == deadline.tv_sec && now.tv_nsec >= deadline.tv_nsec)) {
	    kill(pid, SIGKILL);
	    waitpid(pid, status_out, 0);
	    killed = 1;
	    done = 1;
	    break;
	}
	pfd.fd = fds[0];
	pfd.events = POLLIN;
	pfd.revents = 0;
	poll(&pfd, 1, 50);
    }
    /* Drain whatever the child wrote before it exited. */
    for (;;) {
	ssize_t r = read(fds[0], tmp, sizeof(tmp));

	if (r <= 0)
	    break;
	if (len + r > ASH_MAX_OUTPUT)
	    r = ASH_MAX_OUTPUT - len;
	if (r > 0) {
	    memcpy(buf + len, tmp, (size_t) r);
	    len += (int) r;
	}
    }
    close(fds[0]);
    sigprocmask(SIG_SETMASK, &oldset, NULL);
    if (killed) {
	zsfree(buf);
	return NULL;
    }
    buf[len] = '\0';
    return buf;
}

/* Decode the shell-escaped text produced by ash_agent.format_ash_reply(). */
static char *
ash_decode_reply(const char *p)
{
    char *q;
    char *out;
    int i, j = 0, k = 0;

    q = zalloc(strlen(p) + 1);
    if (*p == '\'') {
	p++;
	while (*p) {
	    /* Python shlex.quote writes ' as '"'"' inside a quoted field. */
	    if (*p == '\'' && p[1] == '"' && p[2] == '\'' &&
		p[3] == '"' && p[4] == '\'') {
		q[j++] = '\'';
		p += 5;
	    } else if (*p == '\\' && p[1] == '\'' && p[2] == '\'') {
		q[j++] = '\'';
		p += 3;
	    } else if (*p == '\'') {
		break;
	    } else {
		q[j++] = *p++;
	    }
	}
    } else {
	while (*p)
	    q[j++] = *p++;
    }
    q[j] = '\0';
    out = zalloc((size_t) j * 2 + 1);
    for (i = 0; i < j; i++) {
	if (q[i] == '\\' && i + 1 < j) {
	    if (q[i + 1] == 'n') {
		out[k++] = '\n';
		i++;
	    } else if (q[i + 1] == '\\') {
		out[k++] = '\\';
		i++;
	    } else {
		out[k++] = q[i];
	    }
	} else {
	    out[k++] = q[i];
	}
    }
    out[k] = '\0';
    zsfree(q);
    return out;
}

/* Extract the first ash_reply line from the agent's tagged stdout. */
static char *
ash_reply_from_output(char *output)
{
    char *line;
    char *reply = NULL;

    for (line = output; line && *line;) {
	char *end = strchr(line, '\n');
	char *save;

	if (end)
	    *end = '\0';
	if (!strncmp(line, "ash_reply ", 10)) {
	    save = ztrdup(line + 10);
	    reply = ash_decode_reply(save);
	    zsfree(save);
	    if (end)
		*end = '\n';
	    break;
	}
	if (!end)
	    break;
	*end = '\n';
	line = end + 1;
    }
    return reply;
}

/*
 * Decode one field of an `ash_exec` line.  shlex.quote() leaves safe words
 * bare and quotes the rest; literal newlines and backslashes were encoded as
 * \n and \\ by the bridge, the same way ash_agent encodes ash_reply.
 */
static char *
ash_next_field(const char **pp)
{
    const char *p = *pp;
    char *raw;
    char *out;
    int i = 0, j = 0, k = 0;

    while (*p == ' ' || *p == '\t')
	p++;
    raw = zalloc(strlen(p) + 1);
    if (*p == '\'') {
	p++;
	while (*p) {
	    /* Python shlex.quote writes ' as '"'"' inside a quoted field. */
	    if (*p == '\'' && p[1] == '"' && p[2] == '\'' &&
		p[3] == '"' && p[4] == '\'') {
		raw[i++] = '\'';
		p += 5;
	    } else if (*p == '\\' && p[1] == '\'' && p[2] == '\'') {
		raw[i++] = '\'';
		p += 3;
	    } else if (*p == '\'') {
		break;
	    } else {
		raw[i++] = *p++;
	    }
	}
	if (*p == '\'')
	    p++;
    } else {
	while (*p && *p != ' ' && *p != '\t')
	    raw[i++] = *p++;
    }
    raw[i] = '\0';
    *pp = p;
    out = zalloc((size_t) i * 2 + 1);
    for (j = 0; j < i; j++) {
	if (raw[j] == '\\' && j + 1 < i) {
	    if (raw[j + 1] == 'n') {
		out[k++] = '\n';
		j++;
		continue;
	    }
	    if (raw[j + 1] == '\\') {
		out[k++] = '\\';
		j++;
		continue;
	    }
	}
	out[k++] = raw[j];
    }
    out[k] = '\0';
    zsfree(raw);
    return out;
}

/* Publish the bridge's execution result as shell parameters. */
static void
ash_apply_exec(char *output)
{
    char *line;

    for (line = output; line && *line;) {
	char *end = strchr(line, '\n');
	const char *p;
	char *status, *code, *command, *detail;

	if (end)
	    *end = '\0';
	if (!strncmp(line, "ash_exec ", 9)) {
	    p = line + 9;
	    status = ash_next_field(&p);
	    code = ash_next_field(&p);
	    command = ash_next_field(&p);
	    detail = ash_next_field(&p);
	    setsparam("ASH_EXEC_STATUS", ztrdup(status));
	    setsparam("ASH_EXEC_EXIT", ztrdup(code));
	    setsparam("ASH_EXEC_COMMAND", ztrdup(command));
	    if (!strcmp(status, "denied"))
		setsparam("ASH_EXEC_REASON", ztrdup(detail));
	    else
		setsparam("ASH_EXEC_OUTPUT", ztrdup(detail));
	    zsfree(status);
	    zsfree(code);
	    zsfree(command);
	    zsfree(detail);
	    if (end)
		*end = '\n';
	    break;
	}
	if (!end)
	    break;
	*end = '\n';
	line = end + 1;
    }
}

/**/
mod_export int
bin_ash_ask(char *name, char **argv, UNUSED(Options ops), UNUSED(int func))
{
    char *query;
    char *zroot;
    char *level;
    char *to;
    char *out;
    char *reply;
    char *decision;
    char *force;
    char script[PATH_MAX];
    char lvlbuf[32];
    char tobuf[32];
    int qlen = 0, len, i, n = 0, timeout = ASH_DEFAULT_TIMEOUT;
    int status = 0;
    int routed;
    char *av[20];

    /* Opt-in gate first: no spawn, no transcript turn, no provider call. */
    if (!ash_env_is_on("ASH_AGENT_ENABLED")) {
	zwarnnam(name, "ash agent path is disabled; set ASH_AGENT_ENABLED=1");
	return 2;
    }

    /* The Enter widget calls the router first and exports its JSON decision
     * here.  Without it this remains the explicit '?' agent turn. */
    decision = ash_env("ASH_ROUTER_DECISION");
    force = ash_env("ASH_ROUTE_FORCE");
    routed = decision && *decision;

    /* zsh builtin argv[0] is the first user argument, not the command name. */
    for (i = 0; argv[i]; i++)
	qlen += strlen(argv[i]) + 1;
    if (qlen <= 1) {
	zwarnnam(name, "usage: ash-ask <query>");
	return 1;
    }
    /* Never show a stale execution result from an earlier turn. */
    setsparam("ASH_EXEC_STATUS", ztrdup(""));
    setsparam("ASH_EXEC_EXIT", ztrdup(""));
    setsparam("ASH_EXEC_COMMAND", ztrdup(""));
    setsparam("ASH_EXEC_OUTPUT", ztrdup(""));
    setsparam("ASH_EXEC_REASON", ztrdup(""));
    if (qlen > ASH_MAX_QUERY)
	qlen = ASH_MAX_QUERY;
    query = zalloc((size_t) qlen + 3);
    /* The widget passes a user query that may already start with '?'.
     * Do not add a second sigil: it produced '? ? ...' in the prompt and
     * made the first test turns look broken (1 Dec -> 2 Dec). */
    len = 0;
    for (i = 0; argv[i] && len < qlen + 2; i++) {
	char *orig = unmetafy(ztrdup(argv[i]), NULL);
	char *w = orig;
	int wl;

	if (i == 0 && !routed) {
	    if (*w == '?') {
		query[len++] = '?';
		query[len++] = ' ';
		w++;
		if (*w == ' ')
		    w++;
	    } else {
		query[len++] = '?';
		query[len++] = ' ';
	    }
	}
	wl = strlen(w);
	if (wl > qlen + 2 - len)
	    wl = qlen + 2 - len;
	memcpy(query + len, w, (size_t) wl);
	len += wl;
	if (i > 0 && len < qlen + 2)
	    query[len++] = ' ';
	zsfree(orig);
    }
    query[len] = '\0';

    zroot = ash_zsh_root();
    if (!zroot) {
	zsfree(query);
	return 1;
    }
    snprintf(script, sizeof(script), "%s/ash/ash_exec_bridge.py", zroot);
    zsfree(zroot);

    level = ash_env("ASH_LEVEL");
    if (!level || !*level) {
	if (level)
	    zsfree(level);
	level = ztrdup("L1");
    }
    snprintf(lvlbuf, sizeof(lvlbuf), "%s", level);
    zsfree(level);

    to = ash_env("ASH_ASK_TIMEOUT");
    if (to && *to) {
	int t = atoi(to);

	if (t > 0 && t <= ASH_MAX_TIMEOUT)
	    timeout = t;
    }
    if (to)
	zsfree(to);
    snprintf(tobuf, sizeof(tobuf), "%d", timeout);

    /* Explicit press: --line starts '?'.  Routed line: pass the router's JSON
     * decision and any post-router force straight through to the bridge. */
    av[n++] = (char *) "python3";
    av[n++] = (char *) "-B";
    av[n++] = script;
    av[n++] = (char *) "--line";
    av[n++] = query;
    av[n++] = (char *) "--session";
    av[n++] = ash_session;
    av[n++] = (char *) "--level";
    av[n++] = lvlbuf;
    av[n++] = (char *) "--timeout";
    av[n++] = tobuf;
    if (routed) {
	av[n++] = (char *) "--decision";
	av[n++] = decision;
	if (force && *force) {
	    av[n++] = (char *) "--force";
	    av[n++] = force;
	}
    }
    av[n] = NULL;

    out = ash_capture(av, timeout, &status);
    zsfree(query);
    if (decision)
	zsfree(decision);
    if (force)
	zsfree(force);
    if (!out) {
	zwarnnam(name, "ash agent call timed out or failed after %ds",
		 timeout);
	return 3;
    }
    ash_apply_exec(out);
    reply = ash_reply_from_output(out);
    if (!reply) {
	zsfree(out);
	zwarnnam(name, "ash agent returned no reply");
	return 1;
    }
    setsparam("ASH_REPLY", reply);
    zsfree(out);
    return 0;
}
