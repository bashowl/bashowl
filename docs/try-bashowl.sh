#!/bin/sh
# Try bashowl: it shows what a command will do while you type it, before you press Enter.
#
#     bash try-bashowl.sh              open a practice shell in a folder of sample files
#     bash try-bashowl.sh --install    keep it, for your own user only
#
# Trying it installs nothing, needs no root, and does not touch your files or your settings.
# This one file holds the whole program: the C source, the bash source, and a ready-made copy of the
# plugin for 64-bit PCs, which is used only if you have no C compiler.
# Licence: GPL-3.0-or-later. "make try" in the project folder builds this file.

[ -n "$BASH_VERSION" ] || exec bash "$0" "$@"          # in case it was started with a plain "sh"

say()  { printf '%s\n' "$@"; }
fail() { say "$@" >&2; exit 1; }

# ---- What is inside ---------------------------------------------------------------------------------

file_c() { cat <<'END_OF_THIS_PART'
/*
 * bashowl.c - draws a live preview under the bash prompt.
 *
 * Bash gives scripts no way to run something on every keystroke, so this is a small plugin that bash
 * loads into itself with "enable -f". It uses hooks that readline, bash's line editor, offers:
 *
 *   rl_getc_function        waits for a key. We wait for a key or for a finished preview.
 *   rl_redisplay_function   runs whenever the line is drawn. We let readline draw it, then add rows below.
 *
 * The second hook is in place only while bash is waiting for keys. If readline finds it set while it is
 * starting up, or when TERM changes, it does not read what the terminal can do, and long lines break.
 *
 * The preview is worked out in a forked copy of the shell, so typing never waits for it, and the copy
 * sees the same folder, variables, aliases and options as the real one.
 *
 * Only names exported by the bash program are used, so no bash headers are needed to build this.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <unistd.h>
#include <wchar.h>
#include <wctype.h>

/* ---- What we borrow from bash and readline ---- */
typedef struct word_desc { char *word; int flags; } WORD_DESC;
typedef struct word_list { struct word_list *next; WORD_DESC *word; } WORD_LIST;
struct builtin { char *name; int (*function)(WORD_LIST *); int flags; char *const *long_doc; const char *short_doc; char *handle; };

extern char *rl_line_buffer;
extern int rl_end, rl_point, rl_readline_state, _rl_vis_botlin, _rl_last_v_pos;
extern FILE *rl_outstream, *rl_instream;
extern void (*rl_redisplay_function)(void), rl_redisplay(void), rl_get_screen_size(int *, int *);
extern int (*rl_getc_function)(FILE *), rl_getc(FILE *), (*rl_signal_event_hook)(void), rl_pending_signal(void);
extern void rl_check_signals(void), (*rl_deprep_term_function)(void), rl_deprep_terminal(void);
extern void *rl_attempted_completion_function;
extern char *current_prompt_string, *ps1_prompt;
extern char **history_tokenize(const char *);
extern int history_expand(const char *, char **), history_expansion, expand_aliases;
extern char *alias_expand(const char *);
extern void *make_new_array_variable(char *), *bind_array_element(void *, long, char *, int), *xmalloc(size_t);
extern int parse_and_execute(char *, const char *, int), subshell_environment;
extern void without_job_control(void), restore_original_signals(void), setifs(void *);
extern int change_flag(int, int), function_trace_mode, error_trace_mode, unbound_vars_is_error;
extern void *shell_variables, *global_variables, *find_variable(const char *), *bind_variable(const char *, char *, int);
extern int variable_context;
extern char *get_string_value(const char *);
extern WORD_DESC *make_word(const char *);
extern WORD_LIST *make_word_list(WORD_DESC *, WORD_LIST *), *expand_words(WORD_LIST *);

#define SEARCHING 0x180          /* readline is searching the history */
#define EVAL_FLAGS (0x1 | 0x4)   /* not interactive, and keep out of the history */
#define ROWS 7
#define ROW_BYTES 1024

static int enabled, job = -1, nrows, stale, drawn, strict;
static pid_t worker;
static char *engine, *commands;    /* the text of engine.bash, and the list of commands at its top */
static char row[ROWS][ROW_BYTES], tint[ROWS], *last, inbox[65536];
static size_t have;

static char *copy(const char *s) { return strcpy(xmalloc(strlen(s) + 1), s); }

/* ---- Working out a preview, away from the keyboard ---- */

/* The line as bash will really see it, after !history and aliases. */
static char *resolve(const char *line) {
  char *a = copy(line), *b = NULL;
  if (history_expansion && strchr(a, '!')) {
    int r = history_expand(a, &b);
    if (r < 0 || r == 2 || !b) { free(a); return copy(""); }
    free(a); a = b;
  }
  if (expand_aliases && (b = alias_expand(a))) { free(a); a = b; }
  return a;
}

/* Reads engine.bash. Only the copies of the shell run it, so that its functions never show up in the real one. */
static int read_engine(const char *path) {
  static const char mark[] = "\nBASHOWL_COMMANDS='";
  char *text = NULL, *list; size_t room = 0; FILE *f = fopen(path, "re"); ssize_t n = f ? getdelim(&text, &room, 0, f) : -1;
  if (f) fclose(f);
  if (n <= 0 || !(list = strstr(text, mark))) { free(text); return 0; }
  list += sizeof mark - 1;
  free(engine); free(commands);
  engine = text; commands = strndup(list, strcspn(list, "'"));
  return 1;
}

/* Cheap check, so that most lines never start a worker at all. */
static int listed(const char *list, const char *w, size_t len) {
  size_t n;
  for (; *list; list += n) { list += strspn(list, " "); n = strcspn(list, " "); if (n && n == len && !strncmp(list, w, n)) return 1; }
  return 0;
}

static int worth_a_look(const char *s) {
  if (strchr(s, '>')) return 1;
  while (commands && *s) {
    size_t n; const char *slash, *w;
    s += strspn(s, " \t;&|(\\");
    n = strcspn(s, " \t;&|()");
    for (w = s, slash = s; slash < s + n; slash++) if (*slash == '/') w = slash + 1;
    if (s[n] && listed(commands, w, s + n - w)) return 1;
    s += n; if (*s) s++;
  }
  return 0;
}

static int name_char(int c) { return c == '_' || (c >= '0' && c <= '9') || ((c | 32) >= 'a' && (c | 32) <= 'z'); }

/* Reads a word the way bash would. Returns 0 if it is safe to expand, 1 if expanding it would run code
 * or needs something we cannot know, 2 if a quote is still open. Names one variable that is empty. */
static int vet(const char *w, char *blank, size_t room) {
  int quote = 0, digits = 0, range = 0; const char *s;
  if (*w && strchr(";&|<>()", *w)) return 1;
  for (s = w; *s; s++) {
    if (quote == '\'') { if (*s == '\'') quote = 0; continue; }
    if (quote == 'C') { if (*s == '\\' && s[1]) s++; else if (*s == '\'') quote = 0; continue; }
    if (*s == '\\') { if (!s[1]) return 2; s++; continue; }
    if (*s == '"') { quote = quote ? 0 : '"'; continue; }
    if (!quote && *s == '\'') { quote = '\''; continue; }
    if (*s == '`') return 1;
    if (!quote && (*s == '<' || *s == '>') && s[1] == '(') return 1;
    if (!quote) {                                   /* {1..999999} would take forever */
      if (*s == '.' && s[1] == '.') range = 1;
      digits = *s >= '0' && *s <= '9' ? digits + 1 : 0;
      if (range && digits > 4) return 1;
    }
    if (*s == '$' && s[1]) {
      const char *n = s + 1, *e; char name[128]; int brace = *n == '{';
      if (*n == '(' || *n == '[') return 1;
      if (!quote && *n == '\'') { quote = 'C'; s++; continue; }
      if (brace) n++;
      if (strchr("0123456789@*#?-", *n) || (*n == '_' && !name_char(n[1]))) return 1;   /* $1, $?, $_ differ in here */
      for (e = n; name_char(*e); e++) ;
      if (brace && *e != '}') return 1;             /* ${x:=y} and friends can change things */
      if (e > n && e - n < 127) {
        const char *v;
        memcpy(name, n, e - n); name[e - n] = 0; v = get_string_value(name);
        if (!v && strict) return 3;                 /* "set -u" is on, so bash itself would stop here */
        if (!v || !*v) snprintf(blank, room, "$%s", name);
        s = brace ? e : e - 1;
      }
    }
  }
  return quote ? 2 : 0;
}

/* Expands one word in the scope of the prompt, so that "rm $i" means your $i and not one of the engine's. */
static int expand(const char *word) {
  static long blanks; long i = 0; int verdict, depth = variable_context;
  void *scope = shell_variables, *reply, *empty; WORD_LIST *l = NULL; char blank[140] = "";
  shell_variables = global_variables; variable_context = 0; setifs(find_variable("IFS"));
  if (!(verdict = vet(word, blank, sizeof blank))) l = expand_words(make_word_list(make_word(word), NULL));
  shell_variables = scope; variable_context = depth; setifs(find_variable("IFS"));
  if (verdict || !(reply = find_variable("reply"))) return verdict ? verdict : 1;
  if (*blank && (empty = find_variable("empty"))) bind_array_element(empty, blanks++, blank, 0);
  for (; l; l = l->next) bind_array_element(reply, i++, l->word->word, 0);
  return 0;
}

/* Runs in the copy. The copy must never run the user's traps, or trip over options such as "set -e". */
static int run_engine(const char *line) {
  static const char off[] = "euxv"; char **t = history_tokenize(line); long i;
  function_trace_mode = error_trace_mode = 0;       /* so that the next line drops every trap */
  restore_original_signals(); without_job_control(); subshell_environment = 0x8;
  strict = unbound_vars_is_error; expand_aliases = 0;   /* aliases in the line are already resolved; ours must not change */
  for (i = 0; off[i]; i++) change_flag(off[i], '+');
  void *words = make_new_array_variable(copy("OWL_TOK"));
  for (i = 0; t && t[i]; i++) bind_array_element(words, i, t[i], 0);
  if (engine) parse_and_execute(copy(engine), "bashowl", EVAL_FLAGS);
  i = parse_and_execute(copy("_owl_main"), "bashowl", EVAL_FLAGS);
  fflush(stdout);
  return i != 0;
}

static void stop(void) {
  if (job >= 0) close(job);
  if (worker > 0) kill(-worker, SIGTERM);
  job = -1; worker = 0;
}

static void start(const char *line) {
  int p[2], null;
  if (pipe(p)) return;
  fflush(stdout); fflush(rl_outstream);
  if ((worker = fork()) < 0) { close(p[0]); close(p[1]); worker = 0; return; }
  if (worker == 0) {
    setpgid(0, 0);
    signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGALRM, SIG_DFL);
    alarm(5);                                                   /* give up on anything slower than this */
    null = open("/dev/null", O_RDWR);
    dup2(null, 0); dup2(p[1], 1); dup2(null, 2);
    if (p[0] > 2) close(p[0]);
    if (p[1] > 2) close(p[1]);
    if (null > 2) close(null);
    run_engine(line);
    _exit(0);
  }
  setpgid(worker, worker);
  close(p[1]);
  job = p[0]; have = 0;
  fcntl(job, F_SETFD, FD_CLOEXEC); fcntl(job, F_SETFL, O_NONBLOCK);
}

