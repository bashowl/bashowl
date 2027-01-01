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
#include <stdint.h>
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
extern void *make_new_array_variable(char *), *bind_array_element(void *, intmax_t, char *, int), *xmalloc(size_t);
extern int parse_and_execute(char *, const char *, int), subshell_environment;
extern void without_job_control(void), restore_original_signals(void), setifs(void *);
extern int change_flag(int, int), function_trace_mode, error_trace_mode, unbound_vars_is_error, place_keywords_in_env;
extern void *shell_variables, *global_variables, *find_variable(const char *), *bind_variable(const char *, char *, int);
extern int variable_context;
extern char *get_string_value(const char *);
extern WORD_DESC *make_word(const char *);
extern WORD_LIST *make_word_list(WORD_DESC *, WORD_LIST *), *expand_words(WORD_LIST *);

#define SEARCHING 0x180          /* readline is searching the history */
#define MORE_INPUT 0x40          /* readline is in the middle of a key that sends several bytes, such as Alt-C or F5 */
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

/* ble.sh draws the line itself, and readline never sees what is typed. Then we have nothing to show, and stay away from the screen. */
static int ble(void) { const char *v = get_string_value("_ble_attached"); return v && *v; }

/* True at the ordinary prompt. False inside "read -e" and on the second line of an unfinished command. */
static int at_prompt(void) { return enabled && rl_attempted_completion_function && current_prompt_string == ps1_prompt && !ble(); }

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
  int c, n, sig, fd = fileno(in), inside = rl_readline_state & MORE_INPUT; sigset_t hold, before; fd_set r;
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
  /* Enter, Tab and friends print below the line. So may a key such as Alt-C, when a command is bound to it. */
  if (drawn && c >= 0 && (inside || (c < 32 && c != 27 && c != 8))) wipe();
  return c;
}

/* ---- The "bashowl" command ---- */

static void off(void) {
  if (!enabled) return;
  stop(); enabled = nrows = drawn = 0;
  rl_redisplay_function = rl_redisplay; rl_getc_function = rl_getc; rl_deprep_term_function = rl_deprep_terminal;
}

#define USAGE "bashowl on | off | status | explain 'command' | help"

/* Shown by "bashowl help" and by bash's own "help bashowl". tests/help.py checks that nothing is missing here or in bashowl.1. */
static char *const help[] = {
  "Shows what a command will do while you type it, before you press Enter.",
  "It only reads. It never runs the command you are typing.",
  "",
  "  bashowl on                 show previews in this terminal again",
  "  bashowl off                show no previews in this terminal",
  "  bashowl status             say whether it is on",
  "  bashowl explain 'command'  print the preview of one command, without running it",
  "  bashowl help               show this text",
  "",
  "A setting you can put in ~/.bashrc:",
  "",
  "  BASHOWL_LIMIT=5000         stop counting after this many files, and say \"at least\"",
  "",
  "More: https://github.com/bashowl/bashowl, or \"man bashowl\" if you installed the package.",
  NULL
};

static void show_help(void) {
  const char *s = commands; size_t n, used = 80; int i;
  for (i = 0; help[i]; i++) puts(help[i]);
  if (!s) return;
  fputs("\nIt has previews for > and >>, and for these commands:\n", stdout);
  for (; *(s += strspn(s, " ")); s += n, used += n + 1) {
    n = strcspn(s, " ");
    if (used + n > 76) { fputs("\n ", stdout); used = 1; }
    printf(" %.*s", (int)n, s);
  }
  puts("");
}

static int say(WORD_LIST *args) {
  const char *verb = args ? args->word->word : "status";
  if (!strcmp(verb, "on") && args->next && !read_engine(args->next->word->word)) {
    fprintf(stderr, "bashowl stays off: %s is missing or damaged\n", args->next->word->word); return 1;
  }
  if (!strcmp(verb, "on")) { rl_getc_function = on_wait; rl_deprep_term_function = on_finish; enabled = 1; return 0; }
  if (!strcmp(verb, "off")) { off(); return 0; }
  if (!strcmp(verb, "status")) { printf("bashowl is %s\n", !enabled ? "off" : ble() ? "on, but can't show anything while ble.sh draws the line" : "on"); return 0; }
  if (!strcmp(verb, "expand") && args->next) return expand(args->next->word->word);   /* used by the engine */
  if (!strcmp(verb, "explain") && args->next && !args->next->next) {    /* without quotes only the first word would be looked at */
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
  if (!strcmp(verb, "help") || !strcmp(verb, "--help") || !strcmp(verb, "-h")) { show_help(); return 0; }
  fputs("usage: " USAGE "\n", stderr);
  return 2;
}

int bashowl_builtin_load(char *name) { (void)name; return 1; }
void bashowl_builtin_unload(char *name) { (void)name; off(); }

struct builtin bashowl_struct = { "bashowl", say, 1, help, USAGE, 0 };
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

[[ $BASHOWL_LIMIT =~ ^[1-9][0-9]{0,8}$ ]] || BASHOWL_LIMIT=5000      # stop counting after this many files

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
        p=${s%/*} d=${f%/*}; p=${p%"${p##*[!/]}"} d=${d%"${d##*[!/]}"}      # link//x is behind the link too
        [[ $verb == cp && ! $dir && $s != "$f" && ( $s == */* && -L $p || $f == */* && -L $d ) ]] && { why="$s is $f again, through a link"; return; }
        if [[ $verb == cp ]]; then note+=("$s comes up twice, so cp copies it once"); else _owl_fails "$s has moved already, so mv cannot find it"; fi
      elif [[ $keep && ( $verb == mv || ! $dir ) ]]; then _owl_leaves "$t exists by then"
      elif [[ $dir && -d $f && ! -L $f ]]; then why="two folders would both become $t"; return
      else [[ $inter && ( $verb == mv || ! $dir ) ]] && asks=1; _owl_fails "two sources share the name ${t##*/}, so $verb will refuse the second"; fi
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
      elif [[ -L $t && ! $root && ! -w $t ]] && _owl_has f force; then     # cp -f can't open the file behind the link, so it deletes the link
        note+=("$t is a link to a file you may not change, so -f replaces the link"); over+=("$t")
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
    [[ -L $f ]] && { [[ -e $f ]] || { why="$f is a broken link"; return; }; f=$(realpath -- "$f"); f=${f#"$PWD"/}; }
    [[ $f != */* || -d ${f%/*}/ ]] || { _owl_fails "there is no folder ${f%/*}, so tee skips it"; continue; }
    l+=("$f")
  done
  [[ $why ]] && return; _owl_once "${l[@]}" || return
  for t in "${reply[@]}"; do
    if [[ -c $t || -p $t || -b $t ]]; then continue                     # /dev/null and friends: nothing to lose
    elif [[ -d $t ]]; then _owl_fails "$t is a folder, so tee skips it"
    elif [[ -e $t ]]; then if _owl_has a append; then chg+=("$t"); what='the end of'; else over+=("$t"); fi
    else make+=("$t"); fi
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
    [[ ! $_owl_loaded || ! ${BLE_VERSION-} ]] || echo "bashowl shows nothing while ble.sh draws the line" >&2
  fi
  unset _owl_home _owl_so _owl_loaded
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
