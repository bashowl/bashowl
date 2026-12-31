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
extern int change_flag(int, int), function_trace_mode, error_trace_mode, unbound_vars_is_error, place_keywords_in_env;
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
  if (place_keywords_in_env) {                      /* set -k takes x=y away from the command, wherever it stands */
    puts(find_variable("OWL_PLAIN") ? "no preview: set -k is on" : "d\tno preview: set -k is on\n="); fflush(stdout); return 0;
  }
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
  local p l here odd= lap= rec= stay= sys=() todo=() ask= force= at=0 keys=(); local -A gone=() dirs=()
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
    l=${p%"${p##*[!/]}"}
    [[ -d $p && ! $rec && $force && ( $l == @(.|*/.) || ( $p == */ && -L $l ) ) ]] && _owl_has d dir && { why="$p with -d and -f ends differently in different versions of rm"; return; }
    [[ -e $p && $force && $l == *[!./]*/@(.|..) ]] && for l in "${todo[@]}"; do [[ -d $l && ! -L $l ]] && { why="$p may be gone by then, and rm refuses it only if it is still there"; return; }; done
    [[ -e $p ]] && case ${p%"${p##*[!/]}"} in . | .. | */. | */..) _owl_fails "rm refuses to delete $p"; continue ;; esac
    if [[ -d $p && ! -L $p ]]; then                                      # link/ too: rm empties its folder and keeps the link
      if [[ $rec ]]; then
        [[ -n $HOME && $p -ef $HOME ]] && warn+=("this is your whole home folder")
        [[ $p =~ ^/+[^/]+/*$ ]] && sys+=("$p")
        todo+=("$p")
      elif _owl_has d dir; then if _owl_empties "$p"; then todo+=("$p"); else _owl_fails "$p is not empty, so rm refuses it"; fi
      else _owl_fails "$p is a folder, so rm skips it without -r"; fi
    elif [[ -e $p || -L $p ]]; then todo+=("$p")
    elif [[ ! $force ]]; then _owl_missing "$p"; fi
  done
  for p in "${todo[@]}"; do l=${p%"${p##*[!/]}"}; [[ $p == */ && -L $l ]] && stay=$l; done
  [[ $stay ]] && (( ${#args[@]} > 1 )) && { why="$stay is a link with a slash at the end, next to other names"; return; }
  [[ $rec ]] || flat=1; _owl_under "${todo[@]}"; flat=
  if [[ $stay ]]; then
    [[ -r $stay/ && -w $stay/ && -x $stay/ ]] || { why="you may not change what is in $stay"; return; }
    found=("${found[@]:1}"); note+=("$stay is a link: with a slash at the end, rm empties its folder and keeps the link")
    [[ $force ]] || last=fail
  elif (( ${#todo[@]} > 1 )); then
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
    if [[ $verb == cp && ! -e $s && ! $rec ]] && ! _owl_has d; then _owl_fails "$s is a broken link, so cp cannot copy it"; continue; fi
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
    if [[ $verb == mv && ! $keep && ! -e $s && -L $t ]]; then              # a broken link, which -ef knows nothing about
      _owl_once "$s" "$t" || return
      (( ${#reply[@]} == 1 )) && { _owl_fails "$s and $t are the same file"; continue; }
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
    type -P diff >/dev/null || { why="this needs diff, from the diffutils package"; return; }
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
      _owl_has f force || [[ $("${g[@]}" config --type=bool clean.requireForce 2>/dev/null) == false ]] || { _owl_fails "git clean does nothing without -f"; return; }
      for a in "${flags[@]}"; do [[ $a == --* ]] || a=${a//q/}; [[ $a == @(-[fdxX]*|--force) ]] && k+=("$a"); done   # a second -f counts: it takes other repositories too
      while IFS= read -r p; do [[ $p == 'Would remove '* ]] || continue; p=${p#Would remove }
        [[ $p == \"* ]] && p=${p:1:-1} && printf -v p "${p//%/%%}"          # git writes an odd name as "a\"b", and printf reads that the same way
        _owl_under "${p%/}"; del+=("${found[@]}"); done < <("${g[@]}" clean -n "${k[@]}" -- "${args[@]}" 2>/dev/null) ;;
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
ZcknRx+z9WEP+jdtqPMFw8/n8CLCGJxbiCAAA=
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