/* Reads what the worker has sent. Returns 1 once the preview is complete. */
static int collect(void) {
  ssize_t n = 0; char *s, *e; int finished = 0;
  while (have < sizeof inbox - 1 && (n = read(job, inbox + have, sizeof inbox - 1 - have)) > 0) have += n;
  if (n < 0 && (errno == EAGAIN || errno == EINTR)) return 0;
  close(job); job = -1; worker = 0; inbox[have] = 0; nrows = stale = 0;
  for (s = inbox; *s; s = e) {
    e = s + strcspn(s, "\n"); if (*e) *e++ = 0;
    if (*s == '=') finished = 1;                                /* the engine always ends with this */
    else if (s[0] && s[1] == '\t' && nrows < ROWS) { tint[nrows] = s[0]; snprintf(row[nrows++], ROW_BYTES, "%s", s + 2); }
  }
  if (!finished) { nrows = 1; tint[0] = 'd'; strcpy(row[0], "no preview: it took too long, or something went wrong"); }
  return 1;
}

/* ---- Drawing ---- */

/* Prints text cut to the width of the window. File names can contain anything, so control characters
 * are replaced: a file name must never be able to send commands to the terminal. */
static void put(const char *s, int room) {
  mbstate_t st; wchar_t w; size_t n, left = strlen(s); int used = 0, width, total = 0;
  const char *p = s;
  memset(&st, 0, sizeof st);
  for (n = left; n; ) { size_t k = mbrtowc(&w, p, n, &st); if (k == 0 || k > n) { memset(&st, 0, sizeof st); k = 1; w = L'?'; } width = wcwidth(w); total += width < 0 ? 1 : width; p += k; n -= k; }
  memset(&st, 0, sizeof st);
  if (total > room) room -= 3;
  while (left) {
    size_t k = mbrtowc(&w, s, left, &st); int bad = 0;
    if (k == 0 || k > left) { memset(&st, 0, sizeof st); k = 1; bad = 1; }
    width = bad ? 1 : wcwidth(w);
    if (!bad && (width < 0 || iswcntrl(w))) { bad = 1; width = 1; }
    if (used + width > room) { fputs("...", rl_outstream); break; }
    if (bad) fputc('?', rl_outstream); else fwrite(s, 1, k, rl_outstream);
    used += width; s += k; left -= k;
  }
}

static const char *colour(char c) {
  if (stale) return "\033[90m";
  switch (c) { case 'r': return "\033[91m"; case 'g': return "\033[92m"; case 'y': return "\033[93m"; case 'd': return "\033[90m"; default: return ""; }
}

/* Draws the rows below the line being typed and puts the cursor back where it was. */
static void draw(void) {
  int lines = 24, cols = 80, below = _rl_vis_botlin - _rl_last_v_pos, n = nrows, i;
  FILE *o = rl_outstream;
  rl_get_screen_size(&lines, &cols);
  if (below < 0) below = 0;
  if (n > lines - _rl_vis_botlin - 2) n = lines - _rl_vis_botlin - 2;
  if (n < 0) n = 0;
  if (!n && !drawn) return;
  for (i = 0; i < below + n; i++) fputs("\033D", o);            /* make room, scrolling if we are at the bottom */
  if (below + n) fprintf(o, "\033[%dA", below + n);
  fputs("\0337", o);
  if (below) fprintf(o, "\033[%dB", below);
  for (i = 0; i < n; i++) { fputs("\033[B\r\033[K  ", o); fputs(colour(tint[i]), o); put(row[i], cols - 4); fputs("\033[m", o); }
  fputs(n ? "\033[J\0338" : "\033[B\r\033[J\0338", o);
  fflush(o);
  drawn = n;
}

static void wipe(void) { int keep = nrows; nrows = 0; draw(); nrows = keep; }

/* ---- The hooks ---- */

/* True at the ordinary prompt. False inside "read -e" and on the second line of an unfinished command. */
static int at_prompt(void) { return enabled && rl_attempted_completion_function && current_prompt_string == ps1_prompt; }

/* Compares the line with the last one we looked at, starts a new preview if it changed, and draws what we have. */
static void look(void) {
  if (!at_prompt()) return;
  if (rl_readline_state & SEARCHING) { stop(); free(last); last = NULL; nrows = 0; draw(); return; }
  if (!last || strcmp(last, rl_line_buffer)) {
    int waiting = 0; char *line;
    free(last); last = strdup(rl_line_buffer);
    stop();
    line = resolve(last);
    if (!worth_a_look(line)) nrows = 0;
    else {
      stale = 1;
      if (ioctl(fileno(rl_instream), FIONREAD, &waiting) == 0 && waiting > 0) { free(last); last = NULL; } /* more keys are coming */
      else start(line);
    }
    free(line);
  }
  draw();
}

static void on_redisplay(void) {
  int rows = _rl_vis_botlin, point = rl_point;
  rl_redisplay();
  if (drawn && _rl_vis_botlin > rows) {              /* a long line has wrapped onto our rows, which readline knows nothing about */
    rl_point = rl_end; rl_redisplay();
    fputs("\033[J", rl_outstream); drawn = 0;        /* clear everything after the end of the line */
    rl_point = point; rl_redisplay();
  }
  look();
}

static void on_finish(void) { rl_redisplay_function = rl_redisplay; rl_deprep_terminal(); }   /* the line is done */

static int on_wait(FILE *in) {
  int c, n, sig, fd = fileno(in); sigset_t hold, before; fd_set r;
  if (at_prompt() && rl_redisplay_function != on_redisplay) { rl_redisplay_function = on_redisplay; look(); }
  sigemptyset(&hold); sigaddset(&hold, SIGINT); sigaddset(&hold, SIGWINCH);
  while (at_prompt()) {
    FD_ZERO(&r); FD_SET(fd, &r); if (job >= 0) FD_SET(job, &r);
    sigprocmask(SIG_BLOCK, &hold, &before);                     /* so that no signal slips in between the next two steps */
    errno = EINTR;
    n = rl_pending_signal() ? -1 : pselect((job > fd ? job : fd) + 1, &r, NULL, NULL, NULL, &before);
    if (n < 0 && errno != EINTR) n = -2;
    sigprocmask(SIG_SETMASK, &before, NULL);
    if (n == -2) break;
    if (n < 0) {
      if ((sig = rl_pending_signal())) {
        wipe();
        if (sig == SIGINT) { stop(); nrows = 0; }
        if (sig == SIGWINCH) rl_redisplay_function = rl_redisplay;   /* or readline prints the whole line a second time */
        rl_check_signals();
        if (sig != SIGINT) rl_redisplay_function = on_redisplay;
        if (sig == SIGWINCH) draw();
      }
      if (rl_signal_event_hook) (*rl_signal_event_hook)();      /* for Ctrl-C this jumps straight to a new prompt */
      continue;
    }
    if (job >= 0 && FD_ISSET(job, &r) && collect()) draw();
    if (FD_ISSET(fd, &r)) break;
  }
  c = rl_getc(in);
  if (drawn && c >= 0 && c < 32 && c != 27 && c != 8) wipe();   /* Enter, Tab and friends print below the line */
  return c;
}

/* ---- The "bashowl" command ---- */

static void off(void) {
  if (!enabled) return;
  stop(); enabled = nrows = drawn = 0;
  rl_redisplay_function = rl_redisplay; rl_getc_function = rl_getc; rl_deprep_term_function = rl_deprep_terminal;
}

static int say(WORD_LIST *args) {
  const char *verb = args ? args->word->word : "status";
  if (!strcmp(verb, "on") && args->next && !read_engine(args->next->word->word)) {
    fprintf(stderr, "bashowl stays off: %s is missing or damaged\n", args->next->word->word); return 1;
  }
  if (!strcmp(verb, "on")) { rl_getc_function = on_wait; rl_deprep_term_function = on_finish; enabled = 1; return 0; }
  if (!strcmp(verb, "off")) { off(); return 0; }
  if (!strcmp(verb, "status")) { printf("bashowl is %s\n", enabled ? "on" : "off"); return 0; }
  if (!strcmp(verb, "expand") && args->next) return expand(args->next->word->word);   /* used by the engine */
  if (!strcmp(verb, "explain") && args->next) {
    char *line = resolve(args->next->word->word); pid_t kid; int st = 1; sigset_t child, before;
    sigemptyset(&child); sigaddset(&child, SIGCHLD);
    fflush(stdout);
    sigprocmask(SIG_BLOCK, &child, &before);              /* or bash's own handler may collect the copy before we do */
    if ((kid = fork()) == 0) {
      int null = open("/dev/null", O_RDWR); dup2(null, 0); dup2(null, 2);
      sigprocmask(SIG_SETMASK, &before, NULL);
      bind_variable("OWL_PLAIN", "1", 0); _exit(run_engine(line));
    }
    free(line);
    if (kid > 0) while (waitpid(kid, &st, 0) < 0 && errno == EINTR) ;
    sigprocmask(SIG_SETMASK, &before, NULL);
    if (st) puts("no preview: something went wrong");
    return st != 0;
  }
  fputs("usage: bashowl on | off | status | explain 'command'\n", stderr);
  return 2;
}

int bashowl_builtin_load(char *name) { (void)name; return 1; }
void bashowl_builtin_unload(char *name) { (void)name; off(); }

