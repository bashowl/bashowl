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

/* Cheap check, so that most lines never start a worker at all. */
static int listed(const char *list, const char *w, size_t len) {
  size_t n;
  for (; *list; list += n) { list += strspn(list, " "); n = strcspn(list, " "); if (n && n == len && !strncmp(list, w, n)) return 1; }
  return 0;
}

static int worth_a_look(const char *s) {
  const char *list = get_string_value("BASHOWL_COMMANDS");      /* set at the top of engine.bash */
  if (strchr(s, '>')) return 1;
  while (list && *s) {
    size_t n; const char *slash, *w;
    s += strspn(s, " \t;&|(\\");
    n = strcspn(s, " \t;&|()");
    for (w = s, slash = s; slash < s + n; slash++) if (*slash == '/') w = slash + 1;
    if (s[n] && listed(list, w, s + n - w)) return 1;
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
_owl_plain() { # name key : is the name written without going through a link or ..? here is the current folder
  local l=$1 s=$here; while [[ $l == ../* ]]; do l=${l#../} s=${s%/*}; done; l=${l#./}; l=${l%"${l##*[!/]}"}; [[ $l == /* ]] || l=$s/$l
  [[ $l == "$2" ]]
}
_owl_split() { # path : its folder into q, its last part into p
  p=${1%"${1##*[!/]}"}; case ${p##*/} in '' | . | ..) q=$1 p=; return ;; esac
  if [[ $p == */* ]]; then q=${p%/*}/ p=${p##*/}; else q=./; fi
}

# ---- 2. What each command would do ------------------------------------------------------------------
# Results go into: del, over, make, chg, moved (paths) and warn, note (sentences).

_owl_rm() {
  _owl_words "$@" && _owl_only fiIrRdv '--force|--recursive|--interactive|--dir|--verbose|--one-file-system|--preserve-root|--no-preserve-root' || return
  local p l here odd= lap= rec= sys=() todo=() ask= force= at=0 keys=(); local -A gone=() dirs=()
  _owl_has '[rR]' recursive && rec=1
  for p in "${flags[@]}"; do                                             # the last of -f, -i and -I decides
    case $p in
      --interactive | --interactive=always) ask=all force= ;; --interactive=once) ask=once force= ;; --interactive=never) ask=never ;;
      --interactive=*) why="$p is not covered yet"; return ;; --force) ask= force=1 ;; --*) ;;
      *) p=${p//[!fiI]/}; case ${p: -1} in f) ask= force=1 ;; i) ask=all force= ;; I) ask=once force= ;; esac ;;
    esac
  done
  (( ${#args[@]} )) || [[ $force ]] || last=fail
  for p in "${args[@]}"; do
    if [[ $p =~ ^/+$ ]]; then
      warn+=("this is your entire system")
      if [[ ! $rec ]]; then _owl_fails "$p is a folder, so rm skips it without -r"
      elif [[ "${flags[*]}" =~ .*(--no-preserve-root|--preserve-root) && ${BASH_REMATCH[1]} == --no* ]]; then todo+=("$p")
      else _owl_fails "rm refuses to delete $p itself"; fi
      continue
    fi
    [[ -e $p ]] && case ${p%/} in . | .. | */. | */..) _owl_fails "rm refuses to delete $p"; continue ;; esac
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
      l=${todo[at++]}; [[ $odd ]] && ! _owl_plain "$l" "$p" && { why="$l goes through a link or .., and what comes before it may be gone by then"; return; }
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
  local verb=$1 n=${#args[@]} s bare t f d p dest real dir skip rec= keep= into= src keys=() real_src=() at=0 k here odd= asks= inter=; local -A seen=() copied=() gone=() above=() landed=()
  (( n < 2 )) && { last=fail; return; }
  dest=${args[n-1]}; src=("${args[@]:0:n-1}")
  _owl_has '[rRa]' recursive && rec=1; _owl_has '' archive && rec=1; [[ -d $dest ]] && into=1
  for f in "${flags[@]}"; do                                             # the last of -i and -n decides, and for mv also -f
    case $f in
      --interactive) inter=1 keep= ;; --no-clobber) keep=1 inter= ;; --force) [[ $verb == mv ]] && inter= keep= ;; --*) ;;
      *) f=${f//[!fin]/}; [[ $verb == cp ]] && f=${f//f/}; case ${f: -1} in i) inter=1 keep= ;; n) keep=1 inter= ;; f) inter= keep= ;; esac ;;
    esac
  done
  if [[ ! $into && ( ${#src[@]} -gt 1 || $dest == */ ) ]]; then
    if [[ ${#src[@]} -eq 1 && -d ${src[0]} && ! -L ${src[0]} && ( $verb == mv || $rec ) ]]; then dest=${dest%/}; else _owl_fails "$dest is not a folder, so $verb will refuse"; return; fi
  fi
  if [[ ! $into && $dest == */* && ! -d ${dest%/*}/ ]]; then _owl_fails "there is no folder ${dest%/*}, so $verb will refuse"; return; fi
  if (( ${#src[@]} > 1 )); then _owl_once "${src[@]}" "$dest/." || return; real_src=("${keys[@]}"); here=$(builtin pwd -P); fi
  for s in "${src[@]}"; do
    k=${real_src[at++]}
    if [[ ! -e $s && ! -L $s ]]; then
      f=$k; while [[ $f == */* ]]; do [[ ${landed[$f]} ]] && { why="$s may be there by then"; return; }; f=${f%/*}; done
      _owl_missing "$s"; continue
    fi
    bare=${s%"${s##*[!/]}"}                                              # without slashes at the end
    [[ $bare == . || $bare == .. || $bare == */. || $bare == */.. ]] && { why="copying or moving $s is not covered yet"; return; }
    if [[ $k ]]; then                                                    # the names before this one have been moved or copied by now
      [[ $odd ]] && ! _owl_plain "$s" "$k" && { why="$s goes through a link or .., and what comes before it may be gone by then"; return; }
      [[ ${above[$k]} ]] && { why="$s overlaps with something that moves first"; return; }
      f=$k; while [[ $f == */* ]]; do
        f=${f%/*}; [[ ${gone[$f]} ]] && { why="$s overlaps with something that moves first"; return; }
        [[ ${landed[$f]} ]] && { why="$s is inside ${landed[$f]}, which changes first"; return; }
      done
    fi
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
      else [[ $inter && ! $dir ]] && asks=1; _owl_fails "two sources share the name ${t##*/}, so $verb will refuse the second"; fi
      continue
    fi
    if [[ -e $t && $s -ef $t ]]; then
      if [[ $keep && ! ( $verb == cp && $dir && -L $t ) ]]; then
        [[ $verb == cp && $dir && $n -gt 2 ]] && { why="copying $s onto itself is not covered yet"; return; }
        _owl_leaves "$t exists"; continue
      fi
      _owl_same || { [[ $why ]] && return; [[ $inter && $verb == mv && $s == */ && -L $bare ]] && asks=1; _owl_fails "$s and $t are the same file"; continue; }
    fi
    [[ $inter && ( -e $t || -L $t ) && ( $verb == mv || ! $dir ) ]] && asks=1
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
          elif [[ -e $d ]]; then [[ $inter ]] && asks=1; [[ $keep ]] || over+=("$d")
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
    [[ $k ]] && landed[${real_src[n-1]}/${bare##*/}]=$t
    if [[ $k && $verb == mv ]]; then
      [[ $dir || -L $bare ]] && odd=1
      for f in "$k" "${real_src[n-1]}/${bare##*/}"; do gone[$f]=1; while [[ $f == */* ]]; do f=${f%/*}; above[${f:-/}]=1; done; done
    fi
  done
  [[ $asks ]] && note+=("it will ask before overwriting")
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
  local w mode= p q r x d n only= shuts= shut=() way=() keys=() before=${#chg[@]}; local -A near=()
  args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" || return
    for w in "${reply[@]}"; do                                           # the mode is the first name, or something like -x anywhere
      if [[ $only || $w != -?* ]]; then args+=("$w"); elif [[ $w == -- ]]; then only=1
      elif [[ $w == --* || $w == *[!-+=,ugoarwxXst0-7]* ]]; then flags+=("$w"); else mode+=${mode:+,}$w; fi
    done
  done
  _owl_only Rcvf '--recursive|--changes|--verbose|--silent|--quiet' hHLP || return
  [[ $mode ]] && r=1 || { r= mode=${args[0]}; args=("${args[@]:1}"); }
  [[ $mode ]] && (( ${#args[@]} )) || { last=fail; return; }
  [[ $mode =~ ^([0-7]{1,4}|[ugoa]*([-+=]([rwxXst]*|[ugo]))+(,[ugoa]*([-+=]([rwxXst]*|[ugo]))+)*)$ ]] || {
    if [[ $mode =~ ^[-+=,ugoarwxXst0-7]+$ ]]; then why="the mode $mode is not covered yet"; else _owl_fails "$mode is not a mode, so chmod will refuse"; fi; return; }
  [[ $r && ( $mode == *w* || $(umask) != *[0-3][0-3] ) && $last != fail ]] && last=maybe   # the umask holds some of it back, and chmod calls that an error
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
    if [[ -L ${p%"${p##*[!/]}"} ]]; then [[ $p != */ ]] && _owl_has R recursive && { why="$p is a link"; return; }; p=$(realpath -- "$p"); p=${p#"$PWD"/}; fi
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
  [[ $del_it ]] || { last=unknown; return; }; args=("${roots[@]:-.}")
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
      else files+=("$f"); fi
    done
  done
  [[ $script ]] || { opts+=(-e "${files[0]}"); script=${#files[@]} files=("${files[@]:1}"); }    # without -e the first name is the script, read after all options
  [[ $in_place ]] || { last=unknown; return; }; [[ $script ]] && (( ${#files[@]} )) || return
  [[ $suffix == *[*/]* ]] && { why="a backup name with * or / is not covered yet"; return; }
  sed --sandbox "${opts[@]}" </dev/null &>/dev/null || { why="sed would report an error, or the script touches other files"; return; }
  for f in "${opts[@]}"; do                                              # q and Q end sed for the files after this one too
    [[ $f =~ [qQ][[:space:]]*([0-9\;\}#]|$|$'\n') ]] || continue
    (( ${#files[@]} > 1 )) && { why="a script with q may stop before the last file"; return; }; [[ ${BASH_REMATCH[1]} == [0-9] ]] && last=maybe
  done
  args=("${files[@]}") what='the text of'; _owl_once "${files[@]:0:60}" || return
  for f in "${files[@]:0:60}"; do
    b=${keys[i++]}
    [[ ${seen[$b]} || $suffix && ${seen[$b$suffix]} ]] && { why="$f comes up twice here"; return; }
    seen[$b]=1; [[ $suffix ]] && seen[$b$suffix]=1
    [[ -e $f ]] || { _owl_missing "$f"; continue; }
    [[ -f $f ]] || { _owl_fails "$f is not a regular file, so sed stops there"; break; }
    [[ -r $f ]] || { why="you may not read $f"; return; }
    d=./; [[ $f == */* ]] && d=${f%/*}/; (( EUID )) && [[ ! $root && ! -w $d ]] && { why="you may not change what is in ${d%/}"; return; }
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

_owl_into() { if [[ $dir == . || $1 == /* ]]; then dir=$1; else dir=${dir%/}/$1; fi; }    # each -C starts from the one before it
_owl_tar() {
  local all=() w f= dir=. x= i=0 bundle c e
  for w in "$@"; do _owl_expand "$w" || return; all+=("${reply[@]}"); done
  while (( i < ${#all[@]} )); do
    w=${all[i]}; (( i++ ))
    case $w in
      --extract | --get) x=1 ;; --file=*) f=${w#*=} ;; --directory=*) _owl_into "${w#*=}" ;;
      --file) f=${all[i]}; (( i++ )) ;; --directory) _owl_into "${all[i]}"; (( i++ )) ;;
      --verbose | --gzip | --bzip2 | --xz | --auto-compress | --zstd) ;;
      --*) why="${w%%=*} is not covered yet"; return ;;
      *)
        if [[ $w == -?* ]]; then bundle=${w#-}; elif (( i == 1 )); then bundle=$w; else why="unpacking only some files is not covered yet"; return; fi
        while [[ $bundle ]]; do
          c=${bundle:0:1}; bundle=${bundle:1}
          case $c in
            x) x=1 ;; v | z | j | J | a | p) ;;
            f | C) if [[ $w == -* && $bundle ]]; then e=$bundle; bundle=; else e=${all[i]}; (( i++ )); fi; if [[ $c == f ]]; then f=$e; else _owl_into "$e"; fi ;;
            c | t | r | u | d | A)                              # making or listing an archive, not unpacking one
              if [[ $x || $bundle == *x* || " ${all[*]:i} " == *\ -@(x|-extract|-get)* ]]; then why="tar with two jobs at once is not covered yet"; else last=unknown; fi; return ;;
            *) why="-$c is not covered yet"; return ;;
          esac
        done ;;
    esac
  done
  [[ $x && $f ]] || return; args=("$f")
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
  args+=("${make[@]}" "${over[@]}")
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
      [[ " $* " == *' -- '[^\ ]* ]] && { _owl_fails "git reset --hard takes no files"; return; }
      b=${args[0]:-HEAD}; "${g[@]}" rev-parse -q --verify "$b^{commit}" &>/dev/null || { _owl_fails "$b is not a commit here"; return; }
      while IFS=$'\t' read -r _ _ p; do chg+=("$p"); done < <("${g[@]}" diff --no-renames --no-ext-diff --no-textconv --numstat "$b" 2>/dev/null)
      what='throws away changes in'; a=$("${g[@]}" rev-list --count "$b..HEAD" 2>/dev/null)
      (( a )) && warn+=("drops $a commit$( (( a > 1 )) && echo s) from this branch") ;;
    checkout | restore)
      if [[ $sub == checkout ]]; then [[ " $* " == ' -- '* || " $* " == ' . '* ]] || return; _owl_only '' '' || return
      else _owl_only W '--worktree' 'Ssp' || return; fi
      (( ${#args[@]} )) || return
      "${g[@]}" ls-files --error-unmatch -- "${args[@]}" &>/dev/null || { _owl_fails "git does not know all of these names, so it changes nothing"; return; }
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
  local w i to= from= part= sync= none=
  for w in "$@"; do _owl_expand "$w" || return
    for w in "${reply[@]}"; do case $w in
      of=*) to=${w#of=} ;; if=*) from=${w#if=} ;; seek=* | oseek=* | oflag=* | conv=*notrunc* | conv=*nocreat* | conv=*excl*) part=1 ;; conv=*sync*) sync=1 ;; count=0) none=1 ;;
    esac; done
  done
  args=(${to:+"$to"} ${from:+"$from"})
  [[ $from && ! -e $from ]] && { _owl_missing "$from"; return; }
  [[ $from && ! -r $from && ! $root ]] && { _owl_fails "you may not read $from, so dd will stop"; return; }
  [[ $to ]] || { [[ $sync ]] && last=maybe; [[ -d $from && ! $none ]] && last=fail; return 0; }
  if [[ -L $to ]]; then [[ -e $to ]] || { why="$to is a broken link"; return; }; to=$(realpath -- "$to"); to=${to#"$PWD"/}; fi
  if [[ -b $to ]]; then i=($(lsblk -dno SIZE,MODEL -- "$to" 2>/dev/null)); warn+=("writes over the disk $to (${i[*]:-size unknown})")
  elif [[ -c $to || -p $to ]]; then [[ $sync ]] && last=maybe
  elif [[ -d $to ]]; then _owl_fails "$to is a folder, so dd will stop"
  elif [[ $part ]]; then why="writing into part of a file is not covered yet"
  elif [[ -e $to && $from -ef $to ]]; then why="dd would read and write the same file"
  elif [[ -e $to ]]; then over+=("$to")
  elif [[ $to != */* || -d ${to%/*}/ ]]; then make+=("$to")
  else _owl_fails "there is no folder ${to%/*}, so dd will stop"; fi
  [[ -d $from && ! $none ]] && _owl_fails "$from is a folder, so dd has nothing to copy"
}

_owl_tee() { # something | tee [-a] file...
  _owl_words "$@" && _owl_only aip '--append|--ignore-interrupts' || return
  local f t l=() keys=()
  for f in "${args[@]}"; do
    [[ $f == */?(.) && ! -d $f ]] && { _owl_fails "there is no folder ${f%/*}, so tee skips it"; continue; }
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
    p=${p%"${p##*[!/]}"}; d=.; [[ $p == */* ]] && d=${p%/*} && d=${d:-/}
    if [[ ! ${seen[$d]} ]]; then
      seen[$d]=1; [[ -d $d && ! ( -w $d && -x $d ) ]] && { [[ $d == . ]] && d="this folder"; why="you may not change what is in $d"; return; }
    fi
    [[ -k $d && ( -e $p || -L $p ) && ! -O $p && ! -O $d ]] && { why="$p belongs to someone else"; return; }
  done
  if [[ $cmd == mv ]]; then
    for (( i = $6; i < ${#moved[@]}; i += 2 )); do                       # a folder that changes place must itself be writable
      p=${moved[i]} d=${moved[i+1]}; p=${p%"${p##*[!/]}"} d=${d%"${d##*[!/]}"}; [[ $p == */* ]] || p=./$p; [[ $d == */* ]] || d=./$d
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
  local sep=$1 cmd= neg= dead= before count n words=() redir=() m opened=() how=() w i known=${BASHOWL_COMMANDS// /|} asks= stdin=; shift
  (( $# )) || return
  _owl_count; before=$count; n=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]})
  [[ $prev == @('|'|'|&') ]] && stdin=/dev/null                           # where its input comes from, if not from the terminal
  while (( $# )); do
    case $1 in
      '>' | '>|' | '>>' | [0-9]'>' | [0-9]'>|' | [0-9]'>>' | '<' | [0-9]'<') [[ $1 == ?(0)'<' ]] && stdin=$2; redir+=("${1#[0-9]}" "$2"); shift ;;
      '&>') if [[ $2 == '>' ]]; then redir+=('>>' "$3"); shift; else redir+=('>' "$2"); fi; shift ;;
      '>&') [[ $2 == [0-9-]* ]] || redir+=('>' "$2"); shift ;;
      '<<<') stdin=/dev/null; shift ;;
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
  if [[ $frozen ]] && [[ "|$known|" == *"|${cmd:-?}|"* || ${#redir[@]} -gt 0 ]]; then why=$frozen; return; fi
  [[ "${words[*]}" =~ \$\{[^}]*=|\$(\(\(|\[).*(=|\+\+|--) || $cmd == printf && "$*" == *-v* ]] && frozen="an earlier part of this line sets a variable first"
  last=unknown args=()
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
  m=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]})
  for (( i = 0; i < ${#redir[@]}; i += 2 )); do _owl_redirect "${redir[i]}" "${redir[i+1]}"; [[ $why || $dead ]] && return; done
  _owl_count; (( count > before )) && (( steps++ ))
}

_owl_redirect() { # operator word
  local op=$1 w=$2 d p k keys=()
  [[ $w ]] || return; _owl_expand "$w" || return
  (( ${#reply[@]} == 1 )) || { why="$w is not a single file name"; return; }
  w=${reply[0]}
  if [[ $op == '<' ]]; then
    if [[ ! -e $w ]]; then                                                 # unless an earlier > has just made it
      _owl_once "$w" "${opened[@]}" || return; for p in "${keys[@]:1}"; do [[ $p == "${keys[0]}" ]] && return; done; _owl_dead "$w does not exist"
    elif [[ ! -r $w ]]; then _owl_dead "you may not read $w${root:+, and sudo does not cover the < part}"; fi
    return
  fi
  if [[ -d $w ]]; then _owl_dead "$w is a folder"; return; fi
  [[ -c $w || -b $w || -p $w || $w == /dev/* ]] && return
  if [[ $w == */* && ! -d ${w%/*}/ ]]; then _owl_dead "there is no folder ${w%/*}"; return; fi
  if [[ -L $w ]]; then [[ -e $w ]] || { why="$w is a broken link"; return; }; w=$(realpath -- "$w"); w=${w#"$PWD"/}; fi
  d=.; [[ $w == */* ]] && d=${w%/*} && d=${d:-/}
  if [[ -e $w && ! -w $w || ! -e $w && ! ( -w $d && -x $d ) ]]; then     # bash opens the file, before sudo even starts
    _owl_dead "you may not write to $w${root:+, and sudo does not cover the $op part}"; return
  fi
  [[ "|$known|" == *"|${cmd:-?}|"* ]] || args=()
  _owl_once "$w" "${opened[@]}" "${args[@]}" || return; k=${keys[0]}
  for (( d = 1; d < ${#keys[@]}; d++ )); do
    p=${keys[d]}
    if (( d > ${#opened[@]} )); then                                       # bash opens it before the command looks at its files
      [[ $k/ == "$p"/* ]] && { why="$w is also among the files $cmd works on"; return; }
    elif [[ $p == "$k" ]]; then                                            # opened twice in this command, as in > a 2> a
      [[ -o noclobber || $op != '>>' && ${how[d-1]} == '>>' ]] && why="$w is opened twice here"; return
    fi
  done
  [[ $cmd == git ]] && (( m[0] + m[3] > n[0] + n[3] )) && { why="git may change $w too"; return; }
  opened+=("$w") how+=("$op")
  if [[ ! -e $w ]]; then make+=("$w")
  elif [[ $op == '>>' ]]; then chg+=("$w"); what='the end of'
  elif [[ -o noclobber && $op != *'|' ]]; then _owl_dead "noclobber is on and $w exists"
  else over+=("$w"); note+=("> empties the file first"); fi
}
_owl_dead() { # reason : bash cannot open the file, so the whole command never starts
  del=("${del[@]:0:n[0]}" "${del[@]:m[0]}") over=("${over[@]:0:n[1]}" "${over[@]:m[1]}") make=("${make[@]:0:n[2]}" "${make[@]:m[2]}") chg=("${chg[@]:0:n[3]}" "${chg[@]:m[3]}")
  moved=("${moved[@]:0:n[4]}" "${moved[@]:m[4]}") warn=("${warn[@]:0:n[5]}" "${warn[@]:m[5]}") note=("${note[@]:0:n[6]}" "${note[@]:m[6]}")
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
  _owl_home=${BASH_SOURCE[0]%/*} _owl_on= _owl_alias=
  if [[ ! -e /dev/fd/0 ]]; then
    echo "bashowl stays off: this system has no /dev/fd" >&2
  else
    shopt -q expand_aliases && _owl_alias=1
    shopt -u expand_aliases                       # so that an alias such as find=fd does not end up inside the engine
    for _owl_so in "$_owl_home/bashowl.so" /usr/lib/bashowl/bashowl.so; do
      if [[ ! $_owl_on && -r $_owl_so ]] && enable -f "$_owl_so" bashowl 2>/dev/null; then
        source "$_owl_home/engine.bash" && bashowl on && _owl_on=1
      fi
    done
    [[ $_owl_alias ]] && shopt -s expand_aliases
    [[ $_owl_on ]] || echo "bashowl stays off: this version of bash cannot load it" >&2
  fi
  unset _owl_home _owl_so _owl_on _owl_alias
fi
END_OF_THIS_PART
}
file_ready_made() { base64 -d <<'END_OF_THIS_PART' | gzip -dc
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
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