static char *const help[] = { "Shows what a command would do while you type it, before you press Enter.", "", "It only reads. It never runs the command you typed.", NULL };
struct builtin bashowl_struct = { "bashowl", say, 1, help, "bashowl on | off | status | explain 'command'", 0 };
END_OF_THIS_PART
}
file_engine() { cat <<'END_OF_THIS_PART'
# engine.bash - works out what a command line would do, without running it.
#
# This runs in a throwaway copy of your shell. The plugin has already split the line into OWL_TOK, and
# "bashowl expand WORD" fills the array reply with what bash would turn that word into.
# The rule that matters most: when unsure, say "no preview". A wrong preview is worse than none.

# Every command we can preview. The plugin looks at a line when it sees one of these names, and each has a function _owl_NAME.
BASHOWL_COMMANDS='rm mv cp chmod find sed tar git kill pkill killall dd tee'

BASHOWL_LIMIT=${BASHOWL_LIMIT:-5000}      # stop counting after this many files

# ---- 1. Reading words -----------------------------------------------------------------------------

# Expands one word into reply. Sets why and fails when that is not possible.
_owl_expand() {
  reply=(); bashowl expand "$1"
  case $? in
    0) return 0 ;; 2) why=quiet ;;                                    # a quote is still open: wait for more
    3) why="${1:0:30} is not set, so bash will stop (set -u is on)" ;;
    *) why="${1:0:30} is only known once it runs" ;;
  esac
  return 1
}

# Fills args and flags from the words of a command.
_owl_words() {
  local w r only=; args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for r in "${reply[@]}"; do
      if [[ $only ]]; then args+=("$r")
      elif [[ $r == -- ]]; then only=1
      elif [[ $r == -?* ]]; then flags+=("$r")
      else args+=("$r"); fi
    done
  done
}

# _owl_has x long : was the option -x, or --long, given?
_owl_has() {
  local f
  for f in "${flags[@]}"; do
    if [[ $f == --* ]]; then [[ -n $2 && ( $f == --$2 || $f == --$2=* ) ]] && return 0
    elif [[ -n $1 && $f == -*$1* ]]; then return 0; fi
  done
  return 1
}

# _owl_only letters long-options unsupported : gives up when there is an option we do not model.
_owl_only() {
  local f t
  for f in "${flags[@]}"; do
    if [[ $f == --* ]]; then [[ "|$2|" == *"|${f%%=*}|"* ]] || { why="${f%%=*} is not covered yet"; return 1; }
    else
      t=${f#-}; [[ $1 ]] && t=${t//[$1]/}; [[ -z $t ]] && continue
      if [[ $3 && $t == *[$3]* ]]; then why="$f is not covered yet"; else _owl_fails "$cmd stops with an error: it reads $f as an option"; fi
      return 1
    fi
  done
}

_owl_fails() { note+=("$1"); last=fail; }                              # the command would end with an error
_owl_missing() { # a name that is not there: is it a pattern that matched nothing?
  if [[ ! $1 ]]; then _owl_fails "an empty name does not exist"; elif [[ $1 == *[*?[]* ]]; then _owl_fails "nothing matches $1"; else _owl_fails "$1 does not exist"; fi
}
_owl_empty() { [[ -z $(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; }

# Lists everything under the given paths into found, stopping at the limit. With flat set, only the paths themselves.
_owl_under() {
  local a=() t s p; found=()
  for p in "$@"; do [[ $p == -* ]] && p=./$p; a+=("$p"); done
  (( ${#a[@]} )) || return 0
  while IFS=$'\t' read -r -d '' t s p; do
    [[ $p ]] || { more=1; continue; }                                 # find could not read everything
    (( ${#found[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    found+=("$p"); kind[$p]=$t; size[$p]=$s
  done < <(find "${a[@]}" ${flat:+-maxdepth 0} -printf '%y\t%s\t%p\0' 2>/dev/null || printf 'x\t0\t\0')
}

# The same names without repeats, into reply. a.log, ./a.log, src/../a.log and link-to-this-folder/a.log are one file.
# keys gets the full path of every name given, in the same order.
_owl_once() {
  local p q i=0 r=() d=(); local -A real=() seen=(); keys=(); reply=()
  for p in "$@"; do _owl_split "$p"; real[$q]=1; done
  d=("${!real[@]}"); (( ${#d[@]} )) && readarray -d '' -t r < <(realpath -mz -- "${d[@]}" 2>/dev/null)
  (( ${#r[@]} == ${#d[@]} )) || { why="these names could not be looked up"; return 1; }
  for p in "${d[@]}"; do real[$p]=${r[i++]%/}; done
  for p in "$@"; do _owl_split "$p"; q=${real[$q]}${p:+/$p}; keys+=("$q"); [[ ${seen[/$q]} ]] || reply+=("$1"); seen[/$q]=1; shift; done
}
_owl_split() { # path : its folder into q, its last part into p
  p=${1%"${1##*[!/]}"}; case ${p##*/} in '' | . | ..) q=$1 p=; return ;; esac
  if [[ $p == */* ]]; then q=${p%/*}/ p=${p##*/}; else q=./; fi
}

# ---- 2. What each command would do ------------------------------------------------------------------
# Results go into: del, over, make, chg, moved (paths) and warn, note (sentences).

_owl_rm() {
  _owl_words "$@" && _owl_only fiIrRdv '--force|--recursive|--interactive|--dir|--verbose|--one-file-system|--preserve-root|--no-preserve-root' || return
  local p l s here odd= lap= rec= sys=() todo=() ask= force= at=0 keys=(); local -A gone=() dirs=()
  _owl_has '[rR]' recursive && rec=1
  for p in "${flags[@]}"; do                                             # the last of -f, -i and -I decides
    case $p in
      --interactive | --interactive=always) ask=all force= ;; --interactive=once) ask=once force= ;; --interactive=never) ask=never ;;
      --interactive=*) why="$p is not covered yet"; return ;; --force) ask= force=1 ;; --*) ;;
      *) p=${p//[!fiI]/}; case ${p: -1} in f) ask= force=1 ;; i) ask=all force= ;; I) ask=once force= ;; esac ;;
    esac
  done
  for p in "${args[@]}"; do
    if [[ $p =~ ^/+$ ]]; then
      warn+=("this is your entire system")
      if [[ ! $rec ]]; then _owl_fails "$p is a folder, so rm skips it without -r"
      elif [[ "${flags[*]}" =~ .*(--no-preserve-root|--preserve-root) && ${BASH_REMATCH[1]} == --no* ]]; then todo+=("$p")
      else _owl_fails "rm refuses to delete $p itself"; fi
      continue
    fi
    case ${p%/} in . | .. | */. | */..) _owl_fails "rm refuses to delete $p"; continue ;; esac
    if [[ $p == */ && -L ${p%/} ]]; then _owl_fails "${p%/} is a link, so rm refuses it with a slash at the end"
    elif [[ -d $p && ! -L $p ]]; then
      if [[ $rec ]]; then
        [[ -n $HOME && $p -ef $HOME ]] && warn+=("this is your whole home folder")
        [[ $p =~ ^/+[^/]+/*$ ]] && sys+=("$p")
        todo+=("$p")
      elif _owl_has d dir; then if _owl_empties "$p"; then todo+=("$p"); else _owl_fails "$p is not empty, so rm refuses it"; fi
      else _owl_fails "$p is a folder, so rm skips it without -r"; fi
    elif [[ -e $p || -L $p ]]; then todo+=("$p")
    elif [[ ! $force ]]; then _owl_missing "$p"; fi
  done
  [[ $rec ]] || flat=1; _owl_under "${todo[@]}"; flat=
  if (( ${#todo[@]} > 1 )); then
    _owl_once "${todo[@]}" || return
    local -A all=(); (( ${#reply[@]} < ${#todo[@]} )) && lap=1; for p in "${keys[@]}"; do all[${p:-/}]=1; done; [[ ${all[/]} ]] && lap=1
    at=0; gone=() here=$(builtin pwd -P); for p in "${keys[@]}"; do      # deleted already, so rm reports an error
      l=${todo[at++]}; if [[ $odd ]]; then
        s=$here; while [[ $l == ../* ]]; do l=${l#../} s=${s%/*}; done; l=${l#./}; l=${l%"${l##*[!/]}"}; [[ $l == /* ]] || l=$s/$l
        [[ $l == "$p" ]] || { why="${todo[at-1]} goes through a link or .., and what comes before it may be gone by then"; return; }
      fi
      [[ -d ${todo[at-1]} || -L ${todo[at-1]} ]] && odd=1
      [[ ${gone[/]} && ! $force ]] && last=fail
      l=${p:-/}; while [[ $p ]]; do
        [[ ${gone[$p]} && ! $force ]] && last=fail; [[ $rec ]] || break
        p=${p%/*}; [[ $p && ${all[$p]} ]] && lap=1
      done; gone[$l]=1
    done
    [[ $lap ]] && { _owl_once "${found[@]}" || return; found=("${reply[@]}"); }
  fi
  del+=("${found[@]}")
  (( ${#sys[@]} )) && warn+=("includes top-level system folders: ${sys[*]:0:6}")
  p=                                                                     # questions come first: only three notes fit on screen
  if [[ $ask == once ]]; then [[ $rec || ${#args[@]} -gt 3 ]] && (( ${#args[@]} )) && p="it will ask once before deleting" asks=1
  elif [[ $ask == all ]] && (( ${#todo[@]} )); then p="it will ask before deleting"; fi
  [[ $p ]] && note=("${note[@]:0:n[6]}" "$p" "${note[@]:n[6]}")
  [[ $force || $ask == @(all|never) ]] || asks=${asks:-0}                   # then it still asks about read-only files
}
_owl_empties() { # folder : is it empty once the names in todo are gone? rm works through its names in order
  local q d same=()
  while (( at < ${#todo[@]} )); do
    q=${todo[at++]}; q=${q%"${q##*[!/]}"}; [[ $q == */* ]] || q=./$q
    d=${q%/*}; d=${d:-/}; dirs[$d]=1 gone[$d/${q##*/}]=1
  done
  for d in "${!dirs[@]}"; do [[ $d -ef $1 ]] && same+=("$d"); done
  (( ${#same[@]} )) || { _owl_empty "$1"; return; }
  while IFS= read -r -d '' q; do
    for d in "${same[@]}"; do [[ ${gone[$d/$q]} ]] && continue 2; done; return 1
  done < <(find "$1/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null || printf '/\0')
}

_owl_place() { # cp|mv : works out where each source lands
  local verb=$1 n=${#args[@]} s bare t f d p dest real dir skip rec= keep= into= src keys=(); local -A seen=() copied=()
  (( n < 2 )) && return
  dest=${args[n-1]}; src=("${args[@]:0:n-1}")
  _owl_has '[rRa]' recursive && rec=1; _owl_has '' archive && rec=1; _owl_has n no-clobber && keep=1; [[ -d $dest ]] && into=1
  if [[ ! $into && ( ${#src[@]} -gt 1 || $dest == */ ) ]]; then
    if [[ ${#src[@]} -eq 1 && -d ${src[0]} && ! -L ${src[0]} && ( $verb == mv || $rec ) ]]; then dest=${dest%/}; else _owl_fails "$dest is not a folder, so $verb will refuse"; return; fi
  fi
  if [[ ! $into && $dest == */* && ! -d ${dest%/*}/ ]]; then _owl_fails "there is no folder ${dest%/*}, so $verb will refuse"; return; fi
  for s in "${src[@]}"; do
    [[ -e $s || -L $s ]] || { _owl_missing "$s"; continue; }
    bare=${s%"${s##*[!/]}"}                                              # without slashes at the end
    [[ $bare == . || $bare == .. || $bare == */. || $bare == */.. ]] && { why="copying or moving $s is not covered yet"; return; }
    for f in "${moved[@]}"; do [[ $s == "${f%/}"/* || $f == "$bare"/* ]] && { why="$s overlaps with something that moves first"; return; }; done
    for f in "${copied[@]}"; do [[ $s == "${f%/}"/* ]] && { why="$s is inside $f, which changes first"; return; }; done
    t=$dest; if [[ $into ]]; then t=${dest%/}/${bare##*/}; fi
    dir=; [[ -d $s && ! -L $bare ]] && dir=1
    if [[ $verb == cp && ! $rec && -d $s ]] && { [[ $dir || $s == */ ]] || ! _owl_has d; }; then
      _owl_fails "$s is a folder, so cp skips it without -r"; continue
    fi
    if [[ ${seen[$t]} ]]; then                                           # an earlier name already landed here
      f=${seen[$t]}; _owl_once "$s" "$f" || return
      if (( ${#reply[@]} == 1 )); then
        [[ $verb == cp && ! $dir && $s != "$f" && ( $s == */* && -L ${s%/*} || $f == */* && -L ${f%/*} ) ]] && { why="$s is $f again, through a link"; return; }
        if [[ $verb == cp ]]; then note+=("$s comes up twice, so cp copies it once"); else _owl_fails "$s has moved already, so mv cannot find it"; fi
      elif [[ $keep && ( $verb == mv || ! $dir ) ]]; then _owl_leaves "$t exists by then"
      elif [[ $dir && -d $f && ! -L $f ]]; then why="two folders would both become $t"; return
      else _owl_fails "two sources share the name ${t##*/}, so $verb will refuse the second"; fi
      continue
    fi
    if [[ -e $t && $s -ef $t ]]; then
      if [[ $keep && ! ( $verb == cp && $dir && -L $t ) ]]; then
        [[ $verb == cp && $dir && $n -gt 2 ]] && { why="copying $s onto itself is not covered yet"; return; }
        _owl_leaves "$t exists"; continue
      fi
      _owl_same || { [[ $why ]] && return; _owl_fails "$s and $t are the same file"; continue; }
    fi
    if [[ $dir ]]; then
      real=$(realpath -m -- "$s"); p="a file"; [[ -L $t ]] && p="a link"
      if [[ "$(realpath -m -- "$t")/" == "$real"/* && ! -L $t ]]; then
        [[ $verb == cp ]] && { why="this copies a folder into itself"; return; }
        [[ $verb == mv ]] && { _owl_fails "$s cannot go inside itself, so mv will refuse"; continue; }
      fi
      if [[ $verb == cp ]]; then
        [[ -L $t || -e $t && ! -d $t ]] && { _owl_fails "$t is $p, so cp will refuse"; continue; }
        p=$s skip=; [[ $p == -* ]] && p=./$p; _owl_under "$p"
        for f in "${found[@]}"; do
          [[ $skip && $f == "$skip"/* ]] && continue
          d=${f#"$p"}; d=${d#"${d%%[!/]*}"}
          if [[ $d && ${kind[$f]} == d && ${copied[$real/$d]} ]]; then       # cp copies a folder it was given by name only once
            _owl_fails "$f was already copied to ${copied[$real/$d]}, so cp refuses to copy it again"; skip=$f; continue
          fi
          [[ -r $f || -L $f ]] || { why="you may not read $f"; return; }
          d=${t%/}/$d; d=${d%/}
          if [[ ${kind[$f]} == d ]]; then
            if [[ ! -e $d ]]; then make+=("$d"); kind[$d]=d; elif [[ ! -d $d ]]; then why="a file is in the way of a folder"; return; fi
          elif [[ -d $d && ! -L $d ]]; then why="a folder is in the way of a file"; return
          elif [[ -L $d ]]; then why="$d is a link"; return
          elif [[ -e $d ]]; then [[ $keep ]] || over+=("$d")
          else make+=("$d"); fi
        done
        copied[$real]=$t
      else
        [[ $keep && ( -e $t || -L $t ) ]] && { _owl_leaves "$t exists"; continue; }
        [[ -L $t || -e $t && ! -d $t ]] && { _owl_fails "$t is $p, so mv will refuse to replace it with a folder"; continue; }
        [[ -e $t ]] && ! _owl_empty "$t" && { _owl_fails "$t already exists and is not empty, so mv will refuse"; continue; }
        moved+=("$s" "$t")
      fi
    elif [[ $s == */ ]]; then why="$s is a link with a slash at the end"; return
    elif [[ $keep && ( -e $t || -L $t ) ]]; then _owl_leaves "$t exists"; continue
    elif [[ -d $t && ! -L $t ]]; then _owl_fails "$t is a folder, so $verb will refuse"; continue
    elif [[ -e $t || -L $t ]]; then
      if [[ $verb == mv ]]; then over+=("$t"); moved+=("$s" "$t")
      elif [[ -L $t && ( ! -e $t || -L $s ) ]]; then why="$t is a link"; return
      else p=$t; [[ -L $t ]] && { note+=("$t is a link, so the file it points to changes"); p=$(realpath -- "$t"); p=${p#"$PWD"/}; }; over+=("$p"); fi
    elif [[ $verb == mv ]]; then moved+=("$s" "$t")
    else make+=("$t"); fi
    [[ $verb == cp && ! -d $s && ! -r $s && ! -L $s ]] && { why="you may not read $s"; return; }
    seen[$t]=$s
  done
  _owl_has i interactive && note+=("it will ask before overwriting")
}
_owl_leaves() { note+=("$1, so -n leaves it alone"); [[ $last == fail ]] || last=maybe; }    # coreutils 9.2 to 9.4 call this an error
_owl_same() { # s and t lead to the same file: does mv or cp go on anyway? It can, when one of them is only a link to it
  _owl_once "$s" "$t" && (( ${#reply[@]} == 2 )) || return
  if [[ $verb == cp ]]; then [[ -L $s && -L $t ]] && { [[ $rec ]] || _owl_has d; }
  else [[ -L $t || -L $bare && ! -d $t && "$(realpath -- "$s")" != "$(realpath -- "$t")" ]]; fi
}
_owl_mv() { _owl_words "$@" && _owl_only fivn '--force|--interactive|--verbose|--no-clobber' 'btTuSZ' && _owl_place mv; }
_owl_cp() { _owl_words "$@" && _owl_only firRapvnd '--force|--interactive|--recursive|--archive|--verbose|--no-clobber|--preserve' 'bHlLPstTuSxZ' && _owl_place cp; }

_owl_closes() { # mode : would a folder with this mode be closed to its owner? Leaves r and x behind.
  local c w; r=1 x=1
  if [[ $1 =~ ^[0-7]+$ ]]; then (( 8#$1 & 8#400 )) || r=; (( 8#$1 & 8#100 )) || x=
  else
    local IFS=,
    for c in $1; do
      [[ $c =~ ^([ugoa]*)([-+=])([rwxXst]*)$ ]] || { why="$1 is not covered yet"; return 1; }
      c=${BASH_REMATCH[2]} w=${BASH_REMATCH[3]}; [[ ${BASH_REMATCH[1]} && ${BASH_REMATCH[1]} != *[ua]* ]] && continue
      [[ $c == = ]] && r= x=
      if [[ $c == - ]]; then [[ $w == *r* ]] && r=; [[ $w == *[xX]* ]] && x=; else [[ $w == *r* ]] && r=1; [[ $w == *[xX]* ]] && x=1; fi
    done
  fi
  [[ ! $r || ! $x ]]
}
_owl_chmod() {
  local w mode= rest=() p q r x d n shuts= shut=() way=() keys=() before=${#chg[@]}; local -A near=()
  for w in "$@"; do if [[ ! $mode && $w =~ ^([ugoa]*[-+=]|[0-7]+$) && ! $w =~ ^-[a-zA-Z]*[RcvfhHLP] && $w != --* ]]; then mode=$w; else rest+=("$w"); fi; done
  _owl_words "${rest[@]}" && _owl_only Rcvf '--recursive|--changes|--verbose|--silent|--quiet' hHLP || return
  [[ $mode ]] && (( ${#args[@]} )) || return
  if (( ${#args[@]} > 1 )); then _owl_closes "$mode"; [[ $x ]] || shuts=1; [[ $why ]] && shuts=maybe why=; fi
  for p in "${args[@]}"; do
    if (( EUID )) && [[ ! $root ]]; then
      d=$p; while [[ ! -e $p && $d == */* ]]; do d=${d%/*}; [[ -d ${d:-/} && ! -x ${d:-/} ]] && { why="you may not look inside ${d:-/}"; return; }; done
      q=${p%"${p##*[!/]}"}; [[ $q == /* ]] || q=./$q
      way=("$q"); [[ $shuts && -L $q ]] && way+=("$(realpath -- "$q" 2>/dev/null)")
      for d in "${way[@]}"; do
        w=$d; while [[ $shuts && $w == */* ]]; do                          # chmod works through its names in order
          w=${w%/*}; for (( n = ${near[${w:-/}]:-0}; n < ${#shut[@]}; n++ )); do [[ ${w:-/} -ef ${shut[n]} ]] && break; done; near[${w:-/}]=$n
          (( n < ${#shut[@]} )) || continue
          [[ $shuts == maybe || $d != "$q" ]] && { why="${shut[n]} changes first, and $p is inside it"; return; }
          _owl_fails "${shut[n]} is closed by then, so chmod cannot reach $p"; continue 3
        done
      done
    fi
    [[ -e $p ]] || { _owl_missing "$p"; continue; }
    [[ -d $p ]] && shut+=("$p")
    if [[ -L $p ]]; then _owl_has R recursive && { why="$p is a link"; return; }; p=$(realpath -- "$p"); p=${p#"$PWD"/}; fi
    if [[ -d $p && ! $root ]] && (( EUID )) && _owl_has R recursive && _owl_closes "$mode"; then
      chg+=("$p"); if [[ $r ]] && _owl_empty "$p"; then :; else _owl_fails "this closes $p to you too, so chmod cannot go inside"; fi
    elif [[ $why ]]; then return
    elif _owl_has R recursive; then _owl_under "$p"; for w in "${found[@]}"; do [[ ${kind[$w]} == l ]] || chg+=("$w"); done; else chg+=("$p"); fi
  done
  if (( ${#args[@]} > 1 )); then _owl_once "${chg[@]:before}" || return; chg=("${chg[@]:0:before}" "${reply[@]}"); fi
  what='permissions on'; [[ $mode =~ ^0?777$ && ${#chg[@]} -gt 0 ]] && warn+=("777 lets every user on this machine change them")
}

_owl_find() { # looks with the same words, but writes down a name wherever the real one would delete it
  local w x= run=() roots=() real=() list=() del_it= bad= prune= deep= empty_too= links= mix= only_files= started= late= able= t s p q full stay=; local -A gone=() near=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for w in "${reply[@]}"; do
      if [[ $x ]]; then                                                  # this word belongs to the one before it
        [[ $x == -type && $w == f && ! $del_it ]] && only_files=1
        [[ $x == -xtype ]] && if [[ $w == l ]]; then links=1; else bad='-xtype'; fi
        [[ $x == -printf ]] || run+=("$w"); x=; continue
      fi
      [[ $w == -?* || $w == [\(\),!] ]] && started=1; [[ $started ]] || roots+=("$w")
      [[ $del_it ]] && case $w in                                        # find reports an error when it looks at a file that is gone
        -delete | -empty | -*able | -type | -xtype | -*lname | -size | -perm | -user | -group | -[ug]id | -no* | -newer* | -[acm]newer | -[acm]time | -[acm]min | -used | -inum | -samefile | -fstype | -context) late=1 ;;
      esac
      case $w in
        -exec* | -ok* | -fprint* | -fls) why="$w runs or writes something for each match"; return ;;
        -delete) del_it=1; run+=('(' -depth -printf '%y\t%s\t%p\0' ')'); continue ;;
        -print | -print0 | -ls) [[ $w == -ls && $del_it ]] && bad='-ls'; run+=(-printf ''); continue ;;                               # their output would mix with ours
        -printf) x=$w; run+=(-printf ''); continue ;;
        -true | -false) [[ $del_it ]] && bad="$w after -delete" ;;         # find may then skip the deleting altogether
        -readable | -writable | -executable) able=$w ;;                  # for a link, these ask about the file it points to
        -quit | -links | -L | -H | -D | -follow | -files0-from) bad=$w ;; # these depend on what is already gone, or go through links
        -prune) prune=1 ;; -depth | -d) deep=1 ;; -empty) empty_too=1 ;;
        '!' | -not | -o | -or | ,) mix=1 ;;
        -name | -iname | -path | -ipath | -wholename | -iwholename | -regex | -iregex | -lname | -ilname | -type | -xtype | -size | -perm | -user | -group | -uid | -gid) x=$w ;;
        -newer* | -[acm]newer | -[acm]time | -[acm]min | -used | -inum | -samefile | -fstype | -context | -regextype | -maxdepth | -mindepth) x=$w ;;
      esac
      run+=("$w")
    done
  done
  [[ $del_it ]] || return
  [[ $x ]] && { _owl_fails "find needs one more word after $x"; return; }
  [[ $mix && $links ]] && bad='-xtype'; [[ $mix && $empty_too ]] && bad='-empty with "or" or "not"'
  [[ $able && ( $mix || ! $only_files ) ]] && bad="$able without -type f"
  [[ $bad ]] && { why="$bad together with -delete is not covered yet"; return; }
  [[ $prune && ! $deep ]] && { _owl_fails "find refuses -prune together with -delete"; return; }
  for p in "${roots[@]}"; do [[ -e $p || -L $p ]] || _owl_missing "$p"; done
  if (( ${#roots[@]} > 1 )); then
    readarray -d '' -t real < <(realpath -mz -- "${roots[@]}" 2>/dev/null)
    for p in "${!real[@]}"; do for q in "${!real[@]}"; do
      [[ $p != "$q" && "${real[p]%/}/" == "${real[q]%/}"/* ]] && { why="${roots[p]} is also part of ${roots[q]} here"; return; }
    done; done
  fi
  while IFS=$'\t' read -r -d '' t s p; do
    [[ $p ]] || { more=1 last=fail; continue; }
    (( ${#list[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    [[ $p == . || ${gone[$p]} ]] && continue
    [[ $p =~ (^|/)\.\.?/*$ || $p == */ && -L ${p%"${p##*[!/]}"} ]] && { last=fail; continue; }    # find cannot delete ./ or link/
    if [[ $t == d ]]; then                                               # a folder only goes once it is empty
      full=; while IFS= read -r -d '' q; do [[ ${gone[$q]} ]] || { full=1; break; }; done < <(find "$p" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
      [[ $full ]] && { stay=1; continue; }
    fi
    list+=("$p"); kind[$p]=$t; size[$p]=$s; gone[$p]=1
  done < <(find "${run[@]}" 2>/dev/null || printf 'x\t0\t\0')
  [[ $stay ]] && _owl_fails "folders that still hold other files stay"
  if [[ $empty_too && ! $only_files ]]; then
    for p in "${list[@]}"; do                                            # -empty also matches a folder that find has just emptied
      q=${p%/*}; [[ $p != */* || $q == . || ${gone[$q]} || ${near[$q]} ]] && continue; near[$q]=1
      full=; while IFS= read -r -d '' t; do [[ ${gone[$q/$t]} ]] || { full=1; break; }; done < <(find "$q/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null)
      [[ $full ]] || { why="$q would become empty on the way, and -empty may match it then"; return; }
    done
  fi
  del+=("${list[@]}"); [[ $late && $last != fail ]] && last=maybe
}

_owl_sed() {
  local w f in_place= script= want= suffix= opts=() files=() d l n b keys=() i=0; local -A seen=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for f in "${reply[@]}"; do
      if [[ $want ]]; then opts+=("$f"); want= script=1
      elif [[ $f == --in-place ]]; then in_place=1
      elif [[ $f == --in-place=* ]]; then in_place=1 suffix=${f#*=}
      elif [[ $f == -e || $f == --expression ]]; then opts+=(-e); want=1
      elif [[ $f == --expression=* ]]; then opts+=("$f"); script=1
      elif [[ $f =~ ^-([nErsuz]*)i(.*)$ ]]; then in_place=1 suffix=${BASH_REMATCH[2]}; [[ ${BASH_REMATCH[1]} ]] && opts+=("-${BASH_REMATCH[1]}")
      elif [[ $f =~ ^-[nErsuz]+$ || $f == --@(quiet|silent|regexp-extended|separate|unbuffered|null-data) ]]; then opts+=("$f")
      elif [[ $f == -?* ]]; then why="$f is not covered yet"; return
      elif [[ ! $script ]]; then opts+=(-e "$f"); script=1
      else files+=("$f"); fi
    done
  done
  [[ $in_place && $script ]] && (( ${#files[@]} )) || return
  [[ $suffix == *[*/]* ]] && { why="a backup name with * or / is not covered yet"; return; }
  sed --sandbox "${opts[@]}" </dev/null &>/dev/null || { why="sed would report an error, or the script touches other files"; return; }
  what='the text of'; _owl_once "${files[@]:0:60}" || return
  for f in "${files[@]:0:60}"; do
    b=${keys[i++]}
    [[ ${seen[$b]} || $suffix && ${seen[$b$suffix]} ]] && { why="$f comes up twice here"; return; }
    seen[$b]=1; [[ $suffix ]] && seen[$b$suffix]=1
    [[ -e $f ]] || { _owl_missing "$f"; continue; }
    [[ -f $f ]] || { _owl_fails "$f is not a regular file, so sed stops there"; break; }
    [[ -r $f ]] || { why="you may not read $f"; return; }
    if [[ $suffix ]]; then b=$f$suffix; if [[ -d $b ]]; then why="$b is a folder"; return; elif [[ -e $b ]]; then over+=("$b"); else make+=("$b"); fi; fi
    [[ -L $f ]] && { note+=("$f is a link; sed -i replaces it with a real file"); over+=("$f"); continue; }
    (( $(stat -c %s -- "$f") > 2000000 )) && { why="$f is too big to preview"; return; }
    readarray -t d < <(diff --text --old-line-format='<%L' --new-line-format='>%L' --unchanged-line-format= -- "$f" <(sed --sandbox "${opts[@]}" -- "$f" 2>/dev/null))
    n=0
    for l in "${d[@]}"; do
      if [[ $l == '<'* ]]; then (( n++ )); [[ $sample || ${#old[@]} -gt 0 ]] || old=("${l#<}")
      elif [[ $l == '>'* ]]; then [[ $sample || ${#new[@]} -gt 0 ]] || new=("${l#>}"); fi
    done
    (( n )) || n=${#d[@]}; (( n )) || continue
    sample=1; chg+=("$f"); lines=$(( lines + n ))
  done
  (( ${#files[@]} > 60 )) && more=1
}

_owl_tar() {
  local all=() w f= dir=. x= i=0 bundle c e
  for w in "$@"; do _owl_expand "$w" || return; all+=("${reply[@]}"); done
  while (( i < ${#all[@]} )); do
    w=${all[i]}; (( i++ ))
    case $w in
      --extract | --get) x=1 ;; --file=*) f=${w#*=} ;; --directory=*) dir=${w#*=} ;;
      --file) f=${all[i]}; (( i++ )) ;; --directory) dir=${all[i]}; (( i++ )) ;;
      --verbose | --gzip | --bzip2 | --xz | --auto-compress | --zstd) ;;
      --*) why="${w%%=*} is not covered yet"; return ;;
      *)
        if [[ $w == -?* ]]; then bundle=${w#-}; elif (( i == 1 )); then bundle=$w; else why="unpacking only some files is not covered yet"; return; fi
        while [[ $bundle ]]; do
          c=${bundle:0:1}; bundle=${bundle:1}
          case $c in
            x) x=1 ;; v | z | j | J | a | p) ;;
            f | C) if [[ $w == -* && $bundle ]]; then e=$bundle; bundle=; else e=${all[i]}; (( i++ )); fi; if [[ $c == f ]]; then f=$e; else dir=$e; fi ;;
            c | t | r | u | d | A) return ;;                    # making or listing an archive, not unpacking one
            *) why="-$c is not covered yet"; return ;;
          esac
        done ;;
    esac
  done
  [[ $x && $f ]] || return
  [[ -f $f ]] || { _owl_missing "$f"; return; }
  [[ -d $dir ]] || { _owl_fails "there is no folder $dir, so tar will stop"; return; }
  if [[ $dir == . ]]; then c=; else c=${dir%/}/; fi
  while IFS= read -r e; do
    (( ${#make[@]} + ${#over[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    [[ $e == ./ || $e == . ]] && continue; e=${e#./}
    [[ $e == /* || $e == *'../'* ]] && { why="the archive has unusual paths in it"; return; }
    w=$c${e%/}
    if [[ $e == */ ]]; then
      if [[ ! -e $w ]]; then make+=("$w"); kind[$w]=d; elif [[ ! -d $w ]]; then why="a file is in the way of a folder"; return; fi
    elif [[ -d $w && ! -L $w ]]; then why="a folder is in the way of a file"; return
    elif [[ -e $w || -L $w ]]; then over+=("$w"); else make+=("$w"); fi
  done < <(tar -tf "$f" --force-local --quoting-style=literal 2>/dev/null)
}

_owl_git() {
  local g=(git -c core.fsmonitor=false -c core.pager=cat -c core.quotepath=false) sub=$1 a b p k=(); shift
  [[ $sub == @(clean|reset|checkout|restore|branch) ]] || return
  _owl_words "$@" || return; local -x GIT_OPTIONAL_LOCKS=0 LC_ALL=C      # C: git's messages are translated otherwise
  type -P git >/dev/null || { _owl_fails "git is not installed here"; return; }
  "${g[@]}" rev-parse --git-dir &>/dev/null || { _owl_fails "this is not a git repository"; return; }
  case $sub in
    clean)
      _owl_only fdxXqn '--force|--quiet|--dry-run' 'ei' || return
      _owl_has n dry-run && return
      _owl_has f force || { _owl_fails "git clean does nothing without -f"; return; }
      for a in "${flags[@]}"; do a=${a//[fq]/}; [[ $a == -[dxX]* ]] && k+=("$a"); done
      while IFS= read -r p; do [[ $p == 'Would remove '* ]] || continue; p=${p#Would remove }; _owl_under "${p%/}"; del+=("${found[@]}"); done < <("${g[@]}" clean -n "${k[@]}" -- "${args[@]}" 2>/dev/null) ;;
    reset)
      _owl_has '' hard || return; _owl_only q '--hard|--quiet' || return
      (( ${#args[@]} > 1 )) && return
      b=${args[0]:-HEAD}; "${g[@]}" rev-parse -q --verify "$b^{commit}" &>/dev/null || { _owl_fails "$b is not a commit here"; return; }
      while IFS=$'\t' read -r _ _ p; do chg+=("$p"); done < <("${g[@]}" diff --no-renames --no-ext-diff --no-textconv --numstat "$b" 2>/dev/null)
      what='throws away changes in'; a=$("${g[@]}" rev-list --count "$b..HEAD" 2>/dev/null)
      (( a )) && warn+=("drops $a commit$( (( a > 1 )) && echo s) from this branch") ;;
    checkout | restore)
      if [[ $sub == checkout ]]; then [[ " $* " == ' -- '* || " $* " == ' . '* ]] || return; _owl_only '' '' || return
      else _owl_only W '--worktree' 'Ssp' || return; fi
      (( ${#args[@]} )) || return
      while IFS=$'\t' read -r _ _ p; do chg+=("$p"); done < <("${g[@]}" diff --relative --no-renames --no-ext-diff --no-textconv --numstat -- "${args[@]}" 2>/dev/null); what='throws away changes in' ;;
    branch)
      _owl_has D '' || return
      for b in "${args[@]}"; do
        a=$("${g[@]}" rev-list --count "$b" --not --exclude="refs/heads/$b" --all 2>/dev/null) || { _owl_fails "there is no branch $b"; continue; }
        if (( a )); then warn+=("$b has $a commit$( (( a > 1 )) && echo s) that exist nowhere else"); else note+=("$b is fully merged, nothing is lost"); fi
      done ;;
  esac
}

_owl_kill() {
  local w sig=TERM verb p i t=() want=
  for w in "$@"; do
    _owl_expand "$w" || return
    for p in "${reply[@]}"; do
      if [[ $want ]]; then sig=$p; want=
      elif [[ $p == -[sn] ]]; then want=1
      elif [[ $p == -[lL]* ]]; then return
      elif [[ $p == -?* && ${#t[@]} -eq 0 && $sig == TERM ]]; then sig=${p#-}
      elif [[ $p =~ ^[0-9]+$ ]]; then t+=("$p")
      else why="$p is not covered yet"; return; fi
    done
  done
  sig=${sig#SIG}; type -P ps >/dev/null || { why="this needs ps, from the procps package"; return; }
  case $sig in TERM | 15 | KILL | 9 | INT | 2 | QUIT | 3) verb=stops ;; 0) return ;; STOP | 19 | TSTP | 20) verb=pauses ;; CONT | 18) verb=resumes ;; *) verb="sends signal $sig to" ;; esac
  for p in "${t[@]}"; do
    i=($(ps -o etime=,rss=,comm= -p "$p" 2>/dev/null)); (( ${#i[@]} )) || { _owl_fails "there is no process $p"; continue; }
    warn+=("$verb ${i[*]:2} (running ${i[0]}, $(( (i[1] + 512) / 1024 )) MB)")
    builtin kill -0 "$p" 2>/dev/null || [[ $root ]] || note+=("it belongs to another user, so this needs sudo")
  done
}
_owl_pkill() {
  _owl_words "$@" || return; (( ${#args[@]} == 1 )) || return
  local o=() l f; type -P pgrep >/dev/null || { why="this needs pgrep, from the procps package"; return; }
  for f in "${flags[@]}"; do case $f in -f) o+=(-f) ;; -x) o+=(-x) ;; -9 | -KILL | -TERM | -15) ;; *) why="$f is not covered yet"; return ;; esac; done
  [[ $cmd == killall ]] && o=(-x)
  readarray -t l < <(pgrep -l "${o[@]}" -- "${args[0]}" 2>/dev/null); l=("${l[@]#* }")
  if (( ${#l[@]} )); then warn+=("stops ${#l[@]} process$( (( ${#l[@]} > 1 )) && echo es): ${l[*]:0:6}"); else _owl_fails "no process matches ${args[0]}"; fi
}
_owl_killall() { _owl_pkill "$@"; }

_owl_dd() {
  local w i to= from= part=
  for w in "$@"; do _owl_expand "$w" || return
    for w in "${reply[@]}"; do case $w in
      of=*) to=${w#of=} ;; if=*) from=${w#if=} ;; seek=* | oseek=* | oflag=* | conv=*notrunc* | conv=*nocreat* | conv=*excl*) part=1 ;;
    esac; done
  done
  [[ $to ]] || return 0
  [[ $from && ! -e $from ]] && { _owl_missing "$from"; return; }
  [[ $from && ! -r $from && ! $root ]] && { _owl_fails "you may not read $from, so dd will stop"; return; }
  if [[ -b $to ]]; then i=($(lsblk -dno SIZE,MODEL -- "$to" 2>/dev/null)); warn+=("writes over the disk $to (${i[*]:-size unknown})")
  elif [[ -c $to || -p $to ]]; then return 0
  elif [[ -d $to ]]; then _owl_fails "$to is a folder, so dd will stop"
  elif [[ $part ]]; then why="writing into part of a file is not covered yet"
  elif [[ -e $to && $from -ef $to ]]; then why="dd would read and write the same file"
  elif [[ -e $to ]]; then over+=("$to")
  elif [[ $to != */* || -d ${to%/*}/ ]]; then make+=("$to")
  else _owl_fails "there is no folder ${to%/*}, so dd will stop"; fi
}

_owl_tee() { # something | tee [-a] file...
  _owl_words "$@" && _owl_only aip '--append|--ignore-interrupts' || return
  local f t l=() keys=()
  for f in "${args[@]}"; do
    [[ $f == */ && ! -d $f ]] && { _owl_fails "there is no folder ${f%/}, so tee skips it"; continue; }
    [[ -L $f ]] && { [[ -e $f ]] || { why="$f is a broken link"; return; }; f=$(realpath -- "$f"); f=${f#"$PWD"/}; }; l+=("$f")
  done
  [[ $why ]] && return; _owl_once "${l[@]}" || return
  for t in "${reply[@]}"; do
    if [[ -c $t || -p $t || -b $t ]]; then continue                     # /dev/null and friends: nothing to lose
    elif [[ -d $t ]]; then _owl_fails "$t is a folder, so tee skips it"
    elif [[ -e $t ]]; then if _owl_has a append; then chg+=("$t"); what='the end of'; else over+=("$t"); fi
    elif [[ $t != */* || -d ${t%/*}/ ]]; then make+=("$t")
    else _owl_fails "there is no folder ${t%/*}, so tee skips it"; fi
  done
}

# An ordinary user may not change everything. When a command would hit such a file, say so: how far it gets is hard to tell.
# Gets the command and how long each list was before it, so that it only looks at what this command added.
_owl_allowed() {
  local cmd=$1 p d i in=("${del[@]:$2}" "${make[@]:$4}" "${moved[@]:$6}") self=() ro=(); local -A seen=()
  case $cmd in
    mv | tar | sed | git) in+=("${over[@]:$3}" "${chg[@]:$5}") ;;        # these replace a file, so the folder decides
    chmod) for p in "${chg[@]:$5}"; do [[ -O $p ]] || { why="$p belongs to someone else"; return; }; done ;;
    *) self=("${over[@]:$3}" "${chg[@]:$5}") ;;                             # these write into the file itself
  esac
  for p in "${self[@]}"; do
    [[ -w $p ]] && continue
    if [[ $cmd == cp ]] && _owl_has f force; then in+=("$p"); else why="you may not change $p"; return; fi
  done
  for p in "${in[@]}"; do
    p=${p%/}; d=.; [[ $p == */* ]] && d=${p%/*} && d=${d:-/}
    if [[ ! ${seen[$d]} ]]; then
      seen[$d]=1; [[ -d $d && ! ( -w $d && -x $d ) ]] && { [[ $d == . ]] && d="this folder"; why="you may not change what is in $d"; return; }
    fi
    [[ -k $d && ( -e $p || -L $p ) && ! -O $p && ! -O $d ]] && { why="$p belongs to someone else"; return; }
  done
  if [[ $cmd == mv ]]; then
    for (( i = $6; i < ${#moved[@]}; i += 2 )); do                       # a folder that changes place must itself be writable
      p=${moved[i]%/} d=${moved[i+1]%/}; [[ $p == */* ]] || p=./$p; [[ $d == */* ]] || d=./$d
      [[ -d $p && ! -L $p && ! -w $p && ! ${p%/*}/ -ef ${d%/*}/ ]] && { why="you may not move ${p#./}, because it is read-only"; return; }
    done
  fi
  if [[ $cmd == mv ]] && ! _owl_has f force; then for p in "${over[@]:$3}"; do [[ -w $p ]] || { note+=("$p is read-only, so mv will ask first"); break; }; done; fi
  if [[ $cmd == rm ]]; then
    for p in "${del[@]:$2}"; do
      [[ ${kind[$p]} == l ]] && continue
      [[ ${kind[$p]} == d && ! -r $p ]] && { why="you may not look inside ${p#./}"; return; }
      [[ -w $p ]] || ro+=("${p#./}")
    done
    [[ $asks ]] && (( ${#ro[@]} || more )) || return 0
    if [[ $stdin ]]; then                                                # rm asks only when its input is a terminal
      _owl_expand "$stdin" || return; [[ ${reply[0]} == /dev/@(tty*|pts/*|stdin|console) ]] || return 0
    fi
    i=$(( ${#ro[@]} - 1 )); d="${ro[0]} is read-only, so rm will ask about it"
    if (( i < 0 )); then d="rm will also ask about read-only files, if there are any among the rest"
    elif (( more )); then d="${ro[0]} and maybe others are read-only, so rm will ask about each"
    elif (( i )); then d="${ro[0]} and $i more are read-only, so rm will ask about each"; fi
    note=("${note[@]:0:$8+asks}" "$d" "${note[@]:$8+asks}")
  fi
}

# ---- 3. Walking the line --------------------------------------------------------------------------------

_owl_count() { count=$(( ${#del[@]} + ${#over[@]} + ${#make[@]} + ${#chg[@]} + ${#moved[@]} + ${#warn[@]} )); }

_owl_command() { # separator words... : one command from the line
  local sep=$1 cmd= neg= dead= before count n words=() trunc=() add=() w i known=${BASHOWL_COMMANDS// /|} asks= stdin=; shift
  (( $# )) || return
  _owl_count; before=$count; n=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]})
  [[ $prev == @('|'|'|&') ]] && stdin=/dev/null                           # where its input comes from, if not from the terminal
  while (( $# )); do
    case $1 in
      '>' | '>|' | [0-9]'>' | [0-9]'>|') trunc+=("$1" "$2"); shift ;;
      '&>') if [[ $2 == '>' ]]; then add+=("$3"); shift; else trunc+=("$1" "$2"); fi; shift ;;
      '>&') [[ $2 == [0-9-]* ]] || trunc+=("$1" "$2"); shift ;;
      '>>' | [0-9]'>>') add+=("$2"); shift ;;
      '<' | '0<') stdin=$2; shift ;;
      '<<<') stdin=/dev/null; shift ;;
      [1-9]'<') shift ;;
      [0-9]'<&'*) why="$1 is not covered yet"; return ;;
      '<<' | '<<-' | '<>') why=quiet; return ;;
      [0-9]'>&'[0-9-]*) ;;
      '(' | ')') why="brackets are not covered yet"; return ;;
      *) words+=("$1") ;;
    esac
    shift
  done
  set -- "${words[@]}"
  while (( $# )); do
    if [[ $1 == @(sudo|doas|env) ]]; then
      [[ $2 == -* ]] && { why="$1 $2 is not covered yet"; return; }
      [[ $1 != env ]] && root=1 sudo=1; shift
    elif [[ $1 == @(command|builtin|nohup|time|!) ]]; then [[ $1 == '!' ]] && neg=1; [[ $1 == nohup ]] && stdin=/dev/null; shift
    elif [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then
      (( $# == 1 )) && [[ $sep != '|' ]] && frozen="an earlier part of this line sets a variable first"; shift
    else break; fi
  done
  if [[ $1 == @(for|while|until|if|then|else|elif|fi|do|done|case|esac|select|function|'{'|'}'|'[[') ]]; then why="loops and conditions are not covered yet"; return; fi
  if (( $# )); then _owl_expand "$1" || return; cmd=${reply[0]##*/}; shift; fi
  if [[ $frozen ]] && [[ "|$known|" == *"|${cmd:-?}|"* || ${#trunc[@]} -gt 0 || ${#add[@]} -gt 0 ]]; then why=$frozen; return; fi
  [[ "${words[*]}" =~ \$\{[^}]*=|\$(\(\(|\[).*(=|\+\+|--) || $cmd == printf && "$*" == *-v* ]] && frozen="an earlier part of this line sets a variable first"
  last=unknown
  if [[ $cmd ]] && { [[ $mine == *" $cmd "* ]] || declare -F -- "$cmd" >/dev/null; }; then
    [[ "|$known|" == *"|$cmd|"* ]] && { why="$cmd is a function of your own here"; return; }
    frozen="an earlier part of this line runs a function first"
  else
    case $cmd in
      cd)
        _owl_words "$@" || return; reply=("${flags[@]}" "${args[@]}")
        (( ${#reply[@]} )) || reply=("$HOME")                              # also for cd $x, when x is empty
        if [[ $sep == @('|'|'&'|'|&') ]]; then :
        elif builtin cd -- "${reply[0]}" &>/dev/null; then last=ok
        elif [[ -d ${reply[0]} ]]; then _owl_fails "you may not open ${reply[0]}"
        else _owl_fails "there is no folder ${reply[0]}"; fi ;;
      true | : | echo | printf) last=ok ;;
      false) last=fail ;;
      git) (( $# )) && _owl_git "$@" ;;
      export | declare | typeset | local | readonly | read | mapfile | readarray | unset | eval | source | . | set | shopt | pushd | popd | let | trap | exec | alias | unalias | getopts | umask)
        frozen="an earlier part of this line changes the shell first" ;;
      *) if [[ "|$known|" == *"|${cmd:-?}|"* ]]; then last=ok; (( $# )) && _owl_$cmd "$@"; fi ;;
    esac
  fi
  [[ ! $why && ! $root ]] && (( EUID )) && _owl_allowed "$cmd" "${n[@]}"
  [[ $why ]] && return
  [[ $neg ]] && case $last in ok) last=fail ;; fail) last=ok ;; esac
  for (( i = 0; i < ${#trunc[@]}; i += 2 )); do _owl_redirect "${trunc[i]}" "${trunc[i+1]}"; [[ $why || $dead ]] && return; done
  for w in "${add[@]}"; do _owl_redirect '>>' "$w"; [[ $why || $dead ]] && return; done
  _owl_count; (( count > before )) && (( steps++ ))
}

_owl_redirect() { # operator word
  local op=$1 w=$2 d
  [[ $w ]] || return; _owl_expand "$w" || return
  (( ${#reply[@]} == 1 )) || { why="$w is not a single file name"; return; }
  w=${reply[0]}
  if [[ -d $w ]]; then _owl_dead "$w is a folder"; return; fi
  [[ -c $w || -b $w || -p $w || $w == /dev/* ]] && return
  if [[ $w == */* && ! -d ${w%/*}/ ]]; then _owl_dead "there is no folder ${w%/*}"; return; fi
  if [[ -L $w ]]; then [[ -e $w ]] || { why="$w is a broken link"; return; }; w=$(realpath -- "$w"); w=${w#"$PWD"/}; fi
  d=.; [[ $w == */* ]] && d=${w%/*} && d=${d:-/}
  if [[ -e $w && ! -w $w || ! -e $w && ! ( -w $d && -x $d ) ]]; then     # bash opens the file, before sudo even starts
    _owl_dead "you may not write to $w${root:+, and sudo does not cover the $op part}"; return
  fi
  if [[ ! -e $w ]]; then make+=("$w")
  elif [[ $op == '>>' ]]; then chg+=("$w"); what='the end of'
  elif [[ -o noclobber && $op != *'|' ]]; then _owl_dead "noclobber is on and $w exists"
  else over+=("$w"); note+=("> empties the file first"); fi
}
_owl_dead() { # reason : bash cannot open the file, so the whole command never starts
  del=("${del[@]:0:n[0]}") over=("${over[@]:0:n[1]}") make=("${make[@]:0:n[2]}") chg=("${chg[@]:0:n[3]}") moved=("${moved[@]:0:n[4]}") warn=("${warn[@]:0:n[5]}") note=("${note[@]:0:n[6]}")
  _owl_fails "$1, so ${cmd:-this} will not run"; dead=1
}

_owl_main() {
  local seg=() args=() flags=() reply=() found=() del=() over=() make=() chg=() moved=() warn=() note=() empty=() old=() new=()
  local -A kind=() size=()
  local w IFS=$' \t\n' mine=                                         # words are still split with your own IFS
  for w in find stat diff sed tar git lsblk realpath ps pgrep command_not_found_handle; do
    declare -F "$w" >/dev/null && { mine+=" $w "; unset -f "$w"; }    # look things up with the real tools
  done
  local why= what= sudo= flat= more=0 lines=0 sample= i n=${#OWL_TOK[@]} steps=0 frozen= root= human= last=ok last_before=ok prev= count i0
  for (( i = 0; i <= n; i++ )); do
    w=${OWL_TOK[i]-;}; [[ $w == '#'* ]] && { i=$n; w=';'; }            # a comment ends the line
    case $w in
      ';' | '&&' | '||' | '|' | '|&' | '&' | ';;' | $'\n')
        if [[ $prev == '&&' && $last == fail ]]; then (( ${#seg[@]} )) && note+=("so the part after && will not run")
        elif [[ $prev == '||' && $last == ok ]]; then :
        elif [[ $prev == @('&&'|'||') && $last == maybe ]]; then why="the part before $prev may end with an error"
        else
          _owl_count; i0=$count; _owl_command "$w" "${seg[@]}"; _owl_count
          [[ $prev == '||' && $last_before == unknown && $count -gt $i0 ]] && note+=("only if the part before || fails")
        fi
        [[ $prev$w == '|&' ]] && (( ! ${#seg[@]} )) && w='|'                 # |& arrives in two pieces
        last_before=$last prev=$w seg=() root=; [[ $why ]] && break ;;
      *) seg+=("$w") ;;
    esac
  done
  _owl_count; (( more && count + ${#note[@]} == 0 )) && [[ ! $why ]] && why="some of these files could not be read"
  (( steps > 1 )) && note+=("each part is judged on your files as they are now")
  (( more )) && [[ $sudo ]] && note+=("this runs with sudo, so there may be more than I can see")
  if (( ${#empty[@]} )) && (( ${#del[@]} + ${#over[@]} + ${#chg[@]} + ${#moved[@]} + ${#warn[@]} )); then warn=("${empty[0]} is empty here" "${warn[@]}"); fi
  _owl_print
  [[ $OWL_PLAIN ]] || printf '=\n'                                     # tells the plugin that nothing broke on the way
  return 0
}

# ---- 4. The report: one row per line, "colour<tab>text" ------------------------------------------------------

_owl_say() { local t=${2//[$'\n\t']/?}; if [[ $OWL_PLAIN ]]; then printf '%s\n' "$t"; else printf '%s\t%s\n' "$1" "$t"; fi; }
_owl_human() { # bytes -> human
  local b=$1 u=0 d=0 U=(B KB MB GB TB)
  while (( b >= 1000 && u < 4 )); do d=$(( b % 1000 / 100 )); b=$(( b / 1000 )); (( u++ )); done
  if (( u )); then human="$b.$d ${U[u]}"; else human="$b B"; fi
}
_owl_line() { # colour verb path...
  local c=$1 verb=$2 p files=0 dirs=0 bytes=0 ask=() s; shift 2; (( $# )) || return
  for p in "$@"; do
    case ${kind[$p]} in
      d) (( dirs++ )) ;;
      '') if [[ -d $p && ! -L $p ]]; then (( dirs++ )); else (( files++ )); [[ -f $p ]] && ask+=("$p"); fi ;;
      *) (( files++ )); (( bytes += ${size[$p]:-0} )) ;;
    esac
  done
  if (( ${#ask[@]} )); then while read -r s; do (( bytes += s )); done < <(stat -c %s -- "${ask[@]}" 2>/dev/null); fi
  s=$verb; (( more )) && s+=" at least"
  (( files )) && { s+=" $files file"; (( files > 1 )) && s+=s; }
  (( files && dirs )) && s+=" and"
  (( dirs )) && { s+=" $dirs folder"; (( dirs > 1 )) && s+=s; }
  [[ $verb != creates ]] && (( bytes )) && { _owl_human $bytes; s+=" ($human)"; }
  s+=":"
  for p in "${@:1:5}"; do p=${p#./}; [[ -n $HOME && $HOME != / && $p == "$HOME"/* ]] && p="~/${p#"$HOME"/}"; s+=" $p "; done
  (( $# > 5 )) && s+=" and $(( $# - 5 )) more"
  _owl_say "$c" "${s% }"
}
_owl_print() {
  local w i s
  if [[ $BASHOWL_RAW ]]; then                                   # for the tests
    [[ $why ]] && { printf 'why\t%s\n' "$why"; return; }
    for w in "${del[@]}"; do printf 'del\t%s\n' "$w"; done; for w in "${over[@]}"; do printf 'over\t%s\n' "$w"; done
    for w in "${make[@]}"; do printf 'make\t%s\n' "$w"; done; for w in "${chg[@]}"; do printf 'chg\t%s\n' "$w"; done
    for (( i = 0; i < ${#moved[@]}; i += 2 )); do printf 'move\t%s\t%s\n' "${moved[i]}" "${moved[i+1]}"; done
    for w in "${note[@]}"; do printf 'note\t%s\n' "$w"; done; for w in "${warn[@]}"; do printf 'warn\t%s\n' "$w"; done; return
  fi
  [[ $why == quiet ]] && return
  [[ $why ]] && { (( ${#empty[@]} )) && _owl_say r "${empty[0]} is empty here"; _owl_say d "no preview: $why"; return; }
  for w in "${warn[@]}"; do _owl_say r "$w"; done
  _owl_line r deletes "${del[@]}"
  if (( ${#moved[@]} == 2 )); then _owl_say p "moves ${moved[0]} to ${moved[1]}"
  elif (( ${#moved[@]} )); then _owl_say p "moves $(( ${#moved[@]} / 2 )) items to ${moved[1]%/*}/"; fi
  _owl_line r overwrites "${over[@]}"
  _owl_line g creates "${make[@]}"
  if (( lines )); then
    s="changes $lines line"; (( lines > 1 )) && s+=s; s+=" in ${#chg[@]} file"; (( ${#chg[@]} > 1 )) && s+=s
    _owl_say y "$s: ${chg[*]:0:5}"
    (( ${#old[@]} )) && _owl_say r "  - ${old[0]}"; (( ${#new[@]} )) && _owl_say g "  + ${new[0]}"
  elif [[ $what == throws* ]]; then _owl_line r "$what" "${chg[@]}"
  else _owl_line y "changes $what" "${chg[@]}"; fi
  for w in "${note[@]:0:3}"; do _owl_say d "$w"; done
}
END_OF_THIS_PART
}
file_loader() { cat <<'END_OF_THIS_PART'
# bashowl.bash - shows what a command will do while you type it, before you press Enter.
# To switch it on, add this line to the end of ~/.bashrc and open a new terminal:
#     [ -r /usr/share/bashowl/bashowl.bash ] && . /usr/share/bashowl/bashowl.bash
# To switch it off in one shell: bashowl off

if [[ $- == *i* && -n $BASH_VERSION && ${BASH_VERSINFO[0]} -ge 5 && ${TERM:-dumb} != dumb ]]; then
  _owl_home=${BASH_SOURCE[0]%/*} _owl_loaded=
  if [[ ! -e /dev/fd/0 ]]; then
    echo "bashowl stays off: this system has no /dev/fd" >&2
  else
    for _owl_so in "$_owl_home/bashowl.so" /usr/lib/bashowl/bashowl.so; do
      if [[ ! $_owl_loaded && -r $_owl_so ]] && enable -f "$_owl_so" bashowl 2>/dev/null; then
        _owl_loaded=1; bashowl on "$_owl_home/engine.bash"     # it is only read here, and runs in copies of this shell
      fi
    done
    [[ $_owl_loaded ]] || echo "bashowl stays off: this version of bash cannot load it" >&2
  fi
  unset _owl_home _owl_so _owl_loaded
fi
END_OF_THIS_PART
}
file_ready_made() { base64 -d <<'END_OF_THIS_PART' | gzip -dc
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
AAA=
END_OF_THIS_PART
}

# ---- Putting it on disk --------------------------------------------------------------------------------

loads() { bash --norc -c 'enable -f "$1/bashowl.so" bashowl' x "$1" 2>/dev/null; }

unpack() { # folder : writes the program there and checks that this bash can load it
  file_engine > "$1/engine.bash" && file_loader > "$1/bashowl.bash" || return 1
  local cc; cc=$(command -v gcc || command -v cc || command -v clang)
  if [ -n "$cc" ]; then
    file_c > "$1/bashowl.c"
    "$cc" -std=gnu99 -O2 -fPIC -shared -o "$1/bashowl.so" "$1/bashowl.c" 2>/dev/null && loads "$1" && return
  fi
  [ "$(uname -m)" = x86_64 ] && file_ready_made > "$1/bashowl.so" 2>/dev/null && loads "$1"
}

new_folder() { # a private folder that programs can be loaded from (some systems forbid that in /tmp)
  local base
  for base in "${TMPDIR:-/tmp}" "${XDG_CACHE_HOME:-$HOME/.cache}"; do
    mkdir -p "$base" 2>/dev/null; folder=$(mktemp -d "$base/bashowl-XXXXXX" 2>/dev/null) || continue
    mkdir "$folder/tool" "$folder/practice" && unpack "$folder/tool" && return
  done
  fail "This computer could not load bashowl." \
       "It needs bash 5 or newer, and either a 64-bit PC or a C compiler (on Debian: sudo apt install gcc)."
}

# ---- The practice folder ---------------------------------------------------------------------------------

fill() { yes "$3" 2>/dev/null | head -c "$2" > "$1"; }    # name, size in bytes, a line of text to repeat

sample_files() {
  mkdir -p backup build/tmp photos
  fill draft.txt 412 'A first draft.';         fill notes.txt 5230 'Notes that took all week.'
  fill app.log 8200 'GET /index.html 200';     fill error.log 4100 'could not open the file'
  fill access.log 96000 'visitor 1042 said hello'
  fill backup/app.log 7900 'GET /old.html 200'; fill backup/error.log 3900 'could not open the old file'
  fill build/main.o 12000 'compiled';          fill build/util.o 34000 'compiled'; fill build/tmp/cache 900 'cache'
  fill photos/beach.jpg 240000 'not really a photo'; fill photos/hills.jpg 310000 'not really a photo'
  printf '%s\n' Meera Arjun Zoya Kabir Isha Dev Tara Rohan > names.txt
  printf '%s\n' port=80 host=staging.example.com backup=staging.example.com > app.conf
}

practice() {
  new_folder; ( cd "$folder/practice" && sample_files )
  cat > "$folder/tool/rc" <<END
unset HISTFILE
PS1='\\[\\e[1;34m\\]\\W\\[\\e[0m\\] \$ '
cd '$folder/practice' && . '$folder/tool/bashowl.bash'
cat <<'HELLO'

  This is a practice folder. The files in it are samples, so nothing here can hurt your own.
  Type one of these, and watch the lines under it before you press Enter:

      mv draft.txt notes.txt
      cp *.log backup
      rm -r build
      sed -i 's/staging/www/' app.conf
      sort names.txt > names.txt
      chmod -R 777 .

  Enter really runs the command here. Ctrl-C clears the line. "exit" leaves.

HELLO
END
  bash --noprofile --rcfile "$folder/tool/rc" -i
  say '' "You left the practice shell. Nothing was installed." \
      "The practice folder is $folder. You can delete it whenever you like." \
      "To keep bashowl, run: bash $0 --install"
}

# ---- Keeping it ---------------------------------------------------------------------------------------

install_it() {
  local home=${XDG_DATA_HOME:-$HOME/.local/share}/bashowl f short
  new_folder; mkdir -p "$home" || fail "Could not create $home."
  for f in bashowl.so engine.bash bashowl.bash; do   # replace each file in one step: open shells may be using it
    cp "$folder/tool/$f" "$home/.$f.new" && mv -f "$home/.$f.new" "$home/$f" || fail "Could not write to $home."
  done
  short=${home/#"$HOME"\//\~/}
  say "bashowl is in $short." '' "To switch it on, run this line and open a new terminal:" '' \
      "    echo '[ -r $short/bashowl.bash ] && . $short/bashowl.bash' >> ~/.bashrc" '' \
      "To remove it, delete that line from ~/.bashrc, and then the folder $short."
}

main() {
  [ "$(uname -s)" = Linux ] || fail "bashowl needs Linux. On Windows it runs inside WSL. On a Mac it does not work yet."
  [ "${BASH_VERSINFO[0]}" -ge 5 ] || fail "bashowl needs bash 5 or newer, and this is bash $BASH_VERSION."
  case ${1-} in
    '') [ -t 0 ] && [ -t 1 ] || fail "Please run this in a terminal: bash try-bashowl.sh"; practice ;;
    --install) install_it ;;
    *) sed -n '2,11s/^# \{0,1\}//p' "$0" ;;
  esac
}
main "$@"
