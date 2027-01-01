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
#define _FILE_OFFSET_BITS 64    /* or stat() fails for some files on 32-bit systems */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/stat.h>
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
extern int legal_number(const char *, intmax_t *);
extern WORD_DESC *make_word(const char *);
extern WORD_LIST *make_word_list(WORD_DESC *, WORD_LIST *), *expand_words(WORD_LIST *);

#define SEARCHING 0x180          /* readline is searching the history */
#define MORE_INPUT 0x40          /* readline is in the middle of a key that sends several bytes, such as Alt-C or F5 */
#define EVAL_FLAGS (0x1 | 0x4)   /* not interactive, and keep out of the history */
#define ROWS 7
#define ROW_BYTES 1024

static int enabled, job = -1, nrows, stale, drawn, strict;
static pid_t worker;
static char *home, *source, *engine, *commands;    /* the folder of engine.bash, its path and its text, and the commands that have a rule: /cp/mv/rm/ */
static struct stat seen;                           /* engine.bash as it was when we read it */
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

static int is_rule(const struct dirent *e) { size_t n = strlen(e->d_name); return n > 5 && *e->d_name != '.' && !strcmp(e->d_name + n - 5, ".bash"); }

/* Reads engine.bash, and the names of the rules in the folder next to it. Only the copies of the shell run any of it, so that its
 * functions never show up in the real one, and a copy opens only the rules it needs. The folder is kept as a full path: with a
 * relative one, "cd" would lead to the rules of somebody else. */
static int read_engine(const char *path) {
  const char *name = strrchr(path, '/'); char *dir = name ? strndup(path, name - path + 1) : strdup("./"), *full = realpath(dir, NULL);
  char *where = NULL, *file = NULL, *text = NULL, *list = NULL; size_t room = 0, size = 0; ssize_t n = -1; int i, rules = 0;
  struct stat st; struct dirent **e = NULL; FILE *f, *out;
  name = name ? name + 1 : path;
  if (full && asprintf(&file, "%s/%s", full, name) > 0 && (f = fopen(file, "re"))) {
    if (!fstat(fileno(f), &st)) n = getdelim(&text, &room, 0, f);
    fclose(f);
  }
  if (n > 0 && asprintf(&where, "%s/rules", full) > 0) rules = scandir(where, &e, is_rule, alphasort);
  if (rules > 0 && (out = open_memstream(&list, &size))) {
    fputc('/', out);
    for (i = 0; i < rules; i++) fprintf(out, "%.*s/", (int)strlen(e[i]->d_name) - 5, e[i]->d_name);
    fclose(out);
  }
  for (i = 0; i < rules; i++) free(e[i]);
  free(e); free(dir); free(where);
  if (!size) { free(full); free(file); free(text); free(list); return 0; }
  free(home); free(source); free(engine); free(commands);
  home = full; source = file; engine = text; commands = list; seen = st;
  return 1;
}

/* After an update, the engine we hold and the rules on disk may no longer belong together. */
static int outdated(void) {
  struct stat st;
  return stat(source, &st) || st.st_ino != seen.st_ino || st.st_size != seen.st_size || st.st_mtim.tv_sec != seen.st_mtim.tv_sec || st.st_mtim.tv_nsec != seen.st_mtim.tv_nsec;
}

/* Cheap check, so that most lines never start a worker at all. */
static int listed(const char *w, size_t len) {
  char name[NAME_MAX + 3];
  if (!len || len > NAME_MAX) return 0;
  snprintf(name, sizeof name, "/%.*s/", (int)len, w);
  return strstr(commands, name) != NULL;
}

static int worth_a_look(const char *s) {
  if (strchr(s, '>')) return 1;
  while (commands && *s) {
    size_t n; const char *slash, *w;
    s += strspn(s, " \t;&|(\\");
    n = strcspn(s, " \t;&|()");
    for (w = s, slash = s; slash < s + n; slash++) if (*slash == '/') w = slash + 1;
    if (s[n] && listed(w, s + n - w)) return 1;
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

/* Could this name, far down a long list, change the answer? An option can, and so can a name that ends with a slash, . or ..,
   the top of the system and what is right below it, and the home folder. */
static int matters(const char *s) {
  const char *home = get_string_value("HOME"), *b; size_t n = strlen(s), h = home ? strlen(home) : 0;
  if (!n || *s == '-' || s[n - 1] == '/') return 1;
  while (h && home[h - 1] == '/') h--;
  if (h && n == h && !strncmp(s, home, h)) return 1;
  for (b = s + n; b > s && b[-1] != '/'; b--);
  return !strcmp(b, ".") || !strcmp(b, "..") || (*s == '/' && strspn(s, "/") == (size_t)(b - s));
}

/* Expands one word in the scope of the prompt, so that "rm $i" means your $i and not one of the engine's. With before, the number of
   names that came earlier, a list that gets too long is cut: the first 500 names and those that matter stay, and "names" is set. */
static int expand(const char *word, const char *before) {
  static long blanks; long i = 0, n; intmax_t more; int cut, verdict, depth = variable_context;
  void *scope = shell_variables, *reply, *empty; WORD_LIST *w, *l = NULL; char blank[140] = "";
  shell_variables = global_variables; variable_context = 0; setifs(find_variable("IFS"));
  if (!(verdict = vet(word, blank, sizeof blank))) l = expand_words(make_word_list(make_word(word), NULL));
  shell_variables = scope; variable_context = depth; setifs(find_variable("IFS"));
  if (verdict || !(reply = find_variable("reply"))) return verdict ? verdict : 1;
  if (*blank && (empty = find_variable("empty"))) bind_array_element(empty, blanks++, blank, 0);
  for (n = 0, w = l; w; w = w->next) n++;
  cut = before && n > 500 && legal_number(before, &more) && n + more > 1500;
  if (cut) bind_variable("names", "1", 0);           /* an array of 100,000 names would take longer than all the rest */
  for (n = 0; l; l = l->next, n++) if (!cut || n < 500 || matters(l->word->word)) bind_array_element(reply, i++, l->word->word, 0);
  return 0;
}

static int decline(const char *why) { printf("%sno preview: %s%s\n", find_variable("OWL_PLAIN") ? "" : "d\t", why, find_variable("OWL_PLAIN") ? "" : "\n="); fflush(stdout); return 0; }

/* Runs in the copy. The copy must never run the user's traps, or trip over options such as "set -e". */
static int run_engine(const char *line) {
  static const char off[] = "euxv"; char **t = history_tokenize(line); long i;
  function_trace_mode = error_trace_mode = 0;       /* so that the next line drops every trap */
  restore_original_signals(); without_job_control(); subshell_environment = 0x8;
  strict = unbound_vars_is_error; expand_aliases = 0;   /* aliases in the line are already resolved; ours must not change */
  for (i = 0; off[i]; i++) change_flag(off[i], '+');
  void *words = make_new_array_variable(copy("OWL_TOK"));
  for (i = 0; t && t[i]; i++) bind_array_element(words, i, t[i], 0);
  if (place_keywords_in_env) return decline("set -k is on");   /* it takes x=y away from the command, wherever it stands */
  if (!engine) return decline("bashowl has not been switched on here");
  if (outdated()) return decline("bashowl was updated or removed, so open a new terminal");
  bind_variable("OWL_HOME", home, 0); bind_variable("OWL_COMMANDS", commands, 0);
  parse_and_execute(copy(engine), "bashowl", EVAL_FLAGS);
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
  for (; *(s += strspn(s, "/")); s += n, used += n + 1) {
    n = strcspn(s, "/");
    if (used + n > 76) { fputs("\n ", stdout); used = 1; }
    printf(" %.*s", (int)n, s);
  }
  puts("");
}

static int say(WORD_LIST *args) {
  const char *verb = args ? args->word->word : "status";
  if (!strcmp(verb, "on") && args->next && !read_engine(args->next->word->word)) {
    fprintf(stderr, "bashowl stays off: %s or the folder rules next to it is missing or damaged\n", args->next->word->word); return 1;
  }
  if (!strcmp(verb, "on")) { rl_getc_function = on_wait; rl_deprep_term_function = on_finish; enabled = 1; return 0; }
  if (!strcmp(verb, "off")) { off(); return 0; }
  if (!strcmp(verb, "status")) { printf("bashowl is %s\n", !enabled ? "off" : ble() ? "on, but can't show anything while ble.sh draws the line" : "on"); return 0; }
  if (!strcmp(verb, "expand") && args->next) return expand(args->next->word->word, args->next->next ? args->next->next->word->word : NULL);   /* used by the engine */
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

# The plugin also says where this file is, in OWL_HOME, and which commands have a rule, in OWL_COMMANDS: /cp/mv/rm/
[[ $BASHOWL_LIMIT =~ ^[1-9][0-9]{0,8}$ ]] || BASHOWL_LIMIT=5000      # stop counting after this many files

# ---- 1. Reading words -----------------------------------------------------------------------------

# Expands one word into reply. Sets why and fails when that is not possible. With a second word, the number of names before this one,
# a list that gets too long is cut, and names is set.
_owl_expand() {
  reply=(); bashowl expand "$@"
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

# _owl_options SHORT LONG words... : reads options the way getopt does, for commands where an option takes a word with it. The words are
# already expanded. SHORT is as in getopt, "cm:v". LONG names the letter each long option stands for, "mode/m: verbose/v context/Z::".
# opts gets the letters in the order they were given, val[x] the word that came with x, and args the rest.
_owl_options() {
  local s=$1 l=$2 w f k h only= need=; shift 2; args=() opts= val=()
  for w in "$@"; do
    if [[ $need ]]; then val[$need]=$w need=
    elif [[ $only || $w != -?* ]]; then args+=("$w")
    elif [[ $w == -- ]]; then only=1
    elif [[ $w == --* ]]; then
      f=${w%%=*} k= h=; for h in $l help/- version/-; do                 # a long option may be cut short, as long as only one fits
        [[ --$h == "$f"/* ]] && { k=${h##*/}; break; }
        [[ --$h == "$f"* ]] && { [[ $k && $k != "${h##*/}" ]] && { k='!'; break; }; k=${h##*/}; }
      done
      case $k in
        '' | '!') _owl_fails "$cmd stops with an error: it reads $w as an option"; return 1 ;;
        -) last=ok; return 1 ;;                                          # --help and --version only print
        ?::) val[${k:0:1}]= ; [[ $w == *=* ]] && val[${k:0:1}]=${w#*=} ;;
        ?:) if [[ $w == *=* ]]; then val[${k:0:1}]=${w#*=}; else need=${k:0:1}; fi ;;
        *) [[ $w == *=* ]] && { _owl_fails "$cmd stops with an error: ${w%%=*} takes no value"; return 1; } ;;
      esac
      opts+=${k:0:1}
    else
      for (( f = 1; f < ${#w}; f++ )); do
        k=${w:f:1}
        if [[ $s != *"$k"* || $k == : ]]; then _owl_fails "$cmd stops with an error: it reads $w as an option"; return 1; fi
        opts+=$k; [[ $s == *"$k:"* ]] || continue
        if [[ ${w:f+1} ]]; then val[$k]=${w:f+1}; else need=$k; fi; break
      done
    fi
  done
  [[ ! $need ]] || { _owl_fails "$cmd stops with an error: -$need needs a word after it"; return 1; }
}
_owl_twice() { # letter : for an option whose every word is checked, while only the last one counts
  [[ ${opts//[!$1]/} == ??* ]] && why="the same option twice is not covered yet"
}
# Expands all words into reply. Of a wildcard that fits more names than we count it keeps only the first, unless one could be an option.
_owl_all() {
  local w all=() IFS=/
  for w in "$@"; do
    _owl_expand "$w" || return
    if (( ${#reply[@]} > BASHOWL_LIMIT )) && [[ "/${reply[*]}" != */-* ]]; then reply=("${reply[@]:0:BASHOWL_LIMIT+1}"); fi
    all+=("${reply[@]}")
  done
  reply=("${all[@]}")
}

_owl_enough() { # looks at no more names than we count
  (( ${#args[@]} > BASHOWL_LIMIT )) && { args=("${args[@]:0:BASHOWL_LIMIT}"); more=1 last=maybe; }
}
# Reads options the way getopt_long does, for commands that take values. Each word of the first argument is LETTERS/LONG:
# "f/force S:/suffix: u/update:: i/ /debug". One : means that a value must follow, two that it can, after =.
# flags gets the long name, as in --suffix=.bak, or the letter where there is no long one. args gets everything else.
_owl_getopt() {
  local spec=$1 o w l v r=() i hit only= exact; shift; args=() flags=()
  for w in "$@"; do
    _owl_expand "$w" ${#r[@]} || return
    # more than 1500 names, one by one, would take longer than a person waits, so bashowl expand has cut the list and set names.
    # rm takes its names in order, so the first 500 are right whatever follows. Of the rest, only options and the folders that matter most count
    [[ $names && $cmd != rm ]] && { why="more than 1500 names are too many to check one by one"; return 1; }
    r+=("${reply[@]}")
  done
  for (( i = 0; i < ${#r[@]}; i++ )); do
    w=${r[i]}
    if [[ $only || $w != -?* ]]; then args+=("$w"); continue; elif [[ $w == -- ]]; then only=1; continue; fi
    if [[ $w == --* ]]; then
      w=${w#--} v=; [[ $w == *=* ]] && v="=${w#*=}"; w=${w%%=*} hit=() exact=
      [[ $w ]] && for o in $spec help version; do
        o=${o#*/}; l=${o%%:*}; [[ $o && $l == "$w" ]] && hit=("$o") && break; [[ $o && $l == "$w"* ]] && hit+=("$o")
      done
      if (( ${#hit[@]} > 1 )); then why="--$w could be short for several options"; return 1; fi
      o=${hit[0]}; l=${o%%:*}
      if [[ ! $o || ( $v && $o != *: ) ]]; then _owl_fails "$cmd stops with an error: it does not know --$w${v:+ with a value}"; return 1; fi
      [[ $l == @(help|version) ]] && { args=() flags=(); return 1; }       # it prints that and stops
      if [[ $o == *[!:]: && ! $v ]]; then (( ++i < ${#r[@]} )) || { _owl_fails "--$l needs a word after it"; return 1; }; v="=${r[i]}"; fi
      flags+=("--$l$v")
    else
      w=${w#-}; while [[ $w ]]; do
        v=${w:0:1} w=${w:1} l=; for o in $spec; do [[ ${o%%/*} == *"$v"* && $v != [:/] ]] && { l=$o; break; }; done
        [[ $l ]] || { _owl_fails "$cmd stops with an error: it does not know -$v"; return 1; }
        o=-$v; [[ ${l#*/} ]] && { o=${l#*/}; o=--${o%%:*}; }
        if [[ ${l%%/*} == *: ]]; then
          [[ $w ]] || { (( ++i < ${#r[@]} )) || { _owl_fails "-$v needs a word after it"; return 1; }; w=${r[i]}; }
          o+="=$w" w=
        fi
        flags+=("$o")
      done
    fi
  done
}
_owl_pick() { # option value choices... : which choice does the value mean? It may be shortened. Choices that mean the same are written a|b
  local o=$1 v=$2 c w hit=(); shift 2; reply=()
  for c in "$@"; do
    for w in ${c//|/ }; do [[ $w == "$v" ]] && { reply=("${c%%|*}"); return; }; done
    for w in ${c//|/ }; do [[ $w == "$v"* ]] && { hit+=("${c%%|*}"); break; }; done
  done
  (( ${#hit[@]} == 1 )) && { reply=("${hit[0]}"); return; }
  _owl_fails "$cmd stops with an error: $o cannot be '$v'"; return 1
}
_owl_offers() { # option words : does the command installed here know this option? Its help text has the words then
  [[ $help ]] || help=$(LC_ALL=C command "$cmd" --help 2>/dev/null)
  [[ $help == *"GNU coreutils"* ]] || { why="bashowl does not know this version of $cmd"; return 1; }
  [[ $help == *"$2"* ]] || { _owl_fails "$cmd here is too old for $1"; return 1; }
}
_owl_environment() { # name : what the command finds under this name in its environment, into reply
  reply=()
  [[ $given == *" $1 "* ]] && { why="$1 is set just for this command"; return 1; }
  [[ -v $1 && ${!1@a} == *x* ]] || return 0
  [[ $root ]] && { why="sudo may not pass $1 on"; return 1; }
  reply=("${!1}")
}

_owl_fails() { note+=("$1"); last=fail; }                              # the command would end with an error
_owl_hidden() { # a name that seems not to be there: or may you only not look? Then nobody knows
  local d=$1; while [[ ! -e $d && $d == */* ]]; do d=${d%/*}; [[ -d ${d:-/} && ! -x ${d:-/} ]] && { why="you may not look inside ${d:-/}"; return; }; done
  return 1
}
_owl_missing() { # a name that is not there: is it a pattern that matched nothing?
  _owl_hidden "$1" && return
  if [[ ! $1 ]]; then _owl_fails "an empty name does not exist"; elif [[ $1 == *[*?[]* ]]; then _owl_fails "nothing matches $1"; else _owl_fails "$1 does not exist"; fi
}
_owl_empty() { [[ -z $(find "${1/#-/./-}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; }

# Lists everything under the given paths into found, stopping at the limit. With flat set, only the paths themselves.
# walk=-L goes through links, and stay_on=-xdev doesn't go into other disks.
_owl_under() {
  local a=() t s p; found=()
  for p in "$@"; do [[ $p == -* ]] && p=./$p; a+=("$p"); done
  (( ${#a[@]} )) || return 0
  while IFS=$'\t' read -r -d '' t s p; do
    [[ $p ]] || { more=1; continue; }                                 # find could not read everything
    (( ${#found[@]} >= BASHOWL_LIMIT )) && { more=1; break; }
    found+=("$p"); kind[$p]=$t; size[$p]=$s
  done < <(find $walk "${a[@]}" $stay_on ${flat:+-maxdepth 0} -printf '%y\t%s\t%p\0' 2>/dev/null || printf 'x\t0\t\0')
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
# The full path behind every name, with all links followed, into real.
_owl_real() {
  local p; real=(); (( $# )) || return 0
  readarray -d '' -t real < <(realpath -mz -- "$@" 2>/dev/null)
  if (( ${#real[@]} != $# )); then                                         # realpath refuses an empty name
    real=(); for p in "$@"; do real+=("${p:-/}"); done; readarray -d '' -t real < <(realpath -mz -- "${real[@]}" 2>/dev/null)
  fi
  (( ${#real[@]} == $# )) || { why="these names could not be looked up"; return 1; }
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
# That is in rules/NAME.bash, one file for each command, and it is read only when that command is in the line.
# Its function _owl_NAME fills: del, over, make, chg, moved, back (paths) and warn, note (sentences). back has pairs, like moved: a file, and
# the name its old version is kept under. swap[path]=1 says that a new file takes the place of this one. grave has the warnings
# that stand above "no preview" too, and top the system folders for one of them: an ordinary user would miss them there.

_owl_knows() { [[ $OWL_COMMANDS == *"/$1/"* ]]; }                      # a / can't be part of a name, so nothing else matches
_owl_load() { # name : reads its rule, once. What is not a letter, digit or _ becomes _ in the function's name
  local f=_owl_${1//[!a-zA-Z0-9_]/_}
  declare -F "$f" >/dev/null || { builtin . "$OWL_HOME/rules/$1.bash" && declare -F "$f" >/dev/null; } || { why="bashowl's rule for $1 is missing or damaged"; return 1; }
}

# An ordinary user may not change everything. When a command would hit such a file, say so: how far it gets is hard to tell.
# n says how long each list was before this command, so that it only looks at what this one added. A rule can add its own check,
# and says in needs what it takes to change a file: folder (a new file takes its place), or nothing for writing into the file itself.
# With "checked" the rule has looked at all of chg by itself. With "either" it writes into the file, or replaces it where it may not.
_owl_allowed() {
  local p d in=("${del[@]:n[0]}" "${make[@]:n[2]}" "${moved[@]:n[4]}" "${back[@]:n[7]}") self=(); local -A seen=()
  case $needs in
    folder) in+=("${over[@]:n[1]}" "${chg[@]:n[3]}") ;;
    checked) self=("${over[@]:n[1]}") ;;
    owner) for p in "${chg[@]:n[3]}"; do [[ -O $p ]] || { why="$p belongs to someone else"; return; }; done ;;
    *) self=("${over[@]:n[1]}" "${chg[@]:n[3]}") ;;
  esac
  for p in "${self[@]}"; do
    [[ ${swap[$p]} ]] && { in+=("$p"); continue; }
    [[ -w $p ]] && continue
    if [[ $needs == either ]]; then in+=("$p"); else why="you may not change $p"; return; fi
  done
  for p in "${in[@]}"; do
    p=${p%"${p##*[!/]}"}; d=.; [[ $p == */* ]] && d=${p%/*} && d=${d:-/}
    if [[ ! ${seen[$d]} ]]; then
      seen[$d]=1; [[ -d $d && ! ( -w $d && -x $d ) ]] && { [[ $d == . ]] && d="this folder"; why="you may not change what is in $d"; return; }
    fi
    [[ -k $d && ( -e $p || -L $p ) && ! -O $p && ! -O $d ]] && { why="$p belongs to someone else"; return; }
  done
}

# ---- 3. Walking the line --------------------------------------------------------------------------------

_owl_mark() { local i; for (( i = ${#ways[@]}; i < ${#chg[@]}; i++ )); do ways[i]=$what; done; }   # each name in chg keeps its own what
_owl_count() { count=$(( ${#del[@]} + ${#over[@]} + ${#make[@]} + ${#chg[@]} + ${#moved[@]} + ${#back[@]} + ${#warn[@]} )); }

_owl_command() { # separator words... : one command from the line
  local sep=$1 cmd= neg= dead= before count n words=() redir=() m opened=() how=() w i rule asks= stdin= needs= unnamed= outside= alien= given= help= names=; shift
  (( $# )) || return
  _owl_count; before=$count; n=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]} ${#back[@]})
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
      [[ $1 != env ]] && root=1 sudo=1; outside=$1; shift
    elif [[ $1 == builtin ]]; then
      shift; [[ $1 == -- ]] && shift; (( $# )) || break
      _owl_expand "$1" || return; [[ $'\n'$(compgen -b)$'\n' == *$'\n'"${reply[0]}"$'\n'* ]] || { alien=${reply[0]}; set --; break; }
    elif [[ $1 == @(command|nohup|time|!) ]]; then [[ $1 == '!' ]] && neg=1; [[ $1 == nohup ]] && stdin=/dev/null outside=$1; shift
    elif [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]]; then
      (( $# == 1 )) && [[ $sep != '|' ]] && frozen="an earlier part of this line sets a variable first"; given+=" ${1%%[+=]*} "; shift
    else break; fi
  done
  if [[ $1 == @(for|while|until|if|then|else|elif|fi|do|done|case|esac|select|function|'{'|'}'|'[[') ]]; then why="loops and conditions are not covered yet"; return; fi
  while (( $# )) && [[ ! $cmd ]]; do                                        # $x can be empty, or hold several words: x="rm -f"
    _owl_expand "$1" || return; shift; (( ${#reply[@]} )) || continue
    cmd=${reply[0]##*/}; [[ $cmd ]] || break; reply=("${reply[@]:1}"); set -- "${reply[@]@Q}" "$@"
  done
  if [[ $frozen ]] && { _owl_knows "$cmd" || (( ${#redir[@]} )); }; then why=$frozen; return; fi
  [[ "${words[*]}" =~ \$\{[^}]*=|\$(\(\(|\[).*(=|\+\+|--) || $cmd == printf && "$*" == *-v* ]] && frozen="an earlier part of this line sets a variable first"
  last=unknown args=(); [[ $alien ]] && _owl_fails "$alien is not built into bash, so builtin will refuse"
  if [[ $cmd ]] && { [[ $mine == *" $cmd "* ]] || declare -F -- "$cmd" >/dev/null; }; then
    _owl_knows "$cmd" && { why="$cmd is a function of your own here"; return; }
    frozen="an earlier part of this line runs a function first"
  else
    case $cmd in
      cd)
        _owl_words "$@" || return; reply=("${flags[@]}" "${args[@]}")
        (( ${#reply[@]} )) || reply=("$HOME")                              # also for cd $x, when x is empty
        if [[ $outside ]]; then
          if type -P cd >/dev/null; then last=ok; else _owl_fails "cd is built into bash, so $outside cannot run it"; fi
        elif [[ $sep == @('|'|'&'|'|&') ]]; then :
        elif builtin cd -- "${reply[0]}" &>/dev/null; then last=ok
        elif [[ -d ${reply[0]} ]]; then _owl_fails "you may not open ${reply[0]}"
        else _owl_fails "there is no folder ${reply[0]}"; fi ;;
      true | : | echo | printf) last=ok ;;
      false) last=fail ;;
      export | declare | typeset | local | readonly | read | mapfile | readarray | unset | eval | source | . | set | shopt | pushd | popd | let | trap | exec | alias | unalias | getopts | umask)
        frozen="an earlier part of this line changes the shell first" ;;
      *) if _owl_knows "$cmd"; then _owl_load "$cmd" || return; rule=_owl_${cmd//[!a-zA-Z0-9_]/_} last=ok; $rule "$@"; fi ;;
    esac
  fi
  [[ ! $why && ! $root ]] && (( EUID )) && { _owl_allowed; [[ ! $why && $rule ]] && declare -F "${rule}_allowed" >/dev/null && "${rule}_allowed"; }
  [[ $why ]] && return
  [[ $neg ]] && case $last in ok) last=fail ;; fail) last=ok ;; esac
  _owl_mark; m=(${#del[@]} ${#over[@]} ${#make[@]} ${#chg[@]} ${#moved[@]} ${#warn[@]} ${#note[@]} ${#back[@]})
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
  _owl_knows "$cmd" || args=()
  _owl_once "$w" "${opened[@]}" "${args[@]}" || return; k=${keys[0]}
  for (( d = 1; d < ${#keys[@]}; d++ )); do
    p=${keys[d]}
    if (( d > ${#opened[@]} )); then                                       # bash opens it before the command looks at its files
      [[ $k/ == "$p"/* ]] && { why="$w is also among the files $cmd works on"; return; }
    elif [[ $p == "$k" ]]; then                                            # opened twice in this command, as in > a 2> a
      [[ -o noclobber || $op != '>>' && ${how[d-1]} == '>>' ]] && why="$w is opened twice here"; return
    fi
  done
  [[ $unnamed ]] && (( m[0] + m[3] > n[0] + n[3] )) && { why="$cmd may change $w too"; return; }
  opened+=("$w") how+=("$op")
  if [[ ! -e $w ]]; then make+=("$w")
  elif [[ $op == '>>' ]]; then chg+=("$w"); what='the end of'; _owl_mark
  elif [[ -o noclobber && $op != *'|' ]]; then _owl_dead "noclobber is on and $w exists"
  else over+=("$w"); note+=("> empties the file first"); fi
}
_owl_dead() { # reason : bash cannot open the file, so the whole command never starts
  del=("${del[@]:0:n[0]}" "${del[@]:m[0]}") over=("${over[@]:0:n[1]}" "${over[@]:m[1]}") make=("${make[@]:0:n[2]}" "${make[@]:m[2]}") chg=("${chg[@]:0:n[3]}" "${chg[@]:m[3]}") ways=("${ways[@]:0:n[3]}" "${ways[@]:m[3]}")
  back=("${back[@]:0:n[7]}" "${back[@]:m[7]}") moved=("${moved[@]:0:n[4]}" "${moved[@]:m[4]}") warn=("${warn[@]:0:n[5]}" "${warn[@]:m[5]}") note=("${note[@]:0:n[6]}" "${note[@]:m[6]}")
  _owl_fails "$1, so ${cmd:-this} will not run"; dead=1
}

_owl_main() {
  local seg=() args=() flags=() reply=() found=() del=() over=() make=() chg=() ways=() moved=() back=() warn=() note=() empty=() grave=() top=() old=() new=()
  local -A kind=() size=() swap=()
  local w IFS=$' \t\n' mine=                                         # words are still split with your own IFS
  for w in find stat diff sed tar git lsblk realpath ps pgrep command_not_found_handle; do
    declare -F "$w" >/dev/null && { mine+=" $w "; unset -f "$w"; }    # look things up with the real tools
  done
  local why= what= sudo= flat= walk= stay_on= more=0 lines=0 sample= i n=${#OWL_TOK[@]} steps=0 frozen= root= human= last=ok last_before=ok prev= count i0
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
  local c=$1 verb=$2 p files=0 links=0 dirs=0 bytes=0 ask=() s; shift 2; (( $# )) || return
  for p in "$@"; do
    case ${kind[$p]} in
      d) (( dirs++ )) ;;
      '') if [[ -d $p && ! -L $p ]]; then (( dirs++ )); else (( files++ )); [[ -f $p ]] && ask+=("$p"); fi ;;
      l) if [[ $verb == creates ]]; then (( links++ )); else (( files++, bytes += ${size[$p]:-0} )); fi ;;
      *) (( files++ )); (( bytes += ${size[$p]:-0} )) ;;
    esac
  done
  if (( ${#ask[@]} )); then while read -r s; do (( bytes += s )); done < <(stat -c %s -- "${ask[@]}" 2>/dev/null); fi
  s=$verb; (( more )) && s+=" at least"
  (( files )) && { s+=" $files file"; (( files > 1 )) && s+=s; }
  (( links )) && { (( files )) && { (( dirs )) && s+=, || s+=" and"; }; s+=" $links link"; (( links > 1 )) && s+=s; }
  (( files + links && dirs )) && s+=" and"
  (( dirs )) && { s+=" $dirs folder"; (( dirs > 1 )) && s+=s; }
  [[ $verb != creates && $verb != cuts* ]] && (( bytes )) && { _owl_human $bytes; s+=" ($human)"; }
  s+=":"
  for p in "${@:1:5}"; do while [[ $p == ./*[!/]* ]]; do p=${p#./}; p=${p#"${p%%[!/]*}"}; done; [[ -n $HOME && $HOME != / && $p == "$HOME"/* ]] && p="~/${p#"$HOME"/}"; s+=" $p "; done
  (( $# > 5 )) && s+=" and $(( $# - 5 )) more"
  _owl_say "$c" "${s% }"
}
_owl_print() {
  local w i s now later left
  if [[ $BASHOWL_RAW ]]; then                                   # for the tests
    [[ $why ]] && { printf 'why\t%s\n' "$why"; return; }
    for w in "${del[@]}"; do printf 'del\t%s\n' "$w"; done; for w in "${over[@]}"; do printf 'over\t%s\n' "$w"; done
    for w in "${make[@]}"; do printf 'make\t%s\n' "$w"; done; for i in "${!chg[@]}"; do printf 'chg\t%s\t%s\n' "${chg[i]}" "${ways[i]}"; done
    for (( i = 0; i < ${#moved[@]}; i += 2 )); do printf 'move\t%s\t%s\n' "${moved[i]}" "${moved[i+1]}"; done
    for (( i = 0; i < ${#back[@]}; i += 2 )); do printf 'back\t%s\t%s\n' "${back[i]}" "${back[i+1]}"; done
    (( more )) && printf 'more\n'
    for w in "${note[@]}"; do printf 'note\t%s\n' "$w"; done; for w in "${warn[@]}"; do printf 'warn\t%s\n' "$w"; done; return
  fi
  [[ $why == quiet ]] && return
  [[ $why ]] && { (( ${#empty[@]} )) && _owl_say r "${empty[0]} is empty here"
    (( ${#top[@]} )) && grave+=("includes top-level system folders: ${top[*]:0:6}")
    for w in "${grave[@]}"; do _owl_say r "$w"; done; _owl_say d "no preview: $why"; return; }
  for w in "${warn[@]}"; do _owl_say r "$w"; done
  _owl_line r deletes "${del[@]}"
  if (( ${#moved[@]} == 2 )); then _owl_say p "moves ${moved[0]} to ${moved[1]}"
  elif (( ${#moved[@]} == 4 )) && [[ ${moved[0]} == "${moved[3]}" ]]; then _owl_say p "${moved[0]} and ${moved[1]} change places"
  elif (( ${#moved[@]} )); then _owl_say p "moves $(( ${#moved[@]} / 2 )) items to ${moved[1]%/*}/"; fi
  _owl_line r overwrites "${over[@]}"
  if (( ${#back[@]} == 2 )); then _owl_say g "keeps the old ${back[0]#./} as ${back[1]#./}"
  elif (( ${#back[@]} )); then _owl_say g "keeps $(( ${#back[@]} / 2 )) old files under new names, such as ${back[1]#./}"; fi
  _owl_line g creates "${make[@]}"
  while (( ${#chg[@]} )); do                                               # one row for each kind of change
    what=${ways[0]} now=() later=() left=()
    for i in "${!chg[@]}"; do if [[ ${ways[i]} == "$what" ]]; then now+=("${chg[i]}"); else later+=("${chg[i]}") left+=("${ways[i]}"); fi; done
    chg=("${later[@]}") ways=("${left[@]}")
    if [[ $what == 'the text of' ]] && (( lines )); then
      s="changes $lines line"; (( lines > 1 )) && s+=s; s+=" in ${#now[@]} file"; (( ${#now[@]} > 1 )) && s+=s
      _owl_say y "$s: ${now[*]:0:5}"
      (( ${#old[@]} )) && _owl_say r "  - ${old[0]}"; (( ${#new[@]} )) && _owl_say g "  + ${new[0]}"
    elif [[ $what == @(throws|cuts|empties)* ]]; then _owl_line r "$what" "${now[@]}"
    else _owl_line y "changes $what" "${now[@]}"; fi
  done
  for w in "${note[@]:0:3}"; do _owl_say d "$w"; done
}
END_OF_THIS_PART
}
file_rules() { # folder : one file for each command
cat > "$1/chgrp.bash" <<'END_OF_THIS_PART' || return
# chgrp: gives files another group
# kind: 1
# options: -R, -c, -v, -f, -h, -H, -L, -P, --recursive, --changes, --verbose, --silent, --quiet, --dereference, --no-dereference,
#     --preserve-root, --no-preserve-root, --reference=b.log
# declined: -R -L -h
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old closed; echo 1 > old/c.log; ln -s ../b.log old/link.log; ln -s a.log link; ln -s nowhere lost; echo x > 'my file'; chmod 0 closed
# examples:
#   $ chgrp 1 link
#   you are not in that group, so chgrp will refuse
#   $ sudo chgrp 1 a.log
#   changes the group of 1 file (10 B): a.log
#   $ sudo chgrp 1 a.log b.log ./a.log
#   changes the group of 2 files (21 B): a.log  b.log
#   $ sudo chgrp 1 link
#   changes the group of 1 file (10 B): a.log
#   $ sudo chgrp -h 1 link
#   changes the group of 1 file (5 B): link
#   $ sudo chgrp -R 1 old
#   changes the group of 2 files and 1 folder (10 B): old  old/link.log  old/c.log
#   $ sudo chgrp -R -H 1 old
#   no preview: old/link.log is a link, and -H changes the file behind it
#   $ chgrp "" a.log
#   $ chgrp 1x a.log
#   there is no group 1x
#   $ chgrp --reference=b.log a.log
#   $ chgrp 1 nofile
#   nofile does not exist
#   $ chgrp 1 *.txt
#   nothing matches *.txt
#   $ chgrp 1 lost
#   lost is a broken link, so chgrp cannot change it
#   $ sudo chgrp 1 "my file"
#   changes the group of 1 file (2 B): my file
#   $ chgrp 1 closed/x
#   no preview: you may not look inside closed
#   $ chgrp 1 /etc/passwd
#   /etc/passwd belongs to someone else, so chgrp will refuse it

_owl_chgrp() { _owl_load chown && { local group=1; _owl_change_owner "$@"; }; }
END_OF_THIS_PART
cat > "$1/chmod.bash" <<'END_OF_THIS_PART' || return
# chmod: changes who may read, write and run files
# kind: 1
# options: -R, -c, -v, -f, --recursive, --changes, --verbose, --silent, --quiet, --reference=b.log, --preserve-root, --no-preserve-root,
#     --rec, -h, -H, -L, -P, --dereference, --no-dereference
# declined: none
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old closed; echo 1 > old/c.log; ln -s ../a.log old/link.log; ln -s nowhere lost; echo x > 'my file'; echo y > ./-odd; chmod 644 *.log old/c.log my* ./-odd; chmod 755 old; chmod 0 closed
# examples:
#   $ chmod 600 a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod 644 a.log
#   $ chmod +x a.log b.log
#   changes permissions on 2 files (21 B): a.log  b.log
#   $ chmod u=rw,go= a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod g=u old/link.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod 777 a.log
#   777 lets every user on this machine change them
#   changes permissions on 1 file (10 B): a.log
#   $ chmod -R 700 old
#   changes permissions on 1 file and 1 folder (2 B): old  old/c.log
#   $ chmod 600 old old/c.log
#   changes permissions on 1 folder: old
#   old is closed by then, so chmod cannot reach old/c.log
#   $ chmod -R a-x old
#   changes permissions on 1 folder: old
#   this closes old to you too, so chmod cannot go inside
#   $ chmod 600 a.log ./a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod --reference=old a.log
#   changes permissions on 1 file (10 B): a.log
#   $ chmod a.log 600
#   a.log is not a mode, so chmod will refuse
#   $ chmod 644 nofile
#   nofile does not exist
#   $ chmod 600 *.txt
#   nothing matches *.txt
#   $ chmod 600 lost
#   lost is a broken link, so chmod cannot change it
#   $ chmod 600 "my file"
#   changes permissions on 1 file (2 B): my file
#   $ chmod -- 600 -odd
#   changes permissions on 1 file (2 B): -odd
#   $ chmod 600 closed/x
#   no preview: you may not look inside closed
#   $ chmod -x a.log -R old
#   changes permissions on 1 folder: old
#   this closes old to you too, so chmod cannot go inside
#   $ chmod 600 /etc/passwd
#   /etc/passwd belongs to someone else, so chmod will refuse it

# What these commands share with chown, chgrp, mkdir, mkfifo and mknod is here too.

# Reads a mode such as 644 or u+x,go= into mc, five numbers for each step: what to do, who, which bits, the bits it names, and how to
# take them. This is how chmod itself works (modechange.c in gnulib). Fails when it is not a mode.
_owl_mode() {
  local m=$1 who op bits v named how; mc=()
  if [[ $m =~ ^[0-7]+$ ]]; then
    (( ${#m} < 20 && 8#$m <= 07777 )) || return
    named=07777; (( ${#m} < 5 )) && named=$(( 8#$m & 06000 | 01777 ))      # 755 leaves the setuid and setgid bits of a folder alone, 00755 doesn't
    mc=(= 07777 $(( 8#$m )) $named -); return
  fi
  while :; do
    [[ $m =~ ^([ugoa]*)([-+=].*)$ ]] || return
    who=0 m=${BASH_REMATCH[2]}
    case ${BASH_REMATCH[1]} in *a*) who=07777 ;; *)
      [[ ${BASH_REMATCH[1]} == *u* ]] && who=$(( who | 04700 )); [[ ${BASH_REMATCH[1]} == *g* ]] && who=$(( who | 02070 )); [[ ${BASH_REMATCH[1]} == *o* ]] && who=$(( who | 01007 )) ;;
    esac
    while [[ $m =~ ^([-+=])([0-7]+|[ugo]|[rwxXst]*)(.*)$ ]]; do
      op=${BASH_REMATCH[1]} bits=${BASH_REMATCH[2]} m=${BASH_REMATCH[3]} v=0 named= how=-
      case $bits in
        [0-7]*) (( who == 0 && ${#bits} < 20 && 8#$bits <= 07777 )) && [[ $m == '' || $m == ,* ]] || return; who=07777 v=$(( 8#$bits )) named=07777 ;;
        u) v=0700 how=copy ;; g) v=070 how=copy ;; o) v=07 how=copy ;;
        *) [[ $bits == *r* ]] && v=$(( v | 0444 )); [[ $bits == *w* ]] && v=$(( v | 0222 )); [[ $bits == *x* ]] && v=$(( v | 0111 ))
           [[ $bits == *s* ]] && v=$(( v | 06000 )); [[ $bits == *t* ]] && v=$(( v | 01000 )); [[ $bits == *X* ]] && how=X ;;
      esac
      mc+=("$op" $who $(( v )) ${named:-$(( who ? who & v : v ))} $how)
    done
    [[ $m ]] || return 0
    [[ $m == ,* ]] || return; m=${m#,}
  done
}
# _owl_adjust MODE FOLDER UMASK : what mc makes of this mode, into new. FOLDER is 1 for a folder.
_owl_adjust() {
  local i v w omit; new=$1
  for (( i = 0; i < ${#mc[@]}; i += 5 )); do
    w=$(( ${mc[i+1]} )) v=$(( ${mc[i+2]} )) omit=$(( $2 ? 06000 & ~${mc[i+3]} : 0 ))
    case ${mc[i+4]} in
      copy) v=$(( v & new )); v=$(( v | (v & 0444 ? 0444 : 0) | (v & 0222 ? 0222 : 0) | (v & 0111 ? 0111 : 0) )) ;;
      X) (( new & 0111 || $2 )) && v=$(( v | 0111 )) ;;
    esac
    v=$(( v & (w ? w : ~$3) & ~omit ))
    case ${mc[i]} in
      =) new=$(( new & ((w ? 07777 & ~w : 0) | omit) | v )) ;;
      +) new=$(( new | v )) ;;
      -) new=$(( new & ~v )) ;;
    esac
  done
}

# _owl_walk RULE names... : calls RULE for every file chmod or chown would come to, in their order, with its facts: p the name, t the type
# (d, f, l ...), m the mode, u and g the owner and group, s the size, ino a number of its own, top whether it was named on the line, and link
# whether it was reached through a link. With rec it goes into folders, and follow says through which links, as in find: P none, H the named ones, L all.
# RULE sets skip to a folder that is not entered. For a plain file it can leave an answer in like[$m,$u,$g], a what or - for no change, which
# then holds for the next file with the same facts. That keeps folders with thousands of files fast. been has the files seen so.
_owl_walk() {
  local rule=$1 show sig p t m u g s ino top link skip= d a=() real=() k=-1 count=0; local -A like=() been=(); shift
  for p in "$@"; do
    [[ -e $p || -L $p ]] || { _owl_missing "$p"; [[ $why ]] && return; continue; }
    [[ $p == [-\(\),!]* ]] && p=./$p; a+=("$p")
  done
  (( ${#a[@]} )) || return 0
  (( ${#a[@]} > 1 )) || [[ -L ${a[0]} ]] && { _owl_real "${a[@]}" || return; }
  while IFS=$'\t' read -r -d '' d t ino m s u g p; do
    if (( ++count > BASHOWL_LIMIT )); then more=1; [[ $last == fail ]] || last=maybe; break; fi
    top= link=; if [[ $d == 0 ]]; then top=1 skip= ; (( k++ )); elif [[ $skip && $p == "${skip%/}"/* ]]; then continue; fi
    [[ $t != l && ( $top || $follow == L ) && -L $p ]] && link=1
    if [[ $t == f && ! $link && ${like[$m,$u,$g]} && ! ${been[$ino]} ]] && [[ -w $p || ${like[$m,$u,$g]} == - ]]; then
      if [[ ! ${shut[*]} ]]; then
        been[$ino]=1; [[ ${like[$m,$u,$g]} == - ]] || { chg+=("$p") ways+=("${like[$m,$u,$g]}") kind[$p]=f size[$p]=$s; }
        continue
      fi
    fi
    sig=$m,$u,$g m=$(( 8#$m )); $rule; [[ $why ]] && return
  done < <(find -$follow "${a[@]}" ${rec:--maxdepth 0} -printf '%d\t%y\t%D:%i\t%m\t%s\t%U\t%G\t%p\0' 2>/dev/null)
  (( count )) || why="these files could not be looked up"
}
_owl_shows() { # the name to show, into show: for a link that was named, the file it leads to
  show=$p; [[ $top && $link && ${real[k]} ]] && show=${real[k]#"$PWD"/}; kind[$show]=$t size[$show]=$s
}

_owl_chmod_one() {
  local w old new naive key=
  if [[ $top && ${shut[*]} ]]; then                                        # chmod works through its names in order, so an earlier one may have closed this
    w=${real[k]}; while [[ $w == */* ]]; do w=${w%/*}; [[ $w && ${shut[$w]} ]] && { _owl_fails "${shut[$w]} is closed by then, so chmod cannot reach $p"; skip=$p; return; }; done
    [[ $p == */* ]] && { _owl_plain "$p" "${real[k]}" || { _owl_through "$p" && { skip=$p; return; }; }; }
  fi
  if [[ $t == l ]]; then                                                   # Linux has no permissions for a link itself
    if [[ $opts == *h* || $rec && $follow == P ]]; then return
    elif [[ $top || $follow == L ]]; then _owl_fails "$p is a broken link, so chmod cannot change it"
    elif [[ $rec && $opts == *D* ]]; then why="$p is a link, and --dereference with -R is not covered yet"; fi
    return
  fi
  [[ ${been[$ino]} ]] && return                                            # once more, with the same mode: nothing new
  old=${now[$ino]:-$m}; [[ $t == d ]] && key=1
  if [[ $opts == *h* && $link ]]; then [[ $t == d ]] || return; new=$old      # the link stays as it is, and so does what it leads to
  elif [[ $me != 0 && $u != "$me" ]]; then (( theirs++ )) || their=$p; new=$old
  else
    if [[ ! ${done[$key,$old]} ]]; then
      _owl_adjust $old ${key:-0} 0; naive=$new; _owl_adjust $old ${key:-0} $mask
      w=$new; (( new & ~naive )) && [[ $modeopt ]] && odds[$key,$old]=1
      _owl_adjust $w ${key:-0} $mask; (( new == w )) && same[$key,$old]=1; done[$key,$old]=$w   # is a second time without effect?
    fi
    new=${done[$key,$old]}
    [[ ${odds[$key,$old]} ]] && odd=1
    (( new & 02000 && me )) && ! _owl_member "$g" && new=$(( new & ~02000 ))   # Linux drops this bit when you are not in the file's group
  fi
  if (( new != old )); then
    _owl_stuck && return; [[ ${now[$ino]} && $t == d ]] && (( new & 0100 && ! (old & 0100) )) && { why="$p changes twice here"; return; }
    if [[ ${now[$ino]} || ! ${same[$key,$old]} ]]; then                    # only known at the end
      [[ ${first[$ino]} ]] || { first[$ino]=$m; order+=("$ino"); _owl_shows; path[$ino]=$show; }
    else
      _owl_shows; chg+=("$show") ways+=("$what"); (( new & 2 && ! (new & 01000) )) && open=1
    fi
    now[$ino]=$new
  fi
  if [[ $t == f && ${same[$key,$m]} && ( $me == 0 || $u == "$me" ) ]] && (( now[$ino] ? now[$ino] == new : 1 )); then
    been[$ino]=1; [[ $link ]] || (( new & 06000 )) || { like[$sig]=-; (( new != m )) && like[$sig]=$what; }
  fi
  [[ $t == d ]] || return
  w=; if (( ! me )); then [[ $rec && ( $EUID -ne 0 ) && ! ( -r $p && -x $p ) ]] && more=1; return; fi
  if [[ $u == "$me" ]]; then
    (( new & 0100 )) || { if [[ $top ]]; then w=${real[k]}; else w=$(realpath -- "$p"); fi; shut[${w:-/}]=$p; w=1; }
    (( new & 0400 )) || w=2
    [[ $rec ]] || return
    if [[ $w ]]; then
      skip=$p; [[ $w == 1 ]] && _owl_empty "$p" || _owl_fails "$( (( new != old )) && echo "this closes $p to you too, so" || echo "$p is closed to you, so") chmod cannot go inside"
    elif [[ ! -r $p || ! -x $p ]]; then more=1; fi                          # it opens by then, but for now nobody can look inside
  elif [[ $rec && ! ( -r $p && -x $p ) ]]; then skip=$p; _owl_fails "you may not look inside $p"; fi
}
_owl_through() { # path : does it lead through a folder that is closed by then, by way of a link or ..?
  local d=$1 f
  while [[ $d == */* ]]; do
    d=${d%/*}; for f in "${!shut[@]}"; do [[ ${d:-/} -ef $f ]] && { _owl_fails "${shut[$f]} is closed by then, so chmod cannot reach $1"; return 0; }; done
  done
  return 1
}
_owl_stuck() { # something you could change, but not written to either: a read-only disk, or a file locked with chattr
  [[ ! -w $p && $t != l ]] && (( EUID == 0 || u == EUID && m & 0200 )) && why="$p cannot be changed: its disk is read-only, or the file is locked"
}
_owl_member() { [[ $groups ]] || groups=" $(command id -G) "; [[ $groups == *" $1 "* ]]; }   # are you in this group?
_owl_can() { # the number of a right, from capabilities(7). Has root got it? 0 yes, 1 only for what belongs to its container, 2 no
  local k v w
  while read -r k v; do [[ $k == CapBnd: ]] && break; done 2>/dev/null </proc/self/status
  [[ $k == CapBnd: ]] && (( ! (16#$v >> $1 & 1) )) && return 2
  read -r k v w 2>/dev/null </proc/self/uid_map && [[ "$k $v $w" != '0 0 4294967295' ]] && return 1
  return 0
}
_owl_dropped() { # dropped files, the first is drops, lose the setuid or setgid bit
  (( ! dropped )) || warn+=("$drops$( (( dropped > 1 )) && echo " and $(( dropped - 1 )) more") will no longer run with the rights of its owner or group")
}
_owl_others() { # how many files belong to others
  (( theirs )) || return; last=fail
  if (( theirs == 1 )); then note+=("$their belongs to someone else, so $cmd will refuse it"); else note+=("$theirs of these belong to someone else, so $cmd will refuse them"); fi
}

_owl_chmod() {
  needs=checked what='permissions on'
  local w open= mode= modeopt= only= opts words=() mc=() rec= follow=H here=$PWD groups= theirs=0 their= odd= me=$EUID mask=$(( 8#$(umask) )) order=() ino old
  local -A val=() shut=() now=() done=() same=() odds=() first=() path=()
  [[ $root ]] && me=0 mask=$(( mask | 022 ))                                # sudo adds 022 to the umask
  _owl_all "$@" || return
  for w in "${reply[@]}"; do                                               # the mode is the first name, or something like -x anywhere
    if [[ ! $only && $w == -?* && $w != -- && $w != *[!-+=,ugoarwxXst0-7]* ]]; then modeopt=1 mode+=${mode:+,}$w
    else [[ $w == -- ]] && only=1; words+=("$w"); fi
  done
  _owl_options RcvfhHLP 'recursive/R changes/c verbose/v silent/f quiet/f dereference/D no-dereference/h preserve-root/p no-preserve-root/n reference/r:' "${words[@]}" || return
  if [[ $opts == *[hHLPD]* ]] && [[ $(LC_ALL=C command chmod --help 2>/dev/null) != *--no-dereference* ]]; then
    _owl_fails "the chmod on this computer is too old for -h, -H, -L, -P and --dereference"; return
  fi
  if [[ $opts == *r* ]]; then
    [[ $modeopt ]] && { _owl_fails "chmod takes a mode or --reference, not both"; return; }
    w=${val[r]}; [[ -e $w ]] || { _owl_missing "$w"; return; }
    mode=$(stat -L -c %a -- "$w"); mc=(= 07777 $(( 8#$mode )) 07777 -)
  else
    [[ $modeopt ]] || { mode=${args[0]}; args=("${args[@]:1}"); }
    [[ $mode || ${#args[@]} -gt 0 ]] || { last=fail; return; }
    _owl_mode "$mode" || { _owl_fails "${mode:-an empty word} is not a mode, so chmod will refuse"; return; }
  fi
  (( ${#args[@]} )) || { last=fail; return; }
  w=${opts//[!hD]/}; w=${w: -1}; opts=${opts//[hD]/}$w; w=${opts//[!HLP]/}    # the last one counts
  if [[ $opts == *R* ]]; then
    rec=-noleaf; follow=${w: -1}; follow=${follow:-H}
    [[ $follow == P && $opts == *D* ]] && { _owl_fails "chmod -R --dereference needs -H or -L"; return; }
    w=${opts//[!pn]/}; [[ ${w: -1} == p ]] && for w in "${args[@]}"; do [[ $w -ef / ]] && { why="--preserve-root with / is not covered yet"; return; }; done
  fi
  _owl_enough; _owl_walk _owl_chmod_one "${args[@]}"; [[ $why ]] && return
  _owl_others
  [[ $odd ]] && last=fail                                                   # the umask holds some of it back, and chmod calls that an error
  for ino in "${order[@]}"; do
    (( now[$ino] == first[$ino] )) && continue
    chg+=("${path[$ino]}"); (( now[$ino] & 2 && ! (now[$ino] & 01000) )) && open=1
  done
  [[ $open ]] && warn+=("${mode:-this} lets every user on this machine change them")
}
END_OF_THIS_PART
cat > "$1/chown.bash" <<'END_OF_THIS_PART' || return
# chown: gives files another owner or group
# kind: 1
# options: -R, -c, -v, -f, -h, -H, -L, -P, --recursive, --changes, --verbose, --silent, --quiet, --dereference, --no-dereference,
#     --from=:5, --preserve-root, --no-preserve-root, --reference=b.log
# declined: --from=1 --from=2
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old closed; echo 1 > old/c.log; ln -s ../b.log old/link.log; ln -s a.log link; ln -s nowhere lost; echo x > 'my file'; cp a.log tool; chmod 4755 tool; chmod 0 closed
# examples:
#   $ chown 1 a.log
#   only root may give files to someone else, so chown will refuse
#   $ sudo chown 1 a.log
#   changes the owner of 1 file (10 B): a.log
#   $ sudo chown 1:1 a.log b.log ./a.log
#   changes the owner and group of 2 files (21 B): a.log  b.log
#   $ sudo chown :1 link
#   changes the group of 1 file (10 B): a.log
#   $ sudo chown -h 1 link
#   changes the owner of 1 file (5 B): link
#   $ sudo chown -R 1 old
#   changes the owner of 2 files and 1 folder (10 B): old  old/link.log  old/c.log
#   $ sudo chown -R -H 1 old
#   no preview: old/link.log is a link, and -H changes the file behind it
#   $ sudo chown -R -L 1 old
#   changes the owner of 2 files and 1 folder (13 B): old  old/link.log  old/c.log
#   $ sudo chown 1 tool
#   tool will no longer run with the rights of its owner or group
#   changes the owner of 1 file (10 B): tool
#   $ sudo chown 1. a.log
#   no preview: write 1:, with a : instead of the dot
#   $ sudo chown --from=1 2 a.log
#   $ chown : a.log
#   $ chown 1x a.log
#   there is no user 1x
#   $ chown 1: a.log
#   1: needs a group after the :, so chown will refuse
#   $ chown --reference=b.log a.log
#   $ chown 1 nofile
#   nofile does not exist
#   $ chown 1 *.txt
#   nothing matches *.txt
#   $ chown 1 lost
#   lost is a broken link, so chown cannot change it
#   $ sudo chown 1 "my file"
#   changes the owner of 1 file (2 B): my file
#   $ chown 1 closed/x
#   no preview: you may not look inside closed
#   $ chown 1 /etc/passwd
#   /etc/passwd belongs to someone else, so chown will refuse it

# The number of a user or group, into id, and a user's own group into login. Reads only the files in /etc: asking further could need the network.
_owl_id() { # passwd or group, name or number
  local l _ from=; id= login=
  if [[ $2 != +* ]]; then
    while IFS=: read -r l _ id login _; do [[ $l == "$2" ]] && return; done < "/etc/$1"
    while read -r l from; do [[ $l == "$1:" ]] && break; from=files; done 2>/dev/null </etc/nsswitch.conf
    [[ ${from:-files} =~ ^files[[:space:]]*(#.*)?$ || $2 == [0-9]* ]] || { why="$2 is not in /etc/$1, and bashowl does not ask anywhere else"; return 1; }
  fi
  id= login=
  [[ $2 =~ ^\+?0*([0-9]{1,10})$ ]] && (( BASH_REMATCH[1] < 4294967295 )) && { id=${BASH_REMATCH[1]}; return; }
  _owl_fails "there is no $([[ $1 == group ]] && echo group || echo user) ${2:-with an empty name}"; return 1
}
# OWNER:GROUP, either may be missing : their numbers into uid and gid
_owl_owner() {
  local id login a=${1%%:*} b=; uid= gid=; [[ $1 == *:* ]] && b=${1#*:}
  if [[ $a ]]; then
    if [[ $1 != *:* && $a == ?*.* ]] && ! while IFS=: read -r id login; do [[ $id == "$a" ]] && break; done </etc/passwd; then why="write ${a%%.*}:${a#*.}, with a : instead of the dot"; return 1; fi
    _owl_id passwd "$a" || return; uid=$id
    if [[ $1 == *: ]]; then [[ $login ]] || { _owl_fails "$1 needs a group after the :, so $cmd will refuse"; return 1; }; gid=$login; fi
  fi
  [[ ! $b ]] || { _owl_id group "$b" && gid=$id; }
}

_owl_chown_one() {
  local nu ng drop=
  if [[ $rec && $t == d ]] && ! [[ -r $p && -x $p ]]; then
    if (( ! me )); then (( EUID )) && more=1
    else
      skip=$p; if [[ -r $p ]]; then _owl_empty "$p" || _owl_fails "you may not look inside $p"; else _owl_fails "you may not look inside $p"; return; fi
    fi
  fi
  [[ $link && $opts == *h* ]] && { why="$p is a link, and -h with -$follow is not covered yet"; return; }
  [[ ${been[$ino]} ]] && return
  if [[ $t == l && $opts != *h* && ! ( $rec && $follow == P ) ]]; then
    if [[ -e $p ]]; then why="$p is a link, and -H changes the file behind it"; else _owl_fails "$p is a broken link, so $cmd cannot change it"; fi; return
  fi
  [[ $from ]] && { [[ $from_u && $u != "$from_u" || $from_g && $g != "$from_g" ]] && return; }
  been[$ino]=1 nu=${uid:-$u} ng=${gid:-$g}
  [[ $t != [dl] ]] && (( m & 04000 || (m & 02010) == 02010 )) && drop=1     # Linux then takes these bits away, even when the owner stays the same
  if (( me && u != me )); then [[ $uid$gid || $drop ]] && { (( theirs++ )) || their=$p; }; return; fi
  if (( me )); then
    [[ $nu == "$u" ]] || { (( gives++ )) || note+=("only root may give files to someone else, so $cmd will refuse"); last=fail; return; }
    [[ $ng == "$g" ]] || _owl_member "$ng" || { (( gives++ )) || note+=("you are not in that group, so $cmd will refuse"); last=fail; return; }
    [[ $t != [dl] && ! $drop ]] && (( m & 02000 )) && ! _owl_member "$g" && { why="$p belongs to a group you are not in"; return; }
  fi
  [[ $nu != "$u" || $ng != "$g" || $drop ]] || { [[ $link ]] || like[$sig]=-; return; }
  _owl_stuck && return
  _owl_shows; chg+=("$show")
  if [[ $nu == "$u" && $ng == "$g" ]]; then what='permissions on'
  elif [[ $nu == "$u" ]]; then what='the group of'; elif [[ $ng == "$g" ]]; then what='the owner of'; else what='the owner and group of'; fi
  _owl_mark; [[ $link || $drop ]] || like[$sig]=$what
  [[ $drop ]] && { (( dropped++ )) || drops=$show; }
}

_owl_change_owner() { # for chown, and for chgrp with group set
  _owl_load chmod || return; needs=checked
  local w opts uid= gid= from= from_u= from_g= rec= follow=P groups= theirs=0 their= gives=0 dropped=0 drops= me=$EUID
  local -A val=()
  [[ $root ]] && me=0
  _owl_all "$@" && _owl_options cvfhRHLP "recursive/R changes/c verbose/v silent/f quiet/f dereference/D no-dereference/h preserve-root/p no-preserve-root/n reference/r: from/F:" "${reply[@]}" || return
  _owl_twice F && return
  if [[ $group && $opts == *F* && $(LC_ALL=C command chgrp --help 2>/dev/null) != *--from=* ]]; then
    _owl_fails "the chgrp on this computer is too old for --from"; return
  fi
  if [[ $opts == *r* ]]; then
    w=${val[r]}; [[ -e $w ]] || { _owl_missing "$w"; return; }
    [[ $group ]] || uid=$(stat -L -c %u -- "$w"); gid=$(stat -L -c %g -- "$w")
  else
    (( ${#args[@]} > 1 )) || { last=fail; return; }
    if [[ ! $group ]]; then _owl_owner "${args[0]}" || return
    elif [[ ${args[0]} ]]; then local id login; _owl_id group "${args[0]}" || return; gid=$id; fi
    args=("${args[@]:1}")
  fi
  (( ${#args[@]} )) || { last=fail; return; }
  if [[ $opts == *F* ]]; then
    from_u=$uid from_g=$gid; _owl_owner "${val[F]}" || return
    from=1 w=$uid uid=$from_u from_u=$w w=$gid gid=$from_g from_g=$w
  fi
  w=${opts//[!hD]/}; w=${w: -1}; opts=${opts//[hD]/}$w; w=${opts//[!HLP]/}
  if [[ $opts == *R* ]]; then
    rec=-noleaf follow=${w: -1}; follow=${follow:-P}
    [[ $follow == P && $opts == *D* ]] && { _owl_fails "$cmd -R --dereference needs -H or -L"; return; }
    w=${opts//[!pn]/}; [[ ${w: -1} == p ]] && for w in "${args[@]}"; do [[ $w -ef / ]] && { why="--preserve-root with / is not covered yet"; return; }; done
  elif [[ $opts != *h* ]]; then follow=H; fi
  _owl_enough; _owl_walk _owl_chown_one "${args[@]}"; [[ $why ]] && return
  _owl_others
  _owl_dropped
}
_owl_chown() { local group=; _owl_change_owner "$@"; }
END_OF_THIS_PART
cat > "$1/cp.bash" <<'END_OF_THIS_PART' || return
# cp: copies files and folders
# kind: 1
# options: -a, -b, -d, -f, -H, -i, -l, -L, -n, -p, -P, -r, -R, -s, -S .bak, -t old, -T, -u, -v, -x, -Z, --archive, --attributes-only, --backup,
#     --backup=numbered, --context, --copy-contents, --debug, --dereference, --force, --interactive, --keep-directory-symlink, --link, --no-clobber, --no-dereference,
#     --no-preserve=mode, --no-target-directory, --one-file-system, --parents, --preserve, --preserve=mode, --recursive, --reflink=auto,
#     --remove-destination, --sparse=never, --strip-trailing-slashes, --suffix=.bak, --symbolic-link, --target-directory=old, --update, --update=none, --verbose
# declined: --reflink, --reflink=always, -n --backup
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/sub; echo x > old/a.log; echo 1 > 'my file'; ln -s a.log link; ln -s nowhere lost; touch -d 2020-01-01 b.log; echo 7 > tool; chmod 4755 tool
# examples:
#   $ cp a.log tool
#   tool will no longer run with the rights of its owner or group
#   overwrites 1 file (2 B): tool
#   $ cp a.log c.log
#   creates 1 file: c.log
#   $ cp a.log b.log
#   overwrites 1 file (11 B): b.log
#   $ cp a.log b.log old
#   overwrites 1 file (2 B): old/a.log
#   creates 1 file: old/b.log
#   $ cp 'my file' new
#   creates 1 file: new
#   $ cp -b a.log b.log
#   keeps the old b.log as b.log~
#   creates 1 file: b.log
#   $ cp -u b.log a.log
#   a.log is not older, so -u leaves it alone
#   $ cp -u a.log b.log
#   overwrites 1 file (11 B): b.log
#   $ cp -n a.log b.log
#   b.log exists, so -n leaves it alone
#   $ cp -r old new
#   creates 1 file and 2 folders: new  new/a.log  new/sub
#   $ cp old new
#   old is a folder, so cp skips it without -r
#   $ cp -r old/. new
#   creates 1 file and 2 folders: new  new/a.log  new/sub
#   $ cp --parents old/a.log old/sub
#   creates 1 file and 1 folder: old/sub/old  old/sub/old/a.log
#   $ cp -l a.log new
#   creates 1 file: new
#   $ cp -s a.log new
#   creates 1 link: new
#   $ cp -s a.log old/new
#   -s makes links to a relative name only in this folder, so cp will refuse
#   $ cp -P link new
#   creates 1 link: new
#   $ cp b.log link
#   overwrites 1 file (10 B): a.log
#   link is a link, so the file it points to changes
#   $ cp lost new
#   lost is a broken link, so cp cannot copy it
#   $ cp a.log lost
#   lost is a broken link, so cp will not write through it
#   $ cp -r old old/sub
#   no preview: this copies a folder into itself
#   $ cp a.log a.log
#   a.log and a.log are the same file
#   $ cp nofile old
#   nofile does not exist
#   $ cp a.log nofolder/
#   nofolder/ is not a folder, so cp will refuse
#   $ cp --attributes-only a.log b.log
#   b.log keeps its text, because of --attributes-only

_owl_cp() {
  _owl_load mv && _owl_getopt 'a/archive /attributes-only b/backup:: /copy-contents /debug d/ f/force H/ i/interactive l/link L/dereference n/no-clobber
    P/no-dereference p/ /preserve:: /no-preserve: /parents /path rR/recursive /reflink:: /remove-destination /sparse: /strip-trailing-slashes
    s/symbolic-link S:/suffix: t:/target-directory: T/no-target-directory u/update:: v/verbose /keep-directory-symlink x/one-file-system
    Z/context::' "$@" || return
  local lead= compare= copy_contents= mounted= mounts=(); _owl_has '' copy-contents && copy_contents=1
  _owl_has '' context && [[ -e /sys/fs/selinux/enforce && "${flags[*]}" == *--context=* ]] && { why="--context is not covered yet"; return; }
  _owl_place cp
  [[ ! $why && ! $root ]] && (( EUID )) && ! _owl_has '' attributes-only && ! _owl_keeps_mode && _owl_loses_rights
}
_owl_keeps_mode() { # do the copies get the permissions of the sources?
  local f keep=; for f in "${flags[@]}"; do
    case $f in --archive | -p | --preserve) keep=1 ;; --preserve=*) [[ $f == *[=,]@(m|a)* ]] && keep=1 ;; --no-preserve=*) [[ $f == *[=,]@(m|a)* ]] && keep= ;; esac
  done; [[ $keep ]]
}
END_OF_THIS_PART
cat > "$1/dd.bash" <<'END_OF_THIS_PART' || return
# dd: copies a file or a disk, block by block
# kind: 1
# options: if=a.log, of=b.log, bs=1, ibs=1, obs=1, cbs=1, count=1, skip=1, iseek=1, iflag=fullblock, status=none, conv=fsync,
#     conv=sync
# declined: seek=1, oseek=1, oflag=append, conv=notrunc, conv=nocreat, conv=excl
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old
# examples:
#   $ dd if=a.log of=b.log
#   overwrites 1 file (11 B): b.log
#   $ dd if=a.log of=c.log
#   creates 1 file: c.log
#   $ dd if=a.log of=a.log
#   no preview: dd would read and write the same file
#   $ dd if=nofile of=b.log
#   nofile does not exist
#   $ dd if=old of=c.log
#   creates 1 file: c.log
#   old is a folder, so dd has nothing to copy
#   $ dd if=a.log of=old
#   old is a folder, so dd will stop
#   $ dd if=a.log of=nofolder/x
#   there is no folder nofolder, so dd will stop
#   $ dd if=a.log of=/dev/null
#   $ dd if=a.log
#   $ dd if=a.log of=b.log conv=notrunc
#   no preview: writing into part of a file is not covered yet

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
END_OF_THIS_PART
cat > "$1/find.bash" <<'END_OF_THIS_PART' || return
# find: looks for files, and deletes them with -delete
# kind: 1
# options: -delete, -name '*.log', -iname '*.LOG', -path './*', -ipath './*', -regex '.*log', -iregex '.*LOG', -type f, -xtype l,
#     -lname x, -ilname x, -size +1k, -perm 644, -user root, -group root, -uid 0, -gid 0, -newer a.log, -anewer a.log,
#     -cnewer a.log, -mtime +1, -atime +1, -ctime +1, -mmin +1, -amin +1, -cmin +1, -used 1, -inum 1, -samefile a.log,
#     -fstype ext4, -maxdepth 1, -mindepth 1, -depth, -prune, -empty, -print, -print0, -printf x, -not -name x, -nouser, -nogroup
# declined: -exec rm {} +, -execdir rm {} +, -ok rm {} +, -fprint x, -fprint0 x, -fprintf x y, -fls x, -ls, -quit, -links 1,
#     -xtype f, -true, -false, -readable, -writable, -executable, -L, -H, -follow, -files0-from x
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/sub; echo x > old/c.txt
# examples:
#   $ find . -name a.log -delete
#   deletes 1 file (10 B): a.log
#   $ find old -type d -delete
#   deletes 1 folder: old/sub
#   folders that still hold other files stay
#   $ find old -name sub -delete
#   deletes 1 folder: old/sub
#   $ find . -name nothing -delete
#   $ find nofolder -delete
#   nofolder does not exist
#   $ find . -name a.log
#   $ find . -name a.log -exec rm {} +
#   no preview: -exec runs or writes something for each match
#   $ find . -prune -delete
#   find refuses -prune together with -delete
#   $ find old/c.txt -delete
#   deletes 1 file (2 B): old/c.txt
#   $ find . -name b.log -delete -quit
#   no preview: -quit together with -delete is not covered yet

_owl_find() { # looks with the same words, but writes down a name wherever the real one would delete it
  (( $# )) || return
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
END_OF_THIS_PART
cat > "$1/git.bash" <<'END_OF_THIS_PART' || return
# git: previewed for the commands that lose work: clean, reset --hard, checkout --, restore and branch -D
# kind: 1
# options: clean -f, clean -d, clean -x, clean -X, clean -q, clean -n, clean --force, clean --quiet, clean --dry-run, reset --hard,
#     reset --hard -q, reset --hard --quiet, checkout -- a.txt, checkout ., restore a.txt, restore -W a.txt,
#     restore --worktree a.txt, branch -D old
# declined: clean -i, clean -f -e x, clean -f --exclude=x, restore -S a.txt, restore --staged a.txt, restore -s HEAD a.txt,
#     restore -p a.txt
# folder: git init -q; echo one > a.txt; git add a.txt; git -c user.name=me -c user.email=me commit -qm 1; echo two >> a.txt; echo old > b.txt; git branch old
# examples:
#   $ git clean -f
#   deletes 1 file (4 B): b.txt
#   $ git clean
#   git clean does nothing without -f
#   $ git clean -n
#   $ git reset --hard
#   throws away changes in 1 file (8 B): a.txt
#   $ git reset --hard nowhere
#   nowhere is not a commit here
#   $ git checkout -- a.txt
#   throws away changes in 1 file (8 B): a.txt
#   $ git checkout .
#   throws away changes in 1 file (8 B): a.txt
#   $ git restore a.txt
#   throws away changes in 1 file (8 B): a.txt
#   $ git restore b.txt
#   git does not know all of these names, so it changes nothing
#   $ git branch -D old
#   old is fully merged, nothing is lost
#   $ git branch -D nowhere
#   there is no branch nowhere
#   $ git status

_owl_git() {
  (( $# )) || { last=fail; return; }
  local g=(git -c core.fsmonitor=false -c core.pager=cat -c core.quotepath=false) sub=$1 a b p k=(); shift
  last=unknown needs=folder unnamed=1                                # git decides by itself which files it changes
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
END_OF_THIS_PART
cat > "$1/install.bash" <<'END_OF_THIS_PART' || return
# install: copies files and sets their permissions, or makes folders
# kind: 1
# options: -b, -c, -C, -d, -D, -m 644, -p, -S .bak, -t old, -T, -v, -Z, --backup, --backup=numbered, --compare, --context, --debug, --directory,
#     --mode=644, --no-target-directory, --preserve-context, --preserve-timestamps, --suffix=.bak, --target-directory=old, --verbose, -o nosuchuser, -g nosuchgroup, --owner=nosuchuser, --group=nosuchgroup
# declined: -s, --strip, -s --strip-program=x, -C -p
# folder: echo 'echo hi' > run.sh; echo 'echo new' > new.sh; mkdir -p old/sub; echo x > old/run.sh; chmod 700 old; ln -s new.sh link; echo 1 > 'my file'; echo 7 > tool2; chmod 4755 tool2; cp run.sh same; chmod 755 same
# examples:
#   $ install run.sh tool2
#   tool2 will no longer run with the rights of its owner or group
#   overwrites 1 file (2 B): tool2
#   $ install run.sh tool
#   creates 1 file: tool
#   $ install -C run.sh same
#   same is like run.sh already, so -C leaves it alone
#   $ install run.sh new.sh
#   overwrites 1 file (9 B): new.sh
#   $ install -m 644 run.sh new.sh old
#   overwrites 1 file (2 B): old/run.sh
#   creates 1 file: old/new.sh
#   $ install -b run.sh old
#   keeps the old old/run.sh as old/run.sh~
#   creates 1 file: old/run.sh
#   $ install 'my file' old
#   creates 1 file: old/my file
#   $ install -D run.sh app/bin/tool
#   creates 1 file and 2 folders: app  app/bin  app/bin/tool
#   $ install -d app/bin app/share
#   creates 3 folders: app  app/bin  app/share
#   $ install -d old
#   changes permissions on 1 folder: old
#   $ install -d new.sh
#   new.sh is not a folder, so install will refuse
#   $ install run.sh link
#   overwrites 1 file (6 B): link
#   $ install old app
#   old is a folder, so install skips it
#   $ install nofile old
#   nofile does not exist
#   $ install run.sh run.sh
#   run.sh and run.sh are the same file
#   $ install run.sh nofolder/tool
#   there is no folder nofolder, so install will refuse
#   $ install -m 9 run.sh tool
#   9 is not a mode, so install will refuse
#   $ install -s run.sh tool
#   no preview: run.sh is not a program, and then -s may delete the copy again

_owl_install() {
  _owl_load mv && _owl_getopt 'b/backup:: c/ C/compare /debug d/directory D/ g:/group: m:/mode: o:/owner: p/preserve-timestamps /preserve-context s/strip
    /strip-program: S:/suffix: t:/target-directory: T/no-target-directory v/verbose Z/context::' "$@" || return
  local lead= compare= copy_contents= folders= cut= f v perm mode=755 group= owner= x other= verb=install
  for f in "${flags[@]}"; do
    v=${f#*=}
    case $f in
      --compare) compare=1 ;; --directory) folders=1 ;; -D) lead=1 ;; --strip) cut=1 ;; --mode=*) mode=$v ;; --group=*) group=$v ;; --owner=*) owner=$v ;;
      --strip-program=*) x=$v ;; --debug) _owl_offers "$f" "$f" || return ;;
      --context=*) [[ ! -e /sys/fs/selinux/enforce ]] || { why="--context is not covered yet"; return; } ;;
    esac
  done
  [[ $compare ]] && _owl_has '' preserve-timestamps && { why="-C with -p is an error in some versions of install"; return; }
  [[ $cut && $x ]] && { why="this runs ${x:0:30} on the copy"; return; }
  if [[ $mode =~ ^0*([0-7]{1,4})$ ]]; then mode=${BASH_REMATCH[1]}
  elif [[ $mode =~ ^[ugoa]*([-+=]([rwxXst]*|[ugo]))+(,[ugoa]*([-+=]([rwxXst]*|[ugo]))+)*$ ]]; then mode=
  else _owl_fails "$mode is not a mode, so install will refuse"; return; fi
  if [[ $owner && $owner != *[!0-9]* ]]; then x=$owner; elif [[ $owner ]]; then x=$(id -u -- "$owner" 2>/dev/null) || { _owl_fails "there is no user $owner"; return; }; fi
  [[ $owner && $x != "$EUID" ]] && other=$owner
  perm=$mode                                                             # _owl_place has a mode of its own
  if [[ $group && $group != *[!0-9]* ]]; then x=$group; elif [[ $group ]]; then x=$(getent group "$group" 2>/dev/null) || { _owl_fails "there is no group $group"; return; }; x=${x#*:*:} x=${x%%:*}; fi
  [[ $group && " $(id -G) " != *" $x "* ]] && other=$group
  if [[ $folders ]]; then
    [[ $cut ]] && { _owl_fails "-d and -s do not go together"; return; }
    _owl_has '' target-directory && { _owl_fails "-d and -t do not go together"; return; }
    _owl_install_folders; return
  fi
  if [[ $cut ]]; then
    local tdir=; _owl_has '' target-directory && tdir=1
    [[ $compare ]] && { _owl_fails "-C and -s do not go together"; return; }
    for f in "${args[@]}"; do
      [[ -f $f && -r $f ]] || continue; x=; IFS= LC_ALL=C read -r -N 4 x < "$f" 2>/dev/null
      [[ $x == $'\x7fELF' || ( $f == "${args[-1]}" && ! $tdir && ${#args[@]} -gt 1 ) ]] || { why="$f is not a program, and then -s may delete the copy again"; return; }
    done
    command -v strip >/dev/null || { why="-s needs strip, which is not installed"; return; }
  fi
  _owl_place install; [[ $why || ! $mode ]] || (( 8#$mode & 06000 )) || _owl_loses_rights
  [[ $other && ! $root && ! $why ]] && (( EUID && ${#over[@]} + ${#make[@]} > n[1] + n[2] )) && _owl_fails "only root may give files to $other, so install ends with an error"
}
_owl_install_folders() {
  local p d f x i have want real closes=; local -A built=() shut=()
  _owl_has '' no-target-directory && (( ${#args[@]} > 2 )) && { _owl_fails "install -T takes two names"; return; }
  needs=owner; (( ${#args[@]} )) || { last=fail; return; }
  [[ $other && ! $root ]] && (( EUID )) && { why="only root may give folders to $other"; return; }
  [[ $root ]] || (( ! EUID )) || { if [[ $mode ]]; then (( (8#$mode & 0300) == 0300 )); else [[ ,${flags[*]##*--mode=} =~ ,[ua]+[=+][rsX]*w[rsX]*x ]]; fi || closes=1; }
  for p in "${args[@]}"; do
    d=${p%"${p##*[!/]}"}; d=${d:-${p:0:1}}
    [[ $d ]] || { _owl_missing "$p"; continue; }
    real=$(realpath -m -- "$d")
    if (( ${#shut[@]} )); then                                                                 # does the way there lead through one of them?
      for ((i=1; i<=${#d}; i++)); do
        [[ ${d:i:1} == / || $i == ${#d} ]] || continue
        for x in "${!shut[@]}"; do
          f=$(realpath -m -- "${d:0:i}"); [[ $f == "$x"/* || ( $f == "$x" && $i -lt ${#d} ) ]] && { why="-m closes ${shut[$x]} before $d is reached"; return; }
        done
      done
    fi
    if [[ -d $d ]]; then [[ ${built[$real]} ]] && continue                                     # it gets the permissions anyway
      [[ $mode ]] || { why="${d#./} exists, and what -m changes there is not covered yet"; return; }
      have=$(( 8#$(stat -L -c %a -- "$d") )) want=$(( 8#$mode ))
      if (( (have & 0777) != (want & 0777) || (want & 07000 & ~have) )); then
        built[$real]=1 what="permissions on"; [[ -L $d ]] && d=${real#"$PWD"/}                                   # the folder changes, not the link
        chg+=("$d"); fi
    elif [[ -e $d ]]; then _owl_fails "$d is not a folder, so install will refuse"
    else _owl_folders "$d" || { [[ $why ]] && return; continue; }; fi
    if [[ $closes && ( -d $d || ! -e $d ) ]]; then shut[$real]=$d; [[ $PWD/ == "$real"/* ]] && { why="-m closes the folder you are in"; return; }; fi
  done
}
_owl_identical() { # source target : does install -C leave it alone?
  [[ -f $1 && -f $2 && ! -L $2 ]] || return
  local p a; a=$(stat -c '%s %a %u %g' -- "$2")
  [[ ${a%% *} == "$(stat -L -c %s -- "$1")" ]] || return
  [[ $perm ]] || { why="-C with a mode in letters is not covered yet"; return 1; }
  [[ $owner$group ]] && { why="-C with -o or -g is not covered yet"; return 1; }
  [[ $root ]] && { why="-C with sudo is not covered yet"; return 1; }
  printf -v p %o $(( 8#$perm ))
  [[ ${a#* } == "$p $UID $(id -rg)" && ${#p} -le 3 && $(stat -L -c %a -- "$1") != ???? ]] || return
  [[ -r $1 && -r $2 ]] || return
  command -v cmp >/dev/null || { why="-C needs cmp, to see whether the files differ"; return 1; }
  cmp -s -- "$1" "$2"
}
END_OF_THIS_PART
cat > "$1/kill.bash" <<'END_OF_THIS_PART' || return
# kill: stops programs by their number
# kind: 3
# options: -9, -KILL, -SIGKILL, -s TERM, -n 9, -l, -L
# declined: %1
# folder: true
# examples:
#   $ kill 99999999
#   there is no process 99999999
#   $ kill -9 99999999
#   there is no process 99999999
#   $ kill 99999998 99999999
#   there is no process 99999998
#   there is no process 99999999
#   $ kill %1
#   no preview: %1 is not covered yet
#   $ kill -l
#   $ kill -0 99999999
#   $ kill -s HUP 99999999
#   there is no process 99999999
#   $ kill $(pidof x)
#   no preview: $(pidof x) is only known once it runs
#   $ kill name
#   no preview: name is not covered yet
#   $ kill -n 15 99999999
#   there is no process 99999999

_owl_kill() {
  (( $# )) || { last=fail; return; }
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
END_OF_THIS_PART
cat > "$1/killall.bash" <<'END_OF_THIS_PART' || return
# killall: stops every program with this name
# kind: 3
# options: -9, -KILL, -15, -TERM
# declined: another-name, -HUP, -e, -i, -I, -o 1h, -q, -r, -s KILL, -u root, -v, -w, -y 1h, -g, --wait
# folder: true
# examples:
#   $ killall no-such-program
#   no process matches no-such-program
#   $ killall -9 no-such-program
#   no process matches no-such-program
#   $ killall -i no-such-program
#   no preview: -i is not covered yet
#   $ killall -u root no-such-program
#   no preview: -u is not covered yet
#   $ killall $(cat name)
#   no preview: $(cat name) is only known once it runs

_owl_killall() { _owl_load pkill && _owl_pkill "$@"; }
END_OF_THIS_PART
cat > "$1/ln.bash" <<'END_OF_THIS_PART' || return
# ln: gives a file a second name, or makes a link to it
# kind: 1
# options: -b, -d, -f, -F, -i, -L, -n, -P, -s, -s -r, -S .bak, -t old, -T, -v, --backup, --backup=numbered, --directory, --force, --interactive, --logical,
#     --no-dereference, --no-target-directory, --physical, --symbolic, -s --relative, --suffix=.bak, --target-directory=old, --verbose
# declined: none
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old; echo x > old/a.log; ln -s old link; echo 1 > 'my file'
# examples:
#   $ ln a.log new
#   creates 1 file: new
#   new and a.log are then one file with two names
#   $ ln -s a.log new
#   creates 1 link: new
#   new leads to a.log
#   $ ln -s b.log old/new
#   creates 1 link: old/new
#   old/new leads nowhere: there is no old/b.log
#   $ ln -sr b.log old/new
#   creates 1 link: old/new
#   old/new leads to b.log
#   $ ln -s a.log b.log
#   b.log exists, so ln will refuse without -f
#   $ ln -sf a.log b.log
#   overwrites 1 file (11 B): b.log
#   b.log leads to a.log
#   $ ln -sb a.log b.log
#   keeps the old b.log as b.log~
#   creates 1 link: b.log
#   b.log leads to a.log
#   $ ln -s a.log b.log old
#   creates 1 link: old/b.log
#   old/a.log exists, so ln will refuse without -f
#   old/b.log would lead to itself
#   $ ln -s 'my file' new
#   creates 1 link: new
#   new leads to my file
#   $ ln -s old new
#   creates 1 link: new
#   new leads to old
#   $ ln old new
#   old is a folder, and only files can have a second name. Use ln -s
#   $ ln -sfn nowhere link
#   overwrites 1 file: link
#   link leads nowhere: there is no nowhere
#   $ ln nofile new
#   nofile does not exist
#   $ ln -s a.log nofolder/new
#   there is no folder nofolder, so ln will refuse
#   $ ln -sf a.log a.log
#   a.log and a.log are the same file
#   $ ln a.log -- -odd
#   creates 1 file: -odd
#   -odd and a.log are then one file with two names

_owl_ln() {
  needs=folder
  _owl_load mv && _owl_getopt 'b/backup:: dF/directory f/force i/interactive L/logical n/no-dereference P/physical r/relative s/symbolic S:/suffix:
    t:/target-directory: T/no-target-directory v/verbose' "$@" || return
  local verb=ln f s t d to src dest into= sym= rel= logical= force= inter= same= alone= bak= end= bk asks= k at=0 keys=() real_src=() tdir=() many all=() mounted= mounts=(); local -A highest=() device=() seen=() landed=() goal=()
  for f in "${flags[@]}"; do
    case $f in
      --force) force=1 inter= ;; --interactive) inter=1 force= ;; --logical) logical=1 ;; --physical) logical= ;; --no-dereference) same=1 ;;
      --relative) rel=1 ;; --symbolic) sym=1 ;; --no-target-directory) alone=1 ;;
      --target-directory=*)
        (( ${#tdir[@]} )) && { _owl_fails "only one -t is allowed"; return; }
        tdir=("${f#*=}"); [[ -d $tdir ]] || { _owl_fails "${tdir:-an empty name} is not a folder, so ln will refuse"; return; } ;;
    esac
  done
  (( ${#args[@]} )) || { last=fail; return; }
  [[ $rel && ! $sym ]] && { _owl_fails "-r works only together with -s"; return; }
  [[ $alone && ( ${#tdir[@]} -gt 0 || ${#args[@]} -ne 2 ) ]] && { _owl_fails "ln -T takes two names and no -t"; return; }
  _owl_backups || return
  src=("${args[@]}")
  if (( ${#tdir[@]} )); then dest=$tdir into=1
  elif (( ${#args[@]} == 1 )); then dest=. into=1
  else
    dest=${args[-1]}; unset 'src[-1]'
    [[ -d $dest && ! $alone && ! ( $same && -L $dest ) ]] && into=1
  fi
  [[ $into && $same && -L $dest ]] || [[ ! $into && ${#src[@]} -gt 1 ]] && { _owl_fails "$dest is not a folder, so ln will refuse"; return; }
  if [[ ! $into ]]; then
    [[ $dest == */ || ! $dest ]] && { _owl_fails "${dest:-an empty name} is not a folder, so ln will refuse"; return; }
    [[ $dest == */* && ! -d ${dest%/*}/ ]] && { _owl_fails "there is no folder ${dest%/*}, so ln will refuse"; return; }
  fi
  many=${#src[@]}; (( many > 1 )) && { _owl_once "${src[@]}" "$dest/." || return; real_src=("${keys[@]}"); }
  for s in "${src[@]}"; do
    k=${real_src[at++]} f=${s%"${s##*[!/]}"}; t=$dest; [[ $into ]] && t=${dest%/}/${f##*/}; d=.; [[ $t == */* ]] && d=${t%/*}/
    [[ $s ]] || { _owl_missing "$s"; continue; }
    if [[ $k && ! $sym ]]; then f=$k; while [[ $f == */* ]]; do [[ ${landed[$f]} ]] && { why="$s changes before it gets a second name"; return; }; f=${f%/*}; done; fi
    if [[ ! $sym ]]; then
      if [[ $logical && -L $s && ! -e $s ]]; then _owl_fails "$s is a broken link, so ln -L cannot follow it"; continue; fi
      [[ -e $s || -L $s ]] || { _owl_missing "$s"; continue; }
      [[ -d $s && ( $logical || ! -L $s ) ]] && { [[ $inter && ( -L $t || -e $t && ! -d $t || ${seen[$t]} ) ]] && _owl_has '' directory && asks=1; _owl_fails "$s is a folder, and only files can have a second name. Use ln -s"; continue; }
    fi
    to=$s; [[ $rel ]] && { to=$(realpath -m --relative-to="$(realpath -m -- "$d")" -- "$s") || { why="$s could not be looked up"; return; }; }
    if [[ -e $t || -L $t || ${seen[$t]} ]]; then
      if [[ ! $force$inter$bak ]]; then _owl_fails "$t exists${seen[$t]:+ by then}, so ln will refuse without -f"; continue; fi
      [[ -d $t && ! -L $t ]] && { _owl_fails "$t is a folder, so ln will refuse"; continue; }
      if [[ ${seen[$t]} ]]; then
        [[ $bak || $inter ]] && { why="two links would both become $t"; return; }
        if [[ $sym ]]; then seen[$t]=$to goal[$t]=$to; else _owl_fails "two sources share the name ${t##*/}, so ln will refuse the second"; fi; continue
      fi
      if [[ ! -L $t && $to -ef $t ]] || [[ ! $sym && ! $logical && -L $s && -L $t ]]; then
        _owl_once "$to" "$t" || return
        if (( ${#reply[@]} == 1 )); then
          if [[ $bak ]]; then [[ $sym ]]; else [[ $inter ]]; fi || { _owl_fails "$s and $t are the same file"; continue; }
          [[ ! $sym ]] && { asks=$inter; [[ $root || -w $d ]] || _owl_fails "you may not change what is in $d"; continue; }
        elif [[ $sym && $force && ! $bak && $(stat -L -c %h -- "$to") == 1 ]]; then _owl_fails "$s and $t are the same file"; continue
        elif [[ ! $sym && ( ! -L $s || $logical ) && ! $bak ]]; then note+=("$t is $s already"); asks=$inter; continue
        elif [[ ! $sym && -L $s && ! $logical && "$(stat -c %d:%i -- "$s")" == "$(stat -c %d:%i -- "$t")" ]]; then why="$s and $t are one link with two names"; return; fi
      fi
      [[ $sym ]] || _owl_linkable "$s" "$d" "${logical:-1}" || { [[ $why ]] && return; continue; }
      [[ $inter ]] && asks=1
      if [[ $bak ]]; then _owl_backup "$t" || { [[ $why ]] && return; continue; }; [[ ${seen[$bk]} ]] && { why="$bk is also the name of a backup"; return; }; seen[$bk]=1 make+=("$t"); else over+=("$t"); fi
    else
      [[ $sym ]] || _owl_linkable "$s" "$d" "${logical:-1}" || { [[ $why ]] && return; continue; }
      make+=("$t")
    fi
    [[ $t == "${make[-1]-}" && ( $sym || ( -L $s && ! $logical ) ) ]] && kind[$t]=l
    seen[$t]=$to; [[ $k ]] && landed[${real_src[-1]}/${t##*/}]=1
    if [[ ! $sym ]]; then (( many == 1 )) && note+=("$t and $s are then one file with two names"); continue; fi
    [[ ${goal[$t]} ]] || all+=("$t"); goal[$t]=$to
  done
  (( ! ${#all[@]} )) || _owl_ln_leads || return
  [[ $asks ]] && note+=("it will ask before overwriting")
}
_owl_ln_leads() { # where do the new links in all lead? To nowhere, to themselves, or through each other
  local t d f i=0 k hit at here lost=0 self=(); local -A fresh=() trail=()
  _owl_once "${all[@]}" || return; here=$(builtin pwd -P); for k in "${keys[@]}"; do fresh[$k]=1; done; self=("${keys[@]}")
  for t in "${all[@]}"; do
    k=${self[i++]} f=${goal[$t]} d=; [[ $f != /* && $t == */* ]] && d=${t%/*}/; f=$d$f
    _owl_trail "$f"
    if [[ $hit && $hit != "$k" ]]; then why="one of these links would lead through another"; return 1; fi
    if [[ $hit ]] && (( ${#all[@]} == 1 )); then note+=("${t#./} would lead to itself")
    elif [[ $hit || ! -e $f ]]; then
      (( lost++ )) || if [[ $hit ]]; then note+=("${t#./} leads nowhere: it would lead to itself"); else note+=("${t#./} leads nowhere: there is no ${f#./}"); fi
    elif (( many == 1 )); then if [[ $rel ]]; then note+=("${t#./} leads to $s"); else note+=("${t#./} leads to ${f#./}"); fi; fi
  done
  (( lost > 1 )) && note+=("$(( lost - 1 )) more of these links lead nowhere"); return 0
}
_owl_trail() { # path : is one of the new links on the way there? Its full name goes into hit, and the way's end into at
  local d=${1%/*} rest=$1 p l hops=0; hit=
  if [[ $1 != */* || $1 == */ ]]; then d=
  elif [[ ${trail[$d]} ]]; then at=${trail[$d]} rest=${1##*/}; [[ $at == !* ]] && { hit=${at#!}; return; }
  elif [[ $d ]]; then _owl_trail "$d/"; trail[$d]=${hit:+!}${hit:-${at:-/}}; [[ $hit ]] && return; rest=${1##*/}
  fi
  if [[ ! $d ]]; then at=$here; [[ $1 == /* ]] && at=; fi
  at=${at%/}
  while [[ $rest ]]; do
    p=${rest%%/*}; if [[ $rest == */* ]]; then rest=${rest#*/}; else rest=; fi
    case $p in '' | .) continue ;; ..) at=${at%/*}; continue ;; esac
    p=$at/$p; [[ ${fresh[$p]} ]] && { hit=$p; return; }
    if [[ -L $p ]]; then
      (( ++hops > 40 )) && return; l=$(readlink -- "$p"); rest=$l/$rest; [[ $l == /* ]] && at=
    else at=$p; fi
  done
}
END_OF_THIS_PART
cat > "$1/mkdir.bash" <<'END_OF_THIS_PART' || return
# mkdir: makes folders
# kind: 1
# options: -p, -v, -Z, -m 700, --parents, --verbose, --mode=700, --context
# declined: --context=some
# folder: echo 'GET / 200' > a.log; mkdir old closed; ln -s nowhere lost; ln -s old link; chmod 0 closed
# examples:
#   $ mkdir new
#   creates 1 folder: new
#   $ mkdir new/sub
#   there is no folder new
#   $ mkdir -p new/sub/deep
#   creates 3 folders: new  new/sub  new/sub/deep
#   $ mkdir new new/sub
#   creates 2 folders: new  new/sub
#   $ mkdir -p old/new new old
#   creates 2 folders: old/new  new
#   $ mkdir old new
#   creates 1 folder: new
#   old exists already
#   $ mkdir -p a.log/x
#   a.log is not a folder
#   $ mkdir a.log
#   a.log exists already
#   $ mkdir lost
#   lost exists already
#   $ mkdir -p link/x
#   creates 1 folder: link/x
#   $ mkdir "my folder" -- -odd
#   creates 2 folders: my folder  -odd
#   $ mkdir {2026,2027}
#   creates 2 folders: 2026  2027
#   $ mkdir -m 888 new
#   888 is not a mode, so mkdir will refuse
#   $ mkdir -m 0 new new/sub
#   creates 1 folder: new
#   you may not change what is in new by then
#   $ mkdir -p new/../other
#   no preview: new/../other leads back out of a folder that is not there yet
#   $ mkdir closed/x
#   no preview: you may not look inside closed
#   $ mkdir -p /etc/new
#   no preview: you may not change what is in /etc

_owl_mkdir() {
  _owl_load chmod || return
  local a t c w x f i=-1 n new made=0 bits parents opts path=() rest mc=(); local -A val=() done=(); local real=()
  _owl_all "$@" && _owl_options pvZm: 'parents/p verbose/v mode/m: context/Z::' "${reply[@]}" || return
  [[ ${val[Z]} ]] && { why="--context=${val[Z]} is not covered yet"; return; }
  (( ${#args[@]} )) || { last=fail; return; }
  bits=$(( 0777 & ~8#$(umask) )) parents=$(( bits | 0300 ))
  if [[ $opts == *m* ]]; then
    _owl_mode "${val[m]}" || { _owl_fails "${val[m]:-an empty word} is not a mode, so mkdir will refuse"; return; }
    _owl_adjust 511 1 $(( 8#$(umask) )); bits=$new
  fi
  _owl_enough; _owl_real "${args[@]}" || return
  for a in "${args[@]}"; do
    (( i++ )); [[ $a ]] || { _owl_fails "a folder needs a name"; continue; }
    t=${a%"${a##*[!/]}"}; t=${t:-/} n=0
    if [[ -e $t || -L $t ]]; then
      if [[ $opts != *p* ]]; then _owl_fails "$t exists already"; elif [[ ! -d $t ]]; then _owl_fails "$t is not a folder"; fi
      continue
    fi
    IFS=/ read -r -d '' -a path <<<"$t/"                                   # step by step, as mkdir -p goes
    unset "path[-1]"
    f=; [[ $t == /* ]] && f=/
    for (( x = 0; x < ${#path[@]}; x++ )); do
      c=${path[x]}; [[ $c ]] || continue
      [[ -d $f$c/ ]] && { f+=$c/; continue; }
      [[ $c == . ]] && { (( x == ${#path[@]} - 1 )) && [[ $opts != *p* ]] && _owl_fails "$a exists already"; continue; }
      [[ -e $f$c || -L $f$c ]] && { _owl_fails "$f$c is not a folder"; break; }
      _owl_hidden "$f$c" && return
      w=${real[i]}; for rest in "${path[@]:x+1}"; do                       # the full path of this step
        [[ $rest == .. ]] && { why="$a leads back out of a folder that is not there yet"; return; }; [[ $rest && $rest != . ]] && w=${w%/*}
      done
      if [[ ! ${done[$w]} ]]; then
        (( x < ${#path[@]} - 1 )) && [[ $opts != *p* ]] && { _owl_fails "there is no folder $f$c"; break; }
        t=${w%/*}; t=${done[$t]}; if [[ $t && ! $root ]] && (( EUID && (t & 0300) != 0300 )); then _owl_fails "you may not change what is in ${f%/} by then"; break; fi
        [[ $c == *[*?]* ]] && note+=("nothing matches $c, so that becomes the name")
        make+=("$f$c") kind[$f$c]=d n=1
        if (( x < ${#path[@]} - 1 )); then done[$w]=$parents; else done[$w]=$((bits | 01000000)); fi
      elif (( x == ${#path[@]} - 1 )) && [[ $opts != *p* ]]; then _owl_fails "$a exists already"
      fi
      f+=$c/
    done
  done
}
END_OF_THIS_PART
cat > "$1/mkfifo.bash" <<'END_OF_THIS_PART' || return
# mkfifo: makes named pipes
# kind: 1
# options: -Z, -m 600, --mode=600, --context
# declined: --context=some
# folder: echo 'GET / 200' > a.log; mkdir old closed; ln -s nowhere lost; ln -s old link; chmod 0 closed
# examples:
#   $ mkfifo pipe
#   creates 1 file: pipe
#   $ mkfifo pipe old/pipe
#   creates 2 files: pipe  old/pipe
#   $ mkfifo pipe ./pipe
#   creates 1 file: pipe
#   ./pipe exists already
#   $ mkfifo link/pipe old/pipe
#   creates 1 file: link/pipe
#   old/pipe exists already
#   $ mkfifo a.log
#   a.log exists already
#   $ mkfifo lost
#   lost exists already
#   $ mkfifo nofolder/pipe
#   there is no folder nofolder
#   $ mkfifo pipe/
#   there is no folder pipe/
#   $ mkfifo "my pipe" -- -odd
#   creates 2 files: my pipe  -odd
#   $ mkfifo -m 4600 pipe
#   mkfifo takes only r, w and x in a mode
#   $ mkfifo -m 9 pipe
#   9 is not a mode, so mkfifo will refuse
#   $ mkfifo closed/pipe
#   no preview: you may not look inside closed

# _owl_new names... : files that must not be there yet, for mkfifo and mknod
_owl_new() {
  local a i=-1 real=(); local -A made=()
  _owl_real "$@" || return
  for a in "$@"; do
    (( i++ )); [[ $a ]] || { _owl_fails "a file needs a name"; continue; }
    if [[ -e $a || -L $a || ${made[${real[i]}]} && $a != */ ]]; then _owl_fails "$a exists already"; continue; fi
    _owl_hidden "$a" && return
    [[ $a == */ ]] && { _owl_fails "there is no folder $a"; continue; }
    [[ $a == */* && ! -d ${a%/*}/ ]] && { _owl_fails "there is no folder ${a%/*}"; continue; }
    make+=("$a") made[${real[i]}]=1
  done
}
_owl_new_mode() { # the mode after -m, for a file
  local new mc=(); [[ $opts == *m* ]] || return 0
  _owl_mode "${val[m]}" || { _owl_fails "${val[m]:-an empty word} is not a mode, so $cmd will refuse"; return 1; }
  _owl_adjust 438 0 $(( 8#$(umask) )); (( new <= 0777 )) || { _owl_fails "$cmd takes only r, w and x in a mode"; return 1; }
}

_owl_mkfifo() {
  _owl_load chmod || return
  local opts; local -A val=()
  _owl_all "$@" && _owl_options Zm: 'mode/m: context/Z::' "${reply[@]}" || return
  [[ ${val[Z]} ]] && { why="--context=${val[Z]} is not covered yet"; return; }
  (( ${#args[@]} )) || { last=fail; return; }
  _owl_new_mode || return; _owl_enough; _owl_new "${args[@]}"
}
END_OF_THIS_PART
cat > "$1/mknod.bash" <<'END_OF_THIS_PART' || return
# mknod: makes pipes and the files that stand for devices
# kind: 1
# options: -Z, -m 600, --mode=600, --context
# declined: --context=some
# folder: echo 'GET / 200' > a.log; mkdir old closed; ln -s nowhere lost; chmod 0 closed
# examples:
#   $ mknod pipe p
#   creates 1 file: pipe
#   $ mknod old/pipe p
#   creates 1 file: old/pipe
#   $ mknod "my pipe" p
#   creates 1 file: my pipe
#   $ mknod a.log p
#   a.log exists already
#   $ mknod lost p
#   lost exists already
#   $ mknod nofolder/pipe p
#   there is no folder nofolder
#   $ mknod disk b 8 0
#   only root may make a device
#   $ mknod disk b 8
#   mknod needs two numbers after b
#   $ mknod pipe p 1 2
#   mknod will refuse 1, because nothing may come after p
#   $ mknod disk x 8 0
#   mknod does not know the type x, only b, c, u and p
#   $ mknod disk b 8 zero
#   zero is not a number mknod can use
#   $ mknod -m 9 pipe p
#   9 is not a mode, so mknod will refuse
#   $ mknod closed/pipe p
#   no preview: you may not look inside closed

_owl_mknod() {
  _owl_load chmod && _owl_load mkfifo || return
  local opts n i k; local -A val=()
  _owl_all "$@" && _owl_options Zm: 'mode/m: context/Z::' "${reply[@]}" || return
  [[ ${val[Z]} ]] && { why="--context=${val[Z]} is not covered yet"; return; }
  _owl_new_mode || return
  (( ${#args[@]} > 1 )) || { last=fail; return; }
  n=4; [[ ${args[1]} == p* ]] && n=2
  (( ${#args[@]} < n )) && { _owl_fails "mknod needs two numbers after ${args[1]}"; return; }
  (( ${#args[@]} > n )) && { _owl_fails "mknod will refuse ${args[n]}, because nothing may come after ${args[n-1]}"; return; }
  if [[ ${args[1]} != p* ]]; then
    [[ ${args[1]} == [bcu]* ]] || { _owl_fails "mknod does not know the type ${args[1]}, only b, c, u and p"; return; }
    for i in "${args[@]:2}"; do
      [[ $i =~ ^(0[xX][0-9a-fA-F]+|0[0-7]*|[1-9][0-9]*)$ ]] || { _owl_fails "$i is not a number mknod can use"; return; }
      (( ${#i} < 8 )) || { why="a device number as large as $i is not covered yet"; return; }
    done
    (( args[2] < 4096 && args[3] < 1048576 )) || { why="device numbers as large as these are not covered yet"; return; }
  fi
  n=${#make[@]}; _owl_new "${args[0]}"; [[ $why || ${args[1]} == p* ]] && return
  (( ${#make[@]} > n )) || return 0
  if (( EUID )) && [[ ! $root ]]; then make=("${make[@]:0:n}"); _owl_fails "only root may make a device"; return; fi
  _owl_can 27; case $? in
    1) why="in a container like this one, root may not be allowed to make a device"; return ;;
    2) make=("${make[@]:0:n}"); _owl_fails "in this container, not even root may make a device"; return ;;
  esac
  k=char; [[ ${args[1]} == b* ]] && k=block; i=$(( args[2] )):$(( args[3] ))
  if [[ -e /sys/dev/$k/$i ]]; then i=$(realpath -- "/sys/dev/$k/$i"); note+=("${args[0]} will be another way to reach the device ${i##*/}"); else note+=("there is no device $i at the moment"); fi
}
END_OF_THIS_PART
cat > "$1/mktemp.bash" <<'END_OF_THIS_PART' || return
# mktemp: makes an empty file or folder with a name nobody else has
# kind: 1
# options: -d, -q, -u, -p old, --directory, --quiet, --dry-run, --tmpdir=old, --suffix=.log
# declined: none
# folder: mkdir old closed; chmod 0 closed
# examples:
#   $ mktemp new.XXXX
#   creates 1 file: new.XXXX
#   the last Xs become random letters
#   $ mktemp
#   creates 1 file: /tmp/tmp.XXXXXXXXXX
#   the last Xs become random letters
#   $ mktemp -d
#   creates 1 folder: /tmp/tmp.XXXXXXXXXX
#   the last Xs become random letters
#   $ mktemp -d old/new.XXXXXX
#   creates 1 folder: old/new.XXXXXX
#   the last Xs become random letters
#   $ mktemp -p old
#   creates 1 file: old/tmp.XXXXXXXXXX
#   the last Xs become random letters
#   $ mktemp -p old -d XXXX.d
#   creates 1 folder: old/XXXX.d
#   the last Xs become random letters
#   $ mktemp --suffix=.log new.XXX
#   creates 1 file: new.XXX.log
#   the last Xs become random letters
#   $ mktemp --suffix=.log new.XXX.txt
#   with --suffix, the name must end in X
#   $ mktemp newXX
#   mktemp needs at least three X in a row, in the last part of the name
#   $ mktemp new
#   mktemp needs at least three X in a row, in the last part of the name
#   $ mktemp nofolder/XXXX
#   there is no folder nofolder
#   $ mktemp -p old /tmp/XXXX
#   with a folder for it, the name may not start with /
#   $ mktemp -t old/XXXX
#   with -t, the name may not have a / in it
#   $ mktemp a.XXX b.XXX
#   mktemp takes only one name
#   $ mktemp "my XXXX"
#   creates 1 file: my XXXX
#   the last Xs become random letters
#   $ mktemp -u new.XXXX
#   $ TMPDIR=old mktemp
#   no preview: TMPDIR is set for this command only
#   $ mktemp closed/XXX
#   no preview: you may not look inside closed

_owl_mktemp() { # the letters that take the place of the last Xs are random, so the name is shown with its Xs
  local opts t d tmp=/tmp set= suffix f; local -A val=()
  _owl_all "$@" && _owl_options dp:qtu 'directory/d quiet/q dry-run/u suffix/s: tmpdir/p::' "${reply[@]}" || return
  (( ${#args[@]} < 2 )) || { _owl_fails "mktemp takes only one name"; return; }
  [[ " ${words[*]}" == *' TMPDIR='* ]] && { why="TMPDIR is set for this command only"; return; }
  [[ ${TMPDIR@a} == *x* && $TMPDIR ]] && tmp=$TMPDIR set=1
  if (( ${#args[@]} )); then t=${args[0]}; else t=tmp.XXXXXXXXXX; [[ $opts == *[pt]* ]] || opts+=p; fi
  if [[ $opts == *s* ]]; then suffix=${val[s]}; [[ $t == *X ]] || { _owl_fails "with --suffix, the name must end in X"; return; }
  else suffix=; [[ $t == *X* ]] && suffix=${t##*X}; t=${t%"$suffix"}; fi
  [[ $suffix != */* && $t == *XXX ]] || { _owl_fails "mktemp needs at least three X in a row, in the last part of the name"; return; }
  if [[ $opts == *t* ]]; then
    [[ $t != */* ]] || { _owl_fails "with -t, the name may not have a / in it"; return; }
    d=$tmp; [[ $set ]] || d=${val[p]-/tmp}
  elif [[ $opts == *p* ]]; then
    [[ $t != /* ]] || { _owl_fails "with a folder for it, the name may not start with /"; return; }
    d=${val[p]:-$tmp}
  else d=; fi
  [[ $sudo && $set && $opts == *[pt]* && ( $opts == *t* || ! ${val[p]} ) ]] && { why="sudo may leave TMPDIR out"; return; }
  [[ $d ]] && t=${d%/}/$t
  [[ $opts == *u* ]] && return                                             # only prints a name
  f=$t$suffix
  _owl_hidden "$f" && return
  [[ $f == */* && ! -d ${f%/*}/ ]] && { _owl_fails "there is no folder ${f%/*}"; return; }
  make+=("$f"); [[ $opts == *d* ]] && kind[$f]=d
  note+=("the last Xs become random letters")
}
END_OF_THIS_PART
cat > "$1/mv.bash" <<'END_OF_THIS_PART' || return
# mv: moves or renames files and folders
# kind: 1
# options: -b, -f, -i, -n, -S .bak, -t old, -T, -u, -v, -Z, --backup, --backup=numbered, --context, --debug, --exchange, --force, --interactive, --no-clobber,
#     --no-copy, --no-target-directory, --strip-trailing-slashes, --suffix=.bak, --target-directory=old, --update, --update=none, --verbose
# declined: -n --backup
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/sub; echo x > old/a.log; echo 1 > 'my file'; ln -s a.log link; touch -d 2020-01-01 b.log
# examples:
#   $ mv a.log c.log
#   moves a.log to c.log
#   $ mv a.log b.log
#   moves a.log to b.log
#   overwrites 1 file (11 B): b.log
#   $ mv a.log b.log old
#   moves 2 items to old/
#   overwrites 1 file (2 B): old/a.log
#   $ mv -t old a.log b.log
#   moves 2 items to old/
#   overwrites 1 file (2 B): old/a.log
#   $ mv 'my file' new
#   moves my file to new
#   $ mv -b a.log b.log
#   moves a.log to b.log
#   keeps the old b.log as b.log~
#   $ mv --backup=numbered a.log old
#   moves a.log to old/a.log
#   keeps the old old/a.log as old/a.log.~1~
#   $ mv -u a.log b.log
#   moves a.log to b.log
#   overwrites 1 file (11 B): b.log
#   $ mv -u b.log a.log
#   a.log is not older, so -u leaves it alone
#   $ mv -n a.log b.log
#   b.log exists, so -n leaves it alone
#   $ mv -i a.log b.log
#   moves a.log to b.log
#   overwrites 1 file (11 B): b.log
#   it will ask before overwriting
#   $ mv -T a.log old
#   old is a folder, so mv will refuse
#   $ mv -- -odd new
#   -odd does not exist
#   $ mv link old
#   moves link to old/link
#   $ mv old old/sub
#   old cannot go inside itself, so mv will refuse
#   $ mv a.log nofolder/
#   nofolder/ is not a folder, so mv will refuse
#   $ mv nofile old
#   nofile does not exist
#   $ mv a.log a.log
#   a.log and a.log are the same file
#   $ mv *.txt old
#   nothing matches *.txt
#   $ mv src/../a.log a.log old
#   moves a.log to old/a.log
#   overwrites 1 file (2 B): old/a.log
#   src/../a.log does not exist

# mv, cp and install share what follows. It goes through the same questions in the same order as copy_internal() in coreutils.
_owl_place() { # mv|cp|install : reads the options in flags, and works out where each source lands
  local verb=$1 n=${#args[@]} s bare t f v w i dest base dir into= src keys=() real_src=() at=0 k here odd= asks= left= intree= bk
  local exact= rec= deref= never= links= force= mode= inter= keep= newer= bak= end= hollow= tidy= anew= hard= sym= parents= strip= alone= follow= exch= nocopy= stay_on= release= tdir=()
  local unasked=; [[ $verb == cp ]] && unasked=' without -r'
  local -A seen=() copied=() gone=() above=() landed=() built=() highest=() device=()
  for f in "${flags[@]}"; do
    v=${f#*=}
    case $f in
      --interactive) inter=1 keep= ;; --no-clobber) keep=-n inter= ;; --force) if [[ $verb == mv ]]; then inter= keep=; else force=1; fi ;;
      --recursive) rec=1 ;; --archive) rec=1 deref=never links=1 mode=1 ;; -d) deref=never links=1 ;;
      --no-dereference) deref=never ;; --dereference) deref=always ;; -H) deref=named ;;
      --link) hard=1 ;; --symbolic-link) sym=1 ;; --remove-destination) anew=1 ;; --attributes-only) hollow=1 ;;
      --parents | --path) parents=1 ;; --strip-trailing-slashes) strip=1 ;; --one-file-system) stay_on=-xdev ;;
      -p | --preserve) mode=1 ;;
      --preserve=* | --no-preserve=*)
        w=1; [[ $f == --no* ]] && w=
        while :; do
          _owl_pick "${f%%=*}" "${v%%,*}" mode timestamps ownership links context xattr all || return
          case ${reply[0]} in
            mode) mode=$w ;; links) links=$w ;; all) mode=$w links=$w ;;
            context) [[ ! $w || -e /sys/fs/selinux/enforce ]] || { _owl_fails "this system has no SELinux, so $f will stop $verb"; return; } ;;
          esac
          [[ $v == *,* ]] || break; v=${v#*,}
        done ;;
      --update) newer=older ;;
      --update=*) _owl_offers "$f" 'update[=' || return
        if _owl_has '' interactive || _owl_has '' no-clobber || { [[ $verb == mv ]] && _owl_has '' force; }; then
          _owl_release; [[ $release == *" 9."[34] ]] && { why="$cmd ${release##* } mixes up $f with -i, -n and -f"; return; }; fi
        _owl_pick --update "$v" all none none-fail older || return
        newer=${reply[0]}; [[ $newer == all ]] && newer=; [[ $newer == none-fail ]] && { _owl_offers "$f" none-fail || return; } ;;
      --debug) _owl_offers "$f" "$f" || return ;;
      --no-copy) nocopy=1; _owl_offers "$f" "$f" || return ;;
      --exchange) exch=1; _owl_offers "$f" "$f" || return ;;
      --keep-directory-symlink) follow=1; _owl_offers "$f" "$f" || return ;;
      --sparse=*) _owl_pick --sparse "$v" auto always never || return ;;
      --reflink) v=always ;;&
      --reflink=*) _owl_pick --reflink "$v" auto always never || return; v=${reply[0]} ;;&
      --reflink*) [[ $v == always ]] && { why="--reflink works only on some disks, and only cp can find out"; return; } ;;
      --target-directory=*) (( ${#tdir[@]} )) && { _owl_fails "only one -t is allowed"; return; }; tdir=("$v") ;;
      --no-target-directory) alone=1 ;;
    esac
  done
  _owl_backups || return
  [[ $hard && $sym ]] && { _owl_fails "-l and -s do not go together"; return; }
  [[ $newer == none* && ! $keep ]] && keep=--update=$newer newer=
  [[ $keep ]] && newer=
  [[ $bak && ( $keep || $exch ) ]] && { why="a backup with ${keep:---exchange} ends differently in different versions of $verb"; return; }
  if [[ $verb == install ]]; then anew=1 deref=always; elif [[ $verb == mv ]]; then rec=1 deref=never
  elif [[ ! $deref ]]; then deref=always; [[ $rec && ! $hard ]] && deref=never; fi
  (( n > ! ${#tdir[@]} )) || { last=fail; return; }
  src=("${args[@]}")
  if [[ $alone ]]; then
    (( ${#tdir[@]} )) && { _owl_fails "-t and -T do not go together"; return; }
    (( n == 2 )) || { _owl_fails "$verb -T takes two names"; return; }
  fi
  if (( ${#tdir[@]} )); then
    dest=${tdir[0]} into=1; [[ $dest && -d $dest ]] || [[ $lead && $dest && ! -e $dest && ! -L $dest ]] || { _owl_fails "${dest:-an empty name} is not a folder, so $verb will refuse"; return; }
  else
    dest=${args[n-1]}; src=("${args[@]:0:n-1}"); [[ -d $dest && ! $alone ]] && into=1
  fi
  if [[ $strip && ! ( $verb == mv && ${#src[@]} -eq 1 && ${#tdir[@]} -eq 0 && ! $alone ) ]]; then   # mv with two names tries before it strips
    for i in "${!src[@]}"; do s=${src[i]}; s=${s%"${s##*[!/]}"}; src[i]=${s:-${src[i]:0:1}}; done
    if [[ $verb == mv && $alone && $dest == *[!/]*/ ]]; then _owl_release; [[ $release == *" "[1-8].* ]] || dest=${dest%"${dest##*[!/]}"}; fi  # before 9.0 only the source
  fi
  [[ $parents && ! $into ]] && { _owl_fails "--parents needs a folder to copy into"; return; }
  if [[ ! $into && ( ${#src[@]} -gt 1 || $dest == */ || ! $dest ) ]]; then
    if [[ $verb == mv && $bak$exch && $dest == *[!/]*/ ]]; then            # the slash counts only once the old one has been moved aside
      s=; [[ -d ${src[0]} && ! -L ${src[0]%"${src[0]##*[!/]}"} ]] && s=1; f=${dest%"${dest##*[!/]}"}
      [[ $bak && ! $s && -d $f && ! -L $f || $s && -e $f && ! -d $f ]] && { why="$dest ends with a slash, and only one of the two is a folder"; return; }
    fi
    if [[ ${#src[@]} -eq 1 && $dest == *[!/]* && ! -L ${dest%"${dest##*[!/]}"} ]] && [[ -d $dest || -d ${src[0]} && ! -L ${src[0]} && $rec ]]; then dest=${dest%"${dest##*[!/]}"}
    elif [[ -d $dest && $alone && $newer$keep ]]; then why="$dest is a link to a folder, which is not covered yet with $verb -T and -u or -n"; return
    else _owl_fails "${dest:-an empty name} is not a folder, so $verb will refuse"; return; fi
  fi
  if [[ ! $into && ! $lead && $dest == */* && ! -d ${dest%/*}/ ]]; then _owl_fails "there is no folder ${dest%/*}, so $verb will refuse"; return; fi
  if [[ $lead ]]; then                                                   # install -D makes them even when the file is missing
    if [[ $into ]]; then _owl_folders "$dest" || return; elif [[ $dest == */* ]]; then _owl_folders "${dest%/*}" || return; fi
  fi
  if (( ${#src[@]} > 1 )); then
    _owl_once "${src[@]}" "$dest/." || return; real_src=("${keys[@]}"); here=$(builtin pwd -P)
    [[ $bak$parents$hard$sym$exch$newer$hollow || $anew && $verb == cp || $deref == named || $rec && $deref == always ]] && ! _owl_apart && return
  fi
  for s in "${src[@]}"; do
    k=${real_src[at++]} base=
    if [[ $parents && $s == */* ]]; then                                   # cp makes these folders first, whatever comes of the file
      [[ /$s/ == */../* ]] && { why="--parents with .. is not covered yet"; return; }
      _owl_tidy "$s"; f=${s%"${s##*[!/]}"}; [[ $f == */* ]] && f=${f%/*} || f=
      while [[ $f && ! -d $f ]]; do [[ $f == */* ]] && f=${f%/*} || f=; done      # as far as they are there
      _owl_tidy "$f"; _owl_folders "${dest%/}${tidy:+/$tidy}" || { [[ $why ]] && return; continue; }
    fi
    if [[ ! -e $s && ! -L $s ]]; then
      f=$k; while [[ $f == */* ]]; do [[ ${landed[$f]} ]] && { why="$s may be there by then"; return; }; f=${f%/*}; done
      _owl_missing "$s"; continue
    fi
    bare=${s%"${s##*[!/]}"}; [[ $bare ]] || { why="copying or moving $s is not covered yet"; return; }      # without slashes at the end
    case $bare in
      . | .. | */. | */..)
        if [[ $verb == mv ]]; then f=${dest%"${dest##*[!/]}"}${into:+/${bare##*/}}; [[ $inter && $bak && $s -ef $f && $bare != "$f" ]] && { why="$s and $f are the same folder, and it is unclear if mv asks"; return; }; [[ $inter && ( -e $f || -L $f ) && ! $keep && ! $s -ef $f ]] && { asks=1; (( ${#src[@]} > 1 )) && { why="$s may be gone by then"; return; }; }; if [[ $keep && ( $into || -e $dest || -L $dest ) ]]; then _owl_leaves "$dest"; else _owl_fails "mv cannot move $s"; fi; continue; fi
        [[ $rec ]] || { _owl_fails "$s is a folder, so $verb skips it$unasked"; continue; }
        [[ $parents || ${#src[@]} -gt 1 ]] && { why="$s together with other names or --parents is not covered yet"; return; } ;;
      *) base=${bare##*/} ;;
    esac
    if [[ $k ]]; then                                                    # the names before this one have been moved or copied by now
      [[ $odd ]] && ! _owl_plain "$s" "$k" && { why="$s goes through a link or .., and what comes before it may be gone by then"; return; }
      [[ ${above[$k]} ]] && { why="$s overlaps with something that moves first"; return; }
      f=$k; while [[ $f == */* ]]; do
        f=${f%/*}; [[ ${gone[$f]} ]] && { why="$s overlaps with something that moves first"; return; }
        [[ ${landed[$f]} ]] && { why="$s is inside ${landed[$f]}, which changes first"; return; }
      done
    fi
    if [[ $parents ]]; then _owl_tidy "$s"; t=${dest%/}/$tidy; else t=$dest; [[ $into ]] && t=${dest%/}/$base; fi
    dir=; [[ -d $s && ! ( -L $s && ( $deref == never || ! $rec ) ) ]] && dir=1
    if [[ $verb != mv && -d $s && ! $rec && ! ( -L $s && $deref == never ) ]]; then _owl_fails "$s is a folder, so $verb skips it${unasked}"; continue; fi
    if [[ ${seen[$t]} ]]; then                                           # an earlier name already landed here
      f=${seen[$t]}; _owl_once "$s" "$f" || return
      if (( ${#reply[@]} == 1 )) && [[ $verb != install ]]; then
        v=${s%/*} w=${f%/*}; v=${v%"${v##*[!/]}"} w=${w%"${w##*[!/]}"}      # link//x is behind the link too
        [[ $verb == cp && $s != "$f" && -L $bare && ( $s == */ || $f == */ ) ]] && { why="$s is $f again, once as a link and once as what it leads to"; return; }
        [[ $verb == cp && ! $dir && $s != "$f" && ( $s == */* && -L $v || $f == */* && -L $w ) ]] && { why="$s is $f again, through a link"; return; }
        if [[ $verb == cp ]]; then note+=("$s comes up twice, so cp copies it once"); else _owl_fails "$s has moved already, so mv cannot find it"; fi
      elif [[ $compare && ! $dir ]]; then why="$s and $f would both become $t, and what -C does then is not covered yet"; return
      elif [[ $keep && ( $verb == mv || ! $dir ) ]]; then _owl_leaves "$t" "by then"
      elif [[ $dir && -d $f && ! -L $f ]]; then why="two folders would both become $t"; return
      else [[ $inter && ( $verb == mv || ! $dir ) ]] && asks=1; _owl_fails "two sources share the name ${t##*/}, so $verb will refuse the second"; fi
      continue
    fi
    if [[ $verb == mv ]]; then _owl_shift "$s" "$t"; else _owl_put "$s" "$t"; fi || { [[ $why ]] && return; continue; }
    seen[$t]=$s
    [[ $k ]] && landed[${real_src[-1]}/$base]=$t
    if [[ $k && $verb == mv ]]; then
      [[ $dir || -L $bare ]] && odd=1
      for f in "$k" "${real_src[-1]}/$base"; do gone[$f]=1; while [[ $f == */* ]]; do f=${f%/*}; above[${f:-/}]=1; done; done
    fi
  done
  (( left > 1 )) && note+=("$(( left - 1 )) more files stay as they are")
  [[ $asks ]] && note+=("it will ask before overwriting")
}
_owl_tidy() { # path : without /, // and . where they say nothing, into tidy
  local p rest=$1/; tidy=
  while [[ $rest ]]; do p=${rest%%/*} rest=${rest#*/}; [[ $p && $p != . ]] && tidy+=${tidy:+/}$p; done
  return 0
}
_owl_apart() { # have the sources nothing to do with each other, nor with where they land? Then each can be judged on its own
  local i p; local -A at=()
  for i in "${!src[@]}"; do
    p=${src[i]%"${src[i]##*[!/]}"}; [[ $parents ]] || p=${p##*/}
    for p in "${real_src[i]}" "${real_src[-1]}/$p" ${bak:+"${real_src[-1]}/$p$end"}; do [[ ${at[/$p]} ]] && break 2; at[/$p]=1; done
    p=
  done
  [[ $p ]] || for i in "${!at[@]}"; do p=$i; while [[ $p == /*/* ]]; do p=${p%/*}; [[ ${at[$p]} ]] && break 2; done; p=; done
  [[ $p ]] || return 0
  why="names that have to do with each other are not covered yet with these options"; return 1
}
_owl_leaves() { # path [by then] : it stays as it is
  local w=", so $keep leaves it alone"
  if [[ $keep == *fail ]]; then _owl_fails "$1 exists${2:+ $2}, so $verb refuses it"; return; fi
  (( intree && left++ )) || if [[ $newer ]]; then note+=("$1 is not older, so -u leaves it alone"); else note+=("$1 exists${2:+ $2}$w"); fi
  [[ $keep != -n || $last == fail ]] || last=maybe                         # coreutils 9.2 to 9.4 call this an error
}
_owl_older() { # source target : is the target older, so that -u goes on? Two links are compared as links, not as what they lead to
  local a b
  if [[ ( -L $1 && $never ) || ( -L $2 && $lst ) ]] || [[ $mode && $1 -nt $2 && ! $exact ]] && ! _owl_exact "$2"; then
    a=-L b=-L; [[ $never ]] && a=; [[ $lst ]] && b=
    a=$(stat $a -c %.9Y -- "$1" 2>/dev/null) b=$(stat $b -c %.9Y -- "$2" 2>/dev/null)
    [[ $mode && $b == *.000000000 ]] && (( ${a%.*} - ${b%.*} < 3 && ${a%.*} >= ${b%.*} )) && [[ $a != *.000000000 ]] && { why="the disk of $2 may keep less exact times, and then it is not older"; return 1; }
    (( 10#${a/.} > 10#${b/.} ))
  else [[ $1 -nt $2 ]]; fi
}
_owl_exact() { # path : does its disk keep times exactly? One look is enough
  [[ $mode && ! ( -L $1 && $lst ) && ! $link ]] || return
  [[ $(stat -f -c %T -- "$1") == @(ext2/ext3|xfs|btrfs|tmpfs|overlayfs|zfs|f2fs) ]] && exact=1
}
_owl_folders() { # path : makes the folders on the way to it that are missing, and the last one too
  local p=$1 todo=()
  while [[ $p && ! -e $p && ! ${built[$p]} ]]; do
    [[ -L $p ]] && { _owl_fails "$p is a broken link, so $verb cannot make that folder"; return 1; }
    todo=("$p" "${todo[@]}"); [[ $p == */* ]] || break; p=${p%/*}; p=${p%"${p##*[!/]}"}
  done
  [[ $p && -e $p && ! -d $p ]] && { _owl_fails "$p is not a folder, so $verb will refuse"; return 1; }
  for p in "${todo[@]}"; do [[ ${p##*/} == @(.|..) ]] && { why="$1 goes through . or .. in a folder that is not there yet"; return 1; }; make+=("$p"); kind[$p]=d; built[$p]=1; done
  return 0
}

# Backups: bak is simple, numbered, existing or nothing, and end is what a simple one adds to the name.
_owl_backups() {
  local f v= on= given_end=
  for f in "${flags[@]}"; do
    case $f in --backup) on=1 ;; --backup=*) on=1 v=${f#*=} ;; --suffix=*) on=1 given_end=1 end=${f#*=} ;; esac
  done
  [[ $on ]] || return 0
  highest=()
  [[ $v ]] || { _owl_environment VERSION_CONTROL || return; v=${reply[0]}; }
  [[ $given_end ]] || { _owl_environment SIMPLE_BACKUP_SUFFIX || return; end=${reply[0]}; }
  [[ $end && $end != */* ]] || end='~'
  if [[ $v ]]; then _owl_pick --backup "$v" 'none|off' 'simple|never' 'existing|nil' 'numbered|t' || return; bak=${reply[0]#none}
  else bak=existing; fi
}
_owl_backup_name() { # path : the name its old version gets, into bk
  local p=${1%"${1##*[!/]}"} b d=./ f m; b=${p##*/}; [[ $p == */* ]] && d=${p%/*}/
  if [[ $bak != simple && ! ${highest[$d]} ]]; then                         # one look at each folder is enough
    highest[$d]=1
    while IFS= read -r -d '' f; do
      [[ $f =~ ^(.*)\.~([1-9][0-9]*)~$ ]] || continue; b=$d${BASH_REMATCH[1]} f=${BASH_REMATCH[2]}
      (( ${#f} > 17 )) && { why="the numbers of the backups of $b are too long"; return 1; }
      (( f > ${highest[$b]:-0} )) && highest[$b]=$f
    done < <(find "${d/#-/./-}" -mindepth 1 -maxdepth 1 -name '*.~[1-9]*~' -printf '%f\0' 2>/dev/null)
  fi
  m=${highest[$d${p##*/}]:-0}; [[ $bak == simple ]] && m=0
  if (( m )) || [[ $bak == numbered ]]; then bk=$p.~$(( m + 1 ))~; else bk=$p$end; fi
  f=${bk##*/}; (( ${#f} > 60 )) && (( $(LC_ALL=C; printf %s "${#f}") > 255 )) && { why="the name of the backup may be too long"; return 1; }
  return 0
}
_owl_loses_rights() { # Linux takes the setuid and setgid bits away from a file that an ordinary user writes to, and a new file doesn't have them
  local p dropped=0 drops=
  for p in "${over[@]:n[1]}"; do [[ -u $p || -g $p ]] && [[ -f $p && ( -u $p || -x $p ) ]] && { (( dropped++ )) || drops=${p#./}; }; done
  (( dropped )) && _owl_load chmod && _owl_dropped; return 0
}
_owl_release() { [[ $release ]] || read -r release < <(LC_ALL=C command "$cmd" --version 2>/dev/null); } # only for bugs that --help can't know
_owl_backup() { # path : it gets a new name, and what had that name is gone
  _owl_backup_name "$1" || return
  if [[ $bak == simple && $into && $cmd != ln && ! $dest -ef . ]]; then     # a bug that came with 9.1 and went with 9.2
    _owl_release; [[ $release == *" 9.1" ]] && { why="$cmd 9.1 has a bug: it puts $bk into the folder you are in"; return 1; }
  fi
  [[ ! -L $1 && ! -L $bk && $1 -ef $bk ]] && { why="$1 and $bk are one file with two names"; return 1; }
  if [[ -d $bk && ! -L $bk ]]; then
    [[ -d $1 && ! -L $1 ]] && _owl_empty "$bk" || { _owl_fails "$bk is a folder that is in the way of the backup, so $verb will refuse"; return 1; }
  elif [[ -e $bk || -L $bk ]]; then
    [[ -d $1 && ! -L $1 ]] && { _owl_fails "$bk is in the way of the backup, so $verb will refuse"; return 1; }
    over+=("$bk"); swap[$bk]=1
  fi
  back+=("$1" "$bk")
}
_owl_risky() { # is the source itself the file that the backup would replace?
  [[ $bak != numbered && $s == *"${t##*/}$end" && ${s##*/} == "${t##*/}$end" && $s -ef $t$end ]] || return
  _owl_fails "the backup of $t would destroy $s, so $verb will refuse"
}

_owl_shift() { # source target : mv of one thing
  local s=$1 t=$2 bare=${1%"${1##*[!/]}"} there= dir= td= p lst=1 never=1
  [[ -d $s && ! -L $bare ]] && dir=1
  [[ -e $t || -L $t ]] && there=1; [[ -d $t && ! -L $t ]] && td=1
  if [[ $there ]]; then
    [[ $keep ]] && { _owl_leaves "$t"; return 1; }
    _owl_same_move || { [[ $why ]] && return 1; [[ $inter && $s == */ && -L $bare ]] && asks=1; _owl_fails "$s and $t are the same file"; return 1; }
    [[ $s == */ && -L $bare ]] && { why="$s is a link with a slash at the end"; return 1; }
    if [[ $newer && ! $dir ]]; then _owl_older "$s" "$t" || { [[ $why ]] || _owl_leaves "$t"; return 1; }; fi
    [[ $inter ]] && asks=1
  fi
  [[ $s == */ && -L $bare ]] && { why="$s is a link with a slash at the end"; return 1; }
  [[ $exch && ! $there ]] && { _owl_fails "$t does not exist, so there is nothing to exchange"; return 1; }
  if [[ $dir && $there && ! $td && ! $bak$exch ]]; then p="a file"; [[ -L $t ]] && p="a link"; _owl_fails "$t is $p, so mv will refuse to replace it with a folder"; return 1; fi
  [[ ! $dir && $td && ! $bak$exch ]] && { _owl_fails "$t is a folder, so mv will refuse"; return 1; }
  if [[ $there && $bak ]] && _owl_risky; then return 1; fi
  if [[ $dir && ( ! -L $t || ! $there ) ]]; then
    p=$(realpath -m -- "$s"); [[ "$(realpath -m -- "$t")/" == "$p"/* ]] && { _owl_fails "$s cannot go inside itself, so mv will refuse"; return 1; }
  fi
  if [[ $exch && $td ]]; then p=$(realpath -m -- "$t"); [[ "$(realpath -m -- "$bare")/" == "$p"/* ]] && { _owl_fails "$s is inside $t, so they cannot change places"; return 1; }; fi
  [[ $bak && $td && "$(realpath -m -- "$bare")/" == "$(realpath -m -- "$t")"/* ]] && { why="$s is inside $t, and some versions of mv move that aside and then stop"; return 1; }
  [[ $dir && $td && ! $bak$exch ]] && ! _owl_empty "$t" && { _owl_fails "$t already exists and is not empty, so mv will refuse"; return 1; }
  if [[ $nocopy || $exch ]]; then
    p=.; [[ $t == */* ]] && p=${t%/*}/
    [[ "$(stat -c '%d %m' -- "$bare")" == "$(stat -c '%d %m' -- "$p")" ]] || { _owl_fails "$t is on another disk, so mv will refuse"; return 1; }
  fi
  if [[ $exch ]]; then moved+=("$s" "$t" "$t" "$s"); return 0; fi
  if [[ $there && $bak ]]; then _owl_backup "$t" || return; elif [[ $there && ! $td ]]; then over+=("$t"); fi
  moved+=("$s" "$t")
}
_owl_same_move() { # do s and t lead to the same file, and mv stops because of it? It goes on when one of them is only a link to it
  [[ $s -ef $t ]] || { [[ -L $bare && -L $t ]] || return 0; }
  _owl_once "$s" "$t" || return
  (( ${#reply[@]} == 2 )) || return
  if [[ -L $bare && -L $t ]]; then [[ $bak || "$(stat -c %d:%i -- "$bare")" != "$(stat -c %d:%i -- "$t")" ]]
  else [[ $bak || -L $t || -L $bare && ! -d $t && "$(realpath -- "$s")" != "$(realpath -- "$t")" ]]; fi
}

_owl_put() { # source target [inside] : cp or install of one thing. inside is set for what is in a folder that was named
  local s=$1 t=$2 inside=$3 never= link= dir= lst= there= td= new= p d f skip= real
  [[ $deref == never || ( $deref == named && $inside ) ]] && never=1
  [[ -L $s && $never ]] && link=1
  [[ $link || -e $s ]] || { _owl_fails "$s is a broken link, so $verb cannot copy it"; return 1; }
  [[ ! $link && -d $s ]] && dir=1
  [[ $link || ( $dir && ! $follow ) || ( $rec && ! $dir && ! -f $s ) || $hard$sym$bak$anew ]] && lst=1
  if [[ -e $t || ( $lst && -L $t ) ]]; then there=1
  elif [[ -L $t ]]; then
    [[ $force ]] && { why="$t is a broken link"; return 1; }
    _owl_fails "$t is a broken link, so $verb will not write through it"; return 1
  fi
  [[ -d $t && ! ( $lst && -L $t ) ]] && td=1
  if [[ $force && $bak && ! $into && $s == "$t" && -f $t ]]; then _owl_backup_name "$t" || return; _owl_allow_copy "$s" "$bk"; return; fi
  if [[ $compare && $there ]]; then
    _owl_identical "$s" "$t" && { note+=("$t is like $s already, so -C leaves it alone"); return 1; }
    [[ $why ]] && return 1
  fi
  if [[ $there ]]; then
    if [[ $keep && ! $dir ]]; then _owl_leaves "$t"; return 1; fi
    if [[ $keep && $s -ef $t && ! -L $t ]]; then
      (( ${#src[@]} > 1 )) && { why="copying $s onto itself is not covered yet"; return 1; }
      _owl_leaves "$t"; return 1
    fi
    [[ $keep ]] || _owl_same_copy || { [[ $why || $? == 2 ]] && { [[ $why ]] || note+=("$t is $s already"); return 1; }; _owl_fails "$s and $t are the same file"; return 1; }
    if [[ $newer && ! $dir ]]; then _owl_older "$s" "$t" || { [[ $why ]] || _owl_leaves "$t"; return 1; }; fi
    [[ $inter && ! $dir ]] && asks=1
    if [[ $dir && ! $td && ! $bak ]]; then p="a file"; [[ -L $t ]] && p="a link"; _owl_fails "$t is $p, so $verb will refuse"; return 1; fi
    [[ ! $dir && $td ]] && { _owl_fails "$t is a folder, so $verb will refuse"; return 1; }
    [[ $dir && ! $td ]] && { why="putting a folder in the place of a file ends differently in different versions of $verb"; return 1; }
    if [[ $bak && ! $td ]]; then _owl_risky && return 1; new=1
    elif [[ ! $td ]] && [[ $anew || ( ! $hollow && ( $link || $lst && $rec && ! -f $s && $never ) ) ]]; then new=1
    elif [[ $links && ! $hollow && ! $td && ! $sym$hard ]]; then p=.; [[ $t == */* ]] && p=${t%/*}/
      [[ ! -w $t || ! -w $p ]] && (( $(stat -L -c %h -- "$t") > 1 )) && new=1; fi
  fi
  if [[ $dir ]]; then _owl_tree; return; fi
  if [[ $sym ]]; then
    p=.; [[ $t == */* ]] && p=${t%/*}/
    if [[ $s != /* && ! $p -ef . ]]; then
      [[ $anew && $there && ! $bak ]] && del+=("$t")
      (( $(stat -c %h -- "$s") > 1 && ${links:-0} && ( ${#src[@]} > 1 || ${#dir} ) )) && { why="$s has a second name, and what cp -s does with both is not covered yet"; return 1; }
      _owl_fails "-s makes links to a relative name only in this folder, so cp will refuse"; return 1
    fi
  elif [[ $hard ]]; then
    p=.; [[ $t == */* ]] && p=${t%/*}/
    _owl_linkable "$s" "$p" "$never" || return
  fi
  if [[ $sym$hard ]]; then
    [[ $there && ! $new && ! $force ]] && [[ $sym || ! $inter ]] && { _owl_fails "$t exists, and -${sym:+s}${hard:+l} does not replace it without -f"; return 1; }
    new=1
  elif [[ ! $link ]]; then
    [[ -p $s || -S $s ]] && { why="$s is not a normal file"; return 1; }
    [[ $rec && ! -f $s && ! $copy_contents ]] && { why="$s is a device"; return 1; }
    [[ -r $s || $root ]] || { why="you may not read $s"; return 1; }
    if [[ $there && ! $new ]]; then
      [[ -c $t ]] && return 0
      [[ -b $t ]] && warn+=("this writes over the disk $t itself")
      [[ -p $t || -S $t ]] && { why="$t is not a normal file"; return 1; }
      if [[ $force && ! $root && ! -w $t ]]; then                            # cp can't open it, so it deletes it
        [[ -L $t ]] && note+=("$t is a link to a file you may not change, so -f replaces the link")
        new=1
      elif [[ -L $t ]]; then note+=("$t is a link, so the file it points to changes"); t=$(realpath -- "$t"); t=${t#"$PWD"/}; fi
      if [[ $hollow && ! $new ]]; then
        if [[ $mode ]] && [[ $(stat -L -c %a -- "$s") != $(stat -L -c %a -- "$t") ]]; then chg+=("$t"); what="permissions on"; fi
        note+=("$t keeps its text, because of --attributes-only"); return 0
      fi
    fi
  fi
  [[ $sym$link && ( ! $there || $bak ) ]] && kind[$t]=l
  if [[ ! $there ]]; then make+=("$t")
  elif [[ $bak ]]; then _owl_backup "$t" || return; make+=("$t")
  else over+=("$t"); [[ $new ]] && swap[$t]=1; fi
  return 0
}
_owl_allow_copy() { # cp -b -f with one name twice copies the file to the name of its backup
  if [[ -d $2 ]]; then _owl_fails "$2 is a folder, so cp will refuse"; return 1; fi
  [[ -L $2 || $hard$sym ]] && { why="$2 is not covered yet as a backup"; return 1; }
  [[ -r $1 ]] || { why="you may not read $1"; return 1; }
  if [[ -e $2 ]]; then over+=("$2"); else make+=("$2"); fi
}
_owl_linkable() { # file folder never : may a second name for the file be made there?
  local a b u f=$1; [[ $3 || ! -L $1 ]] || f=$(realpath -- "$1")
  b=$2; while [[ ! -d $b && $b == */* ]]; do b=${b%/*}; done; [[ -d ${b:-/} ]] || b=.
  [[ $mounted ]] || { _owl_load rm && _owl_mounts && mounted=" ${mounts[*]} "; }
  a=.; [[ $f == */* ]] && a=${f%/*}/
  for u in "$a" "${b:-/}"; do [[ ${device[$u]} ]] || device[$u]=$(stat -L -c %d -- "$u"); done     # files of one folder are on one disk
  a=${device[$a]} b=${device[${b:-/}]}
  if [[ $mounted == *"/${f##*/} "* ]]; then a=$(stat -c %d -- "$f"); fi                          # unless one is attached by itself
  if [[ -L $f ]]; then u=$(stat -c %u -- "$f"); elif [[ -O $f ]]; then u=$EUID; else u=; fi
  [[ $a == "$b" ]] || { _owl_anew_fails "$1 is on another disk, so it cannot get a second name there"; return 1; }
  if (( EUID )) && [[ ! $root && $u != "$EUID" ]]; then
    [[ -L $f || ! ( -f $f && -r $f && -w $f ) || -u $f || ( -g $f && -x $f ) ]] && { why="$1 belongs to someone else, and Linux may not let you link to it"; return 1; }
  fi
  return 0
}
_owl_anew_fails() { if [[ $anew && $there && ! $bak ]]; then why=$1; else _owl_fails "$1"; fi; }
_owl_same_copy() { # 0: cp goes on, 1: it stops, because s and t are the same file, 2: there is nothing left to do
  local sl= tl= one=; [[ -L $s ]] && sl=1; [[ -L $t ]] && tl=1
  [[ $s -ef $t || ( $sl && $tl ) ]] || return 0
  _owl_once "$s" "$t" || return 1; (( ${#reply[@]} == 1 )) && one=1
  if [[ ! $link && ! $s -ef $t ]]; then return 0; fi
  [[ $hard && ( ! $tl && ! $link || $link && $one ) ]] && return 2
  [[ $link && $tl ]] && return ${one:-0}
  if [[ $lst && $tl ]]; then [[ $one ]] && { why="$s would be replaced by itself"; return 1; }; return 0; fi
  if [[ $bak ]]; then [[ ! $one && ( ! $sl || $link ) ]]; return; fi
  [[ $anew && ! $sl && ! $one && ! $dir ]] && return 0
  [[ $hard && $link ]] && return 2
  return 1
}
_owl_tree() { # a folder with everything in it. s, t and the rest come from _owl_put
  local walk= x plain= intree=1
  real=$(realpath -m -- "$s"); p=$(realpath -m -- "$t")
  if [[ "$p/" == "$real"/* && ! ( -L $t && ! $td ) ]]; then why="this copies a folder into itself"; return 1; fi
  [[ $never || ( $deref == named && ! $inside ) ]] || walk=-L
  if [[ $td && $real/ == "${p%/}"/* ]]; then x=${real#"${p%/}"/}; [[ -e $s/${x%%/*} || -L $s/${x%%/*} ]] && { why="$s has something in it that lands on the way to $s"; return 1; }; fi
  p=$s; [[ $p == -* ]] && p=./$p
  if [[ $walk ]]; then
    [[ $(find -L "${p/#-/./-}" -xtype l -type d -print -quit 2>/dev/null) ]] && { why="$s has links to other folders in it"; return 1; }
  elif [[ -L ${p%"${p##*[!/]}"} ]]; then p=${p%"${p##*[!/]}"}/; fi            # find goes into the folder behind a link only with a slash
  _owl_under "$p"
  [[ $hard ]] && { f=.; [[ $t == */* ]] && f=${t%/*}/; [[ $(stat -c %d -- "$p") == $(stat -c %d -- "$f") ]] || { why="$s is on another disk, so its files cannot get a second name there"; return 1; }; }
  if [[ $new && $there ]]; then _owl_backup "$t" || return; there= td=; fi
  [[ $keep$bak$sym$hard$anew$hollow || $newer && $mode ]] || plain=1
  if [[ $newer && $mode && ! $keep$bak$sym$hard$anew$hollow && -d $t ]] && _owl_exact "$t/"; then plain=1; fi
  for f in "${found[@]}"; do
    [[ $skip && $f == "$skip"/* ]] && continue
    d=${f#"$p"}; d=${d#"${d%%[!/]*}"} x=${kind[$f]}
    if [[ $d && $x == d && ${copied[$real/$d]} ]]; then                     # cp copies a folder it was given by name only once
      _owl_fails "$f was already copied to ${copied[$real/$d]}, so cp refuses to copy it again"; skip=$f; continue
    fi
    [[ $d ]] && d=${t%/}/$d || d=$t
    if [[ $x == d ]]; then
      [[ -r $f && -x $f || $root ]] || { why="you may not read $f"; return 1; }
      if [[ ! $there || ! -e $d && ! -L $d ]]; then make+=("$d"); kind[$d]=d
      elif [[ ! -d $d || ( -L $d && ! $follow && $d != "$t" ) ]]; then _owl_fails "$d is in the way of a folder, so $verb leaves that out"; skip=$f; fi
    elif [[ $plain && $x == f && -f $d && ! -L $d && ! $f -ef $d && ( ! $links || -w ${d%/*} ) ]] && [[ -w $d && ( -r $f || $root ) ]]; then
      if [[ $newer && ! $f -nt $d ]]; then _owl_leaves "$d"; else over+=("$d") asks=${inter:-$asks}; fi      # the same as _owl_put, only faster
    elif [[ $x == f && $sym$hard && ! -e $d && ! -L $d ]] && { [[ $sym && $f == /* ]] || [[ $hard && -O $f ]]; }; then
      make+=("$d"); [[ $sym ]] && kind[$d]=l
    elif [[ $x == [fl] && ! $sym$hard && ( ! $there || ! -e $d && ! -L $d ) ]]; then    # nothing is in the way
      if [[ $x == l && $walk ]]; then _owl_fails "$f is a broken link, so $verb cannot copy it"; continue; fi
      if [[ $x == l ]]; then kind[$d]=l; elif [[ ! -r $f && ! $root ]]; then why="you may not read $f"; return 1; fi
      make+=("$d")
    else
      [[ $x == l && $sym && ! $never && ! -e $f ]] || [[ $x == [fl] ]] || { why="$f is not a normal file"; return 1; }
      _owl_put "$f" "$d" 1 || { [[ $why ]] && return 1; }
    fi
  done
  copied[$real]=$t
  return 0
}
_owl_mv() {
  needs=folder; local lead= compare= copy_contents= mounted= mounts=()
  _owl_getopt 'b/backup:: f/force i/interactive n/no-clobber S:/suffix: t:/target-directory: T/no-target-directory u/update:: v/verbose Z/context
    /debug /exchange /no-copy /strip-trailing-slashes' "$@" && _owl_place mv
}
_owl_mv_allowed() {
  local p d i
  for (( i = n[4]; i < ${#moved[@]}; i += 2 )); do                       # a folder that changes place must itself be writable
    p=${moved[i]} d=${moved[i+1]}; p=${p%"${p##*[!/]}"} d=${d%"${d##*[!/]}"}; [[ $p == */* ]] || p=./$p; [[ $d == */* ]] || d=./$d
    [[ -d $p && ! -L $p && ! -w $p && ! ${p%/*}/ -ef ${d%/*}/ ]] && { why="you may not move ${p#./}, because it is read-only"; return; }
  done
  _owl_has f force || for p in "${over[@]:n[1]}"; do [[ -w $p ]] || { note+=("$p is read-only, so mv will ask first"); break; }; done
}
END_OF_THIS_PART
cat > "$1/pkill.bash" <<'END_OF_THIS_PART' || return
# pkill: stops programs by their name
# kind: 3
# options: -f, -x, -9, -KILL, -15, -TERM
# declined: another-name, -HUP, -u root, -n, -o, -P 1, -t pts/0, -e, -i, --signal=9, --exact, --full
# folder: true
# examples:
#   $ pkill no-such-program
#   no process matches no-such-program
#   $ pkill -x no-such-program
#   no process matches no-such-program
#   $ pkill -9 no-such-program
#   no process matches no-such-program
#   $ pkill -u root no-such-program
#   no preview: -u is not covered yet
#   $ pkill $(cat name)
#   no preview: $(cat name) is only known once it runs

_owl_pkill() {
  (( $# )) || { last=fail; return; }; _owl_words "$@" || return
  local o=() l f; type -P pgrep >/dev/null || { why="this needs pgrep, from the procps package"; return; }
  for f in "${flags[@]}"; do case $f in -f) o+=(-f) ;; -x) o+=(-x) ;; -9 | -KILL | -TERM | -15) ;; *) why="$f is not covered yet"; return ;; esac; done
  (( ${#args[@]} )) || return; (( ${#args[@]} == 1 )) || { why="more than one name is not covered yet"; return; }
  [[ $cmd == killall ]] && o=(-x)
  readarray -t l < <(pgrep -l "${o[@]}" -- "${args[0]}" 2>/dev/null); l=("${l[@]#* }")
  if (( ${#l[@]} )); then warn+=("stops ${#l[@]} process$( (( ${#l[@]} > 1 )) && echo es): ${l[*]:0:6}"); else _owl_fails "no process matches ${args[0]}"; fi
}
END_OF_THIS_PART
cat > "$1/rm.bash" <<'END_OF_THIS_PART' || return
# rm: deletes files and folders
# kind: 1
# options: -f, -i, -I, -r, -R, -d, -v, --force, --recursive, --interactive, --interactive=always, --interactive=once,
#     --interactive=never, --interactive=no, --recurs, --dir, --verbose, --one-file-system, --preserve-root, --preserve-root=all, --no-preserve-root
# declined: none
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir -p old/empty; echo x > 'my file'; ln -s old link
# examples:
#   $ rm a.log
#   deletes 1 file (10 B): a.log
#   $ rm a.log b.log nofile
#   deletes 2 files (21 B): a.log  b.log
#   nofile does not exist
#   $ rm old
#   old is a folder, so rm skips it without -r
#   $ rm -r old/empty
#   deletes 1 folder: old/empty
#   $ rm -d old
#   old is not empty, so rm refuses it
#   $ rm 'my file'
#   deletes 1 file (2 B): my file
#   $ rm *.txt
#   nothing matches *.txt
#   $ rm -i a.log
#   deletes 1 file (10 B): a.log
#   it will ask before deleting
#   $ rm -rf /
#   this is your entire system
#   rm refuses to delete / itself
#   $ rm -rf $nothing/
#   $nothing is empty here
#   this is your entire system
#   rm refuses to delete / itself
#   $ rm -- -odd
#   -odd does not exist
#   $ rm -r old b.log
#   deletes 1 file and 2 folders (11 B): old  old/empty  b.log
#   $ rm link
#   deletes 1 file (3 B): link
#   $ rm -r link/
#   deletes 1 folder: link/empty
#   link is a link: with a slash at the end, rm empties its folder and keeps the link
#   $ rm old/../a.log
#   deletes 1 file (10 B): old/../a.log
#   $ rm *.log
#   deletes 2 files (21 B): a.log  b.log
#   $ rm -r .
#   rm refuses to delete .
#   $ rm $(ls)
#   no preview: $(ls) is only known once it runs

_owl_rm() {
  _owl_getopt 'd/dir f/force i/ I/ /interactive:: /one-file-system /no-preserve-root /preserve-root:: rR/recursive v/verbose' "$@" || return
  local apart= mounts=() p l here odd= lap= rec= stay= sys=() todo=() ask= force= at=0 keys=() late=() real=(); local -A gone=() dirs=()
  _owl_has '[rR]' recursive && rec=1
  for p in "${flags[@]}"; do                                             # the last of -f, -i and -I decides
    case $p in
      -i | --interactive) ask=all force= ;; -I) ask=once force= ;; --force) ask= force=1 ;;
      --interactive=*)
        _owl_pick --interactive "${p#*=}" 'never|no|none' once 'always|yes' || return
        case ${reply[0]} in never) ask=never ;; once) ask=once force= ;; *) ask=all force= ;; esac ;;
      --preserve-root=*) [[ ${p#*=} == all ]] || { _owl_fails "rm stops with an error: --preserve-root can only be 'all'"; return; }; apart=1 ;;
      --no-preserve-root) [[ "$*" == *--no-preserve-root* ]] || { _owl_fails "rm wants --no-preserve-root written out in full"; return; } ;;
    esac
  done
  (( ${#args[@]} )) || [[ $force ]] || last=fail
  here=$(builtin pwd -P)
  for p in "${args[@]}"; do
    [[ $force && -d $p && ${todo[0]} ]] && late+=("$p")
    if [[ $p =~ ^/+$ ]]; then
      warn+=("this is your entire system") grave+=("this is your entire system")
      if [[ ! $rec ]]; then _owl_fails "$p is a folder, so rm skips it without -r"
      elif [[ "${flags[*]}" =~ .*(--no-preserve-root|--preserve-root) && ${BASH_REMATCH[1]} == --no* ]]; then todo+=("$p")
      else _owl_fails "rm refuses to delete $p itself"; fi
      continue
    fi
    l=${p%"${p##*[!/]}"}
    [[ -d $p && ! $rec && $force && ( $l == @(.|*/.) || ( $p == */ && -L $l ) ) ]] && _owl_has d dir && { why="$p with -d and -f ends differently in different versions of rm"; return; }
    [[ -e $p && $force && $l == *[!./]*/@(.|..) ]] && for l in "${todo[@]}"; do [[ -d $l ]] && { why="$p may be gone by then, and rm refuses it only if it is still there"; return; }; done
    [[ -e $p ]] && case ${p%"${p##*[!/]}"} in . | .. | */. | */..) _owl_fails "rm refuses to delete $p"; continue ;; esac
    if [[ -d $p && ! -L $p ]]; then                                      # link/ too: rm empties its folder and keeps the link
      if [[ $rec ]]; then
        [[ -n $HOME && $p -ef $HOME ]] && { warn+=("this is your whole home folder"); grave+=("this is your whole home folder"); }
        [[ $p =~ ^/+[^/]+/*$ ]] && { sys+=("$p"); top+=("$p"); }
        todo+=("$p")
      elif _owl_has d dir; then if _owl_empties "$p"; then todo+=("$p"); else _owl_fails "$p is not empty, so rm refuses it"; fi
      else _owl_fails "$p is a folder, so rm skips it without -r"; fi
    elif [[ -e $p || -L $p ]]; then todo+=("$p")
    elif [[ ! $force ]]; then _owl_missing "$p"; fi
  done
  if [[ ! $rec && ${late[0]} ]]; then                                    # rm -f link link/: the folder is refused only if it is still there
    for l in "${todo[@]}"; do [[ -d $l || -L $l ]] && odd=1; done
    [[ $odd ]] && { _owl_real "${late[@]}"; for p in "${!late[@]}"; do
      _owl_plain "${late[p]}" "${real[p]}" || { why="${late[p]} goes through a link or .., and what comes before it may be gone by then"; return; }; done; }
    odd=
  fi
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
    at=0; gone=(); for p in "${keys[@]}"; do      # deleted already, so rm reports an error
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
  (( ${#sys[@]} )) && warn+=("includes top-level system folders: ${sys[*]:0:6}")
  (( ${#todo[@]} )) && { [[ $rec ]] || _owl_has d dir; } && { _owl_mounts; (( ${#mounts[@]} )) && { _owl_rm_mounts || return; }; }
  del+=("${found[@]}")
  p=                                                                     # questions come first: only three notes fit on screen
  if [[ $ask == once ]]; then [[ $rec || ${#args[@]} -gt 3 ]] && (( ${#args[@]} )) && p="it will ask once before deleting" asks=1
  elif [[ $ask == all ]] && (( ${#todo[@]} )); then p="it will ask before deleting"; fi
  [[ $p ]] && note=("${note[@]:0:n[6]}" "$p" "${note[@]:n[6]}")
  [[ $names ]] && _owl_has d dir && { why="more than 1500 names are too many to check with -d"; return; }
  [[ $names ]] && { more=1 last=maybe; note+=("these are more than 1500 names, and only the first ones were looked at"); }
  [[ $force || $ask == @(all|never) ]] || asks=${asks:-0}                   # then it still asks about read-only files
}
_owl_mounts() { # where disks and other folders are attached, into mounts
  local p
  while read -r _ _ _ _ p _; do [[ $p != / ]] && { printf -v p %b "$p"; mounts+=("$p"); }; done < /proc/self/mountinfo
} 2>/dev/null
_owl_rm_mounts() { # rm empties a folder where a disk is attached, but the folder itself stays, and so do the ones around it
  local i m p q f dev left=() held=() lost=() skips=() rest old= more_than_one; local -A stays=() bare=()
  _owl_once "${todo[@]}" || return
  for i in "${!todo[@]}"; do
    p=${todo[i]%"${todo[i]##*[!/]}"}; [[ -d ${todo[i]} && ! -L $p && ${todo[i]} =~ [^/] ]] || continue
    for m in "${mounts[@]}"; do
      [[ $m == "${keys[i]}" || $m == "${keys[i]}"/* ]] || continue
      [[ $apart ]] && { why="--preserve-root=all with attached disks is not covered yet"; return 1; }
      rest=${m#"${keys[i]}"} rest=${rest#/} last=fail; f=${todo[i]}; [[ $f == */ ]] || f+=/; q=$f$rest; [[ $rest ]] || q=$p      # as find writes it
      held+=("$q"); [[ -d $q ]] && _owl_empty "$q" && bare[$i/$q]=$rest
      if _owl_has '' one-file-system && [[ $rest && $(stat -c %d -- "$q") != $(stat -c %d -- "$p") ]]; then
        for dev in "${found[@]}"; do [[ $dev == "$q"/* ]] && stays[$dev]=1; done
      elif [[ $rest ]]; then lost+=("$q"); fi
      while [[ $rest ]]; do stays[$f$rest]=1; [[ $rest == */* ]] || break; rest=${rest%/*}; done
      stays[${todo[i]}]=1
    done
  done
  (( ${#bare[@]} )) && { _owl_rm_skips || return; }
  (( ${#stays[@]} )) || return 0
  (( ${#lost[@]} )) && { _owl_list "${lost[@]}"; warn+=("what is on the disk${more_than_one:+s} attached at $f goes too"); }
  _owl_list "${held[@]}"; if [[ $more_than_one ]]; then note+=("disks or folders are attached at $f, so these stay"); else note+=("$f is where a disk or folder is attached, so it stays"); fi
  for f in "${found[@]}"; do [[ ${stays[$f]} ]] || left+=("$f"); done; found=("${left[@]}")
}
_owl_rm_skips() { # before 9.0, rm had a bug: when it can't delete an empty folder, it leaves out the file that comes next
  local release d k was n t
  read -r release < <(LC_ALL=C command rm --version 2>/dev/null); [[ $release == *" "[1-8].* ]] || return 0
  for k in "${!bare[@]}"; do
    i=${k%%/*} q=${k#*/}
    if [[ ! ${bare[$k]} ]]; then
      for (( n = 0; n < ${#args[@]}; n++ )); do [[ ${args[n]} == "${todo[i]}" ]] && break; done; f=${args[n+1]}
      (( n + 1 >= ${#args[@]} )) || [[ -d $f && ! -L $f ]] || { why="this version of rm has a bug: it may leave out $f, because it cannot delete $q"; return 1; }
      continue
    fi
    d=${q%/*}/ was=; [[ $rec ]] || continue
    while IFS=$'\t' read -r -d '' t f; do                                  # in the order in which rm meets them
      if [[ $was ]]; then was=; [[ $t == d ]] || { stays[$d$f]=1; skips+=("$d$f"); }
      elif [[ ${bare[$i/$d$f]+x} ]]; then was=1; fi
    done < <(find "${d/#-/./-}" -mindepth 1 -maxdepth 1 -printf '%y\t%f\0' 2>/dev/null)
  done
  (( ${#skips[@]} )) || return 0
  t=(); for p in "${skips[@]}"; do
    n=0 f=$(realpath -m -- "${p%/*}")/${p##*/}; for d in "${keys[@]}"; do [[ $f == "$d" || $f == "$d"/* ]] && (( n++ )); done
    (( n > 1 )) && { why="$p comes up twice, and this version of rm has a bug and may leave it out"; return 1; }
    [[ $f == /@(dev|proc|sys)/* ]] || t+=("$p")                          # what the kernel puts there is no file to miss
  done
  (( ${#t[@]} )) || return 0
  _owl_list "${t[@]}"; note+=("this version of rm has a bug and leaves out $f, next to an attached disk")
}
_owl_list() { # names : the first three and how many more, into f. The caller's more_than_one says if there are several
  local p l=(); local -A once=(); for p in "$@"; do [[ ${once[$p]} ]] || l+=("$p"); once[$p]=1; done
  printf -v f '%s, ' "${l[@]:0:3}"; f=${f%, }; more_than_one=${l[1]:+1}; (( ${#l[@]} > 3 )) && f+=" and $(( ${#l[@]} - 3 )) more"; return 0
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
  done < <(find "${1/#-/./-}/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null || printf '/\0')
}
_owl_rm_allowed() { # will rm ask about read-only files?
  local p d i ro=()
  for p in "${del[@]:n[0]}"; do
    [[ ${kind[$p]} == l ]] && continue
    [[ ${kind[$p]} == d && ! -r $p ]] && { why="you may not look inside ${p#./}"; return; }
    [[ -w $p ]] || ro+=("${p#./}")
  done
  [[ $asks ]] && (( ${#ro[@]} || more )) || return 0
  if [[ $stdin ]]; then                                                  # rm asks only when its input is a terminal
    _owl_expand "$stdin" || return; [[ ${reply[0]} == /dev/@(tty*|pts/*|stdin|console) ]] || return 0
  fi
  i=$(( ${#ro[@]} - 1 )); d="${ro[0]} is read-only, so rm will ask about it"
  if (( i < 0 )); then d="rm will also ask about read-only files, if there are any among the rest"
  elif (( more )); then d="${ro[0]} and maybe others are read-only, so rm will ask about each"
  elif (( i )); then d="${ro[0]} and $i more are read-only, so rm will ask about each"; fi
  note=("${note[@]:0:n[6]+asks}" "$d" "${note[@]:n[6]+asks}")
}
END_OF_THIS_PART
cat > "$1/rmdir.bash" <<'END_OF_THIS_PART' || return
# rmdir: deletes empty folders
# kind: 1
# options: -p, -v, --ignore-fail-on-non-empty, --parents, --verbose
# declined: --p
# folder: mkdir -p empty a/b/c full 'my folder'; echo x > full/a.log; ln -s empty link
# examples:
#   $ rmdir empty
#   deletes 1 folder: empty
#   $ rmdir 'my folder'
#   deletes 1 folder: my folder
#   $ rmdir a/b/c a/b
#   deletes 2 folders: a/b/c  a/b
#   $ rmdir -p a/b/c
#   deletes 3 folders: a/b/c  a/b  a
#   $ rmdir a
#   a is not empty, so rmdir refuses it
#   $ rmdir full
#   full is not empty, so rmdir refuses it
#   $ rmdir --ignore-fail-on-non-empty full empty
#   deletes 1 folder: empty
#   full is not empty, so it stays
#   $ rmdir full/a.log
#   full/a.log is a file, so rmdir refuses it
#   $ rmdir link
#   link is a link, so rmdir refuses it
#   $ rmdir nofolder
#   nofolder does not exist
#   $ rmdir empty/.
#   rmdir cannot delete empty/.
#   $ rmdir no*
#   nothing matches no*

_owl_rmdir() {
  _owl_getopt '/ignore-fail-on-non-empty p/parents /path v/verbose' "$@" || return
  local p l k here odd keep= parents= mounts=() keys=(); local -A gone=()
  _owl_has '' ignore-fail-on-non-empty && keep=1
  _owl_has '' parents || _owl_has '' path && parents=1
  (( ${#args[@]} )) || { last=fail; return; }
  _owl_load rm && _owl_mounts; here=$(builtin pwd -P)
  for p in "${args[@]}"; do
    while :; do
      l=${p%"${p##*[!/]}"}; [[ $p == /* && ! $l ]] && { _owl_fails "rmdir cannot delete /"; break; }
      [[ -e $p || -L $p ]] || { _owl_missing "$p"; break; }
      [[ -L $l ]] && { _owl_fails "$l is a link, so rmdir refuses it"; break; }
      [[ -d $p ]] || { _owl_fails "$p is a file, so rmdir refuses it"; break; }
      case $l in . | */.) _owl_fails "rmdir cannot delete $p"; break ;; .. | */..) [[ $odd ]] && { why="$p may be gone by then"; return; }; _owl_rmdir_full "$p"; break ;; esac
      _owl_once "$p" || return; k=${keys[0]}
      [[ $odd ]] && ! _owl_plain "$p" "$k" && { why="$p goes through a link or .., and what comes before it may be gone by then"; return; }
      [[ ${gone[$k]} ]] && { _owl_fails "$l is gone by then"; break; }
      [[ " ${mounts[*]} " == *" $k "* ]] && { _owl_fails "$l is where a disk is attached, so rmdir cannot delete it"; break; }
      [[ -r $p || $root ]] || { why="you may not look inside $l"; return; }
      _owl_rmdir_left "$p" "$k" && { _owl_rmdir_full "$l"; break; }
      gone[$k]=1 odd=1 del+=("$l") kind[$l]=d
      [[ $parents && $l == */* ]] || break
      p=${l%/*}; p=${p%"${p##*[!/]}"}; p=${p:-/}
    done
    [[ $why ]] && return
  done
}
_owl_rmdir_left() { # folder key : is anything left in it, once the ones before are gone?
  local f
  while IFS= read -r -d '' f; do [[ ${gone[${2%/}/$f]} ]] || return 0; done < <(find "${1/#-/./-}/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null)
  return 1
}
_owl_rmdir_full() { if [[ $keep ]]; then note+=("$1 is not empty, so it stays"); else _owl_fails "$1 is not empty, so rmdir refuses it"; fi; }
END_OF_THIS_PART
cat > "$1/sed.bash" <<'END_OF_THIS_PART' || return
# sed: changes text, and with -i the files themselves
# kind: 1
# options: -i, -i.bak, -n, -E, -r, -s, -u, -z, -e s/x/y/, --in-place, --in-place=.bak, --expression s/x/y/, --expression=s/x/y/,
#     --quiet, --silent, --regexp-extended, --separate, --unbuffered, --null-data
# declined: -f script, -l 5, -b, --file=script, --line-length=5, --posix, --debug, --follow-symlinks, --sandbox, --binary
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old; printf 'port=80\nhost=old\n' > app.conf
# examples:
#   $ sed -i s/old/new/ app.conf
#   changes 1 line in 1 file: app.conf
#     - host=old
#     + host=new
#   $ sed -i s/GET/PUT/ a.log b.log
#   changes 2 lines in 2 files: a.log b.log
#     - GET / 200
#     + PUT / 200
#   $ sed -i.bak s/old/new/ app.conf
#   creates 1 file: app.conf.bak
#   changes 1 line in 1 file: app.conf
#     - host=old
#     + host=new
#   $ sed -i 1d app.conf
#   changes 1 line in 1 file: app.conf
#     - port=80
#   $ sed -i s/nothing/x/ app.conf
#   $ sed s/old/new/ app.conf
#   $ sed -i s/a/b/ nofile
#   nofile does not exist
#   $ sed -i s/a/b/ old
#   old is not a regular file, so sed stops there
#   $ sed -i s/a app.conf
#   no preview: sed would report an error, or the script touches other files
#   $ sed -i s/GET/PUT/ a.log a.log
#   no preview: a.log comes up twice here
#   $ sed -i 1q a.log b.log
#   no preview: a script with q may stop before the last file

_owl_sed() {
  (( $# )) || { last=fail; return; }; needs=folder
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
END_OF_THIS_PART
cat > "$1/shred.bash" <<'END_OF_THIS_PART' || return
# shred: overwrites files, so that nothing can bring back what was in them
# kind: 1
# options: -f, -n 1, -s 5, -u, -v, -x, -z, --exact, --force, --iterations=1, --random-source=/dev/urandom, --remove, --remove=wipe, --size=5, --verbose, --zero
# declined: --random-source=b.log, -s 0x5
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; ln b.log same.log; mkdir old; ln -s a.log link; echo x > 'my file'; echo x > locked; chmod 400 locked
# examples:
#   $ shred a.log
#   overwrites 1 file (10 B): a.log
#   $ shred -u a.log
#   deletes 1 file (10 B): a.log
#   $ shred -u 'my file'
#   deletes 1 file (2 B): my file
#   $ shred b.log
#   overwrites 1 file (11 B): b.log
#   b.log has other names too, and what is in them is lost as well
#   $ shred -n 0 a.log
#   a.log stays as it is, because there is nothing to write
#   $ shred link
#   overwrites 1 file (10 B): a.log
#   link is a link, so the file it points to is wiped
#   $ shred -u link
#   deletes 1 file (5 B): link
#   overwrites 1 file (10 B): a.log
#   link is a link, so the file it points to is wiped
#   $ shred locked
#   you may not write to locked
#   $ shred -f locked
#   overwrites 1 file (2 B): locked
#   $ shred old
#   old is a folder, so shred refuses it
#   $ shred nofile
#   nofile does not exist
#   $ shred -u a.log a.log
#   deletes 1 file (10 B): a.log
#   a.log is gone by then
#   $ shred *.txt
#   nothing matches *.txt

_owl_shred() {
  _owl_getopt 'f/force n:/iterations: /random-source: /remove:: s:/size: u/ v/verbose x/exact z/zero' "$@" || return
  local f v p t i passes=3 zero= bytes= remove= force= source= many=() real; local -A gone=() done=() names=()
  needs=owner
  for f in "${flags[@]}"; do
    v=${f#*=}
    case $f in
      --force) force=1 ;; --zero) zero=1 ;; -u | --remove) remove=1 ;;
      --iterations=*) [[ $v =~ ^[0-9]{1,9}$ ]] || { _owl_fails "shred -n needs a number"; return; }; passes=$(( 10#$v )) ;;
      --remove=*) _owl_pick --remove "$v" unlink wipe wipesync || return; remove=1 ;;
      --size=*) [[ $v =~ ^[1-9][0-9]{0,17}([cbBkKMGTPE]|[kKMGTPE]i?B)?$|^0$ ]] || { why="the size $v is not covered yet"; return; }; bytes=$v ;;
      --random-source=*)
        [[ $source && $source != "$v" ]] && { _owl_fails "only one --random-source is allowed"; return; }; source=$v ;;
    esac
  done
  (( ${#args[@]} )) || { last=fail; return; }
  if [[ $source && $source != /dev/@(urandom|random|zero) ]]; then
    [[ -e $source ]] || { _owl_fails "$source does not exist"; return; }
    why="$source may be too short"; return
  fi
  (( passes += ${zero:-0} ))
  _owl_once "${args[@]}" || return; local full=("${keys[@]}") reals=() at=-1
  readarray -d '' -t reals < <(realpath -mz -- "${args[@]}" 2>/dev/null)
  (( ${#reals[@]} == ${#args[@]} )) || { why="these names could not be looked up"; return; }
  while IFS=$'\t' read -r -d '' i v p; do names[$p]="$i $v"; done < <(find -L "${args[@]/#-/./-}" -maxdepth 0 -printf '%n\t%s\t%p\0' 2>/dev/null)
  flat=1; _owl_under "${args[@]}"; flat=
  for p in "${args[@]}"; do
    (( at++ )); [[ $p == - ]] && { why="- means the output, and where that goes is not covered yet"; return; }
    [[ -e $p ]] || { [[ -L $p ]] && _owl_fails "$p is a broken link, so shred cannot open it" || _owl_missing "$p"; continue; }
    [[ -d $p ]] && { _owl_fails "$p is a folder, so shred refuses it"; continue; }
    [[ -p $p || -S $p ]] && { _owl_fails "$p is not a normal file, so shred refuses it"; continue; }
    [[ -c $p ]] && { why="$p is a device"; return; }
    t=${full[at]} real=${reals[at]}
    [[ ${gone[$t]} ]] && { _owl_fails "$p is gone by then"; continue; }
    [[ $remove && ${gone[$real]} ]] || [[ ${gone[$real]} ]] && { why="$p leads to something that is gone by then"; return; }
    if [[ ! -w $p && ! $root ]] && (( EUID )); then
      [[ $force && -O $p ]] || { _owl_fails "you may not write to $p"; continue; }
    fi
    [[ -b $p ]] && warn+=("this wipes the whole disk $p")
    f=$p; [[ $p == -* ]] && f=./$p; i=${names[$f]%% *} v=${names[$f]##* }
    if (( passes )) && [[ ${bytes:-$v} != 0 || -b $p ]]; then
      (( i > 1 )) && note+=("$p has other names too, and what is in them is lost as well")
      if [[ ! $remove || -L $p ]] && [[ ! ${done[$real]} ]]; then f=$p; [[ -L $p ]] && { note+=("$p is a link, so the file it points to is wiped"); f=${real#"$PWD"/}; }; over+=("$f"); fi
      done[$real]=1
    elif [[ $remove && $v != 0 && ( -L $p || $i -gt 1 ) ]]; then why="$p has another name that would be emptied"; return
    elif [[ ! $remove ]]; then note+=("$p stays as it is, because there is nothing to write"); fi
    if [[ $remove ]]; then
      del+=("$p"); gone[$t]=1
    fi
  done
  (( ${#gone[@]} )) || return
  many=("${over[@]:n[1]}"); over=("${over[@]:0:n[1]}")                     # what is deleted in the end is not overwritten too
  for p in "${many[@]}"; do t=$p; [[ $p == /* ]] || t=$PWD/$p; [[ ${gone[$t]} ]] || over+=("$p"); done
}
END_OF_THIS_PART
cat > "$1/tar.bash" <<'END_OF_THIS_PART' || return
# tar: packs and unpacks archives. Asks the real tar with -t what is in an archive, and with /dev/null as the archive what it would pack
# kind: 1
# options: -x, -f a.tar, --file=a.tar, --ungzip, --uncompress, -v, -vv, -p, -a, -i, -n, -s, -o, -B, -S, -l, -R, -m, -O, -P, -k, -w, -b 20,
#     -H ustar, -N 2001-01-01, --get, --extract, --verbose, --occurrence=1, --sparse, --sparse-version=1.0, --hole-detection=seek,
#     --check-device, --no-check-device, --level=0, --ignore-failed-read, --seek, --no-seek, --exclude=x, --exclude-backups,
#     --exclude-caches, --exclude-caches-all, --exclude-caches-under, --exclude-ignore=x, --exclude-ignore-recursive=x, --exclude-tag=x,
#     --exclude-tag-all=x, --exclude-tag-under=x, --exclude-vcs, --exclude-vcs-ignores, --exclude-from=/dev/null, -X /dev/null, --anchored,
#     --no-anchored, --ignore-case, --no-ignore-case, --wildcards, --no-wildcards, --wildcards-match-slash, --no-wildcards-match-slash,
#     --null, --no-null, --recursion, --no-recursion, --unquote, --no-unquote, --verbatim-files-from, --no-verbatim-files-from,
#     --add-file=a.log, -C old, --directory=old, --keep-directory-symlink, --keep-newer-files, --keep-old-files, --skip-old-files,
#     --overwrite, --overwrite-dir, --no-overwrite-dir, -U, --unlink-first, --recursive-unlink, --one-top-level, --one-top-level=top,
#     --remove-files, --ignore-command-error, --no-ignore-command-error, --to-stdout, --atime-preserve, --atime-preserve=replace,
#     --delay-directory-restore, --no-delay-directory-restore, --group=x, --owner=x, --owner-map=/dev/null, --group-map=/dev/null,
#     --mode=644, --mtime=2001-01-01, --touch, --no-same-owner, --no-same-permissions, --preserve-permissions, --same-permissions,
#     --numeric-owner, --sort=name, --preserve-order, --same-order, --acls, --no-acls, --selinux, --no-selinux, --xattrs, --no-xattrs,
#     --xattrs-exclude=x, --xattrs-include=x, --force-local, --rmt-command=x, --rsh-command=x, --blocking-factor=20, --read-full-records,
#     --ignore-zeros, --record-size=10240, --format=gnu, --old-archive, --portability, --posix, --pax-option=x=y, --auto-compress,
#     --no-auto-compress, --backup, --backup=numbered, --suffix=.old, --hard-dereference, --dereference, -h, --newer=2001-01-01,
#     --after-date=2001-01-01, --newer-mtime=2001-01-01, --one-file-system, --absolute-names, --strip-components=1, --transform=s/a/b/,
#     --xform=s/a/b/, --checkpoint, --checkpoint=10, --checkpoint-action=dot, --full-time, --index-file=names, --check-links,
#     --quoting-style=c, --quote-chars=x, --no-quote-chars=x, --block-number, --show-omitted-dirs, --show-transformed-names,
#     --show-stored-names, --totals, --utc, --warning=none, --interactive, --confirmation, -?, --help, --usage, --version, --show-defaults,
#     --show-snapshot-field-ranges, --restrict, --clamp-mtime, -V x, --label=x, -z, -j, -J, -Z, --gzip, --gunzip, --bzip2, --xz, --zstd,
#     --lzip, --lzma, --lzop, --compress, -I gzip, --use-compress-program=gzip, -W, --verify, -c, -t, -d, -r, -u, -A, --create, --list,
#     --diff, --compare, --append, --update, --catenate, --concatenate, --delete, --test-label, -T /dev/null, --files-from=/dev/null
# declined: --same-owner, -F ./x.sh, --info-script=./x.sh, --new-volume-script=./x.sh, -L 9, --tape-length=9, -M, --multi-volume,
#     --volno-file=x, -G, -g x, --incremental, --listed-incremental=x, -K a.log, --starting-file=a.log, -I ./x.sh, --to-command=./x.sh,
#     --checkpoint-action=exec=./x.sh
# folder: mkdir -p web/img old; echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; echo '<p>' > web/index.html; echo png > web/img/logo.png; tar cf a.tar a.log b.log; tar czf web.tgz web; echo '<h1>' > web/index.html; echo new > a.log; rm b.log; ln -s old link; echo 1 > 'my file'; echo 2 > -odd; mkdir -p shut/in; echo 1 > shut/in/f; tar cf shut.tar shut; echo 22 > shut/in/f; chmod 555 shut; echo v > v.log; cp v.log v.log.~1~; tar cf num.tar v.log.~1~ v.log; rm v.log.~1~
# examples:
#   $ tar -xf a.tar
#   overwrites 1 file (4 B): a.log
#   creates 1 file: b.log
#   $ tar xf a.tar -C old
#   creates 2 files: old/a.log  old/b.log
#   $ tar xf web.tgz --strip-components=1 -C old
#   creates 2 files and 1 folder: old/img  old/img/logo.png  old/index.html
#   $ tar xzf web.tgz web/img
#   overwrites 1 file (4 B): web/img/logo.png
#   $ tar xf a.tar nofile
#   nofile is not in a.tar
#   $ tar xf a.tar --wildcards '*.log' -C old
#   overwrites 1 file (4 B): a.log
#   creates 1 file: b.log
#   $ tar xkf a.tar
#   creates 1 file: b.log
#   a.log exists, so tar leaves it alone and reports an error
#   $ tar xf a.tar --skip-old-files
#   creates 1 file: b.log
#   a.log exists, so tar leaves it alone
#   $ tar xf num.tar --backup
#   no preview: the archive has backups with numbers in it too, and what --backup does then is not covered yet
#   $ tar xf a.tar --backup
#   overwrites 1 file (4 B): a.log
#   creates 2 files: a.log~  b.log
#   the old one stays as a.log~
#   $ tar xf web.tgz --one-top-level
#   overwrites 2 files (9 B): web/img/logo.png  web/index.html
#   $ tar xf shut.tar --recursive-unlink
#   no preview: you may not change what is in shut
#   $ tar xf a.tar -C nofolder
#   there is no folder nofolder, so tar will stop
#   $ tar xf nofile
#   nofile does not exist
#   $ tar xf *.zip
#   nothing matches *.zip
#   $ tar tf a.tar
#   $ tar xOf a.tar
#   $ tar cf old.tar web
#   creates 1 file: old.tar
#   $ tar czf a.tar web nofile
#   overwrites 1 file (10.2 KB): a.tar
#   nofile does not exist
#   $ tar cf old.tar
#   tar refuses to make an archive of nothing
#   $ tar cf web
#   tar refuses to make an archive of nothing
#   $ tar cf 'new one.tar' 'my file' ./-odd
#   creates 1 file: new one.tar
#   $ tar cf old.tar -odd
#   tar stops with an error: it does only one of -c -d at a time
#   $ tar cf old.tar --exclude='*.png' --remove-files web
#   deletes 1 file (5 B): web/index.html
#   creates 1 file: old.tar
#   web/img is not empty by then, so tar leaves it and reports an error
#   $ tar cf old.tar --remove-files web
#   deletes 2 files and 2 folders (9 B): web/img/logo.png  web/index.html  web  web/img
#   creates 1 file: old.tar
#   $ tar rf a.tar 'my file'
#   changes the end of 1 file (10.2 KB): a.tar
#   $ tar rf web.tgz a.log
#   web.tgz is compressed, and tar cannot change such an archive
#   $ tar f a.tar --delete b.log
#   changes what is in 1 file (10.2 KB): a.tar
#   takes out of it: b.log
#   $ tar Af a.tar web.tgz
#   no preview: web.tgz is not a plain archive, and tar may add rubbish or nothing
#   $ tar xvf a.tar | tail -1
#   overwrites 1 file (4 B): a.log
#   creates 1 file: b.log
#   tar stops halfway if what comes after the | stops reading
#   $ cat a.tar | tar x
#   no preview: the archive comes from somewhere else, so what is in it is only known once it runs
#   $ curl https://example.org/a.tgz | tar xz -C old
#   no preview: the archive comes from somewhere else, so what is in it is only known once it runs
#   $ tar xf a.tar --to-command=./x.sh
#   no preview: --to-command hands every file to another program, and nobody can know in advance what that does
#   $ tar cf box:a.tar web
#   no preview: tar takes box:a.tar for a file on another computer, unless you add --force-local
#   $ sudo tar xf a.tar -C /
#   creates 2 files: /a.log  /b.log

# Every long option of tar 1.34 and 1.35: its name, = when a word follows, =? when one may, and after the : the letter that means the same.
_owl_tar_long='catenate:A concatenate:A create:c delete diff:d compare:d append:r test-label list:t update:u extract:x get:x
check-device listed-incremental=:g incremental:G hole-detection= ignore-failed-read level= no-check-device no-seek seek:n occurrence=? sparse-version= sparse:S
add-file= directory=:C exclude= exclude-backups exclude-caches exclude-caches-all exclude-caches-under exclude-ignore= exclude-ignore-recursive= exclude-tag=
exclude-tag-all= exclude-tag-under= exclude-vcs exclude-vcs-ignores no-null no-recursion no-unquote no-verbatim-files-from null recursion files-from=:T unquote
verbatim-files-from exclude-from=:X anchored ignore-case no-anchored no-ignore-case no-wildcards no-wildcards-match-slash wildcards wildcards-match-slash
keep-directory-symlink keep-newer-files keep-old-files:k no-overwrite-dir one-top-level=? overwrite overwrite-dir recursive-unlink remove-files skip-old-files
unlink-first:U verify:W ignore-command-error no-ignore-command-error to-stdout:O to-command= atime-preserve=? clamp-mtime delay-directory-restore group= group-map=
mode= mtime= touch:m no-delay-directory-restore no-same-owner no-same-permissions numeric-owner owner= owner-map= preserve-permissions:p same-permissions:p same-owner
sort= preserve-order:s same-order:s acls no-acls no-selinux no-xattrs selinux xattrs xattrs-exclude= xattrs-include= force-local file=:f info-script=:F
new-volume-script=:F tape-length=:L multi-volume:M rmt-command= rsh-command= volno-file= blocking-factor=:b read-full-records:B ignore-zeros:i record-size= format=:H
old-archive portability:old-archive pax-option= posix label=:V auto-compress:a use-compress-program=:I bzip2:j xz:J lzip lzma lzop no-auto-compress zstd gzip:z
gunzip:z ungzip:z compress:Z uncompress:Z backup=? hard-dereference dereference:h starting-file=:K newer-mtime= newer=:N after-date=:N one-file-system
absolute-names:P suffix= strip-components= transform= xform=:transform checkpoint=? checkpoint-action= full-time index-file= check-links:l no-quote-chars=
quote-chars= quoting-style= block-number:R show-defaults show-omitted-dirs show-snapshot-field-ranges show-transformed-names show-stored-names:show-transformed-names
totals=? utc verbose:v warning= interactive:w confirmation:w help restrict usage version'

_owl_tar() {
  (( $# )) || { last=fail; return; }
  # job is what it does and f the archive. pass goes on to the real tar when we ask it for a list, and check holds what it should only look at
  local all=() pass=() check=() names=() job= jobs= f= files=0 dir=. named= many= picky= moves=0 late= newer= i=0 w o k v first bundle err=
  local old= olds= nodirs= keep= unlink= backup= suffix= back= zip= zips= auto= prog= index= snap= incr= remove= ask= out= verify= perm= deref= touch= here= label= top= owner= loud= delay=
  for w in "$@"; do _owl_expand "$w" || return; all+=("${reply[@]}"); done
  if [[ " ${words[*]}" == *" "@(TAR_OPTIONS|TAPE|SIMPLE_BACKUP_SUFFIX|VERSION_CONTROL)=* || ${TAR_OPTIONS@a} == *x* && $TAR_OPTIONS ]]; then
    why="tar also takes options from a variable here"; return
  fi
  while (( i < ${#all[@]} )); do
    w=${all[i++]} first=
    if [[ $w == -- ]]; then
      for w in "${all[@]:i}"; do _owl_tar_name "$w"; done; break
    elif [[ $w == --* ]]; then
      _owl_tar_known "${w%%=*}" || { why="${w%%=*} is not covered yet"; return; }
      v=; [[ $w == *=* ]] && v=${w#*=}
      if [[ $w == *=* && $o != *=* ]]; then _owl_fails "tar stops with an error: ${w%%=*} takes no value"; return
      elif [[ $w != *=* && $o == *= ]]; then _owl_tar_next || return; fi
      _owl_tar_takes "${k:-${o%%=*}}"; [[ $why || $job == none ]] && break
    elif [[ $w == -?* || $i == 1 ]]; then                                   # letters. In the first word they need no dash, and then their values come after it
      [[ $w == -* ]] || first=1; bundle=${w#-}
      while [[ $bundle ]]; do
        k=${bundle:0:1} bundle=${bundle:1} v=
        case $k in
          [gCTXfFLbHVIKN]) if [[ ! $first && $bundle ]]; then v=$bundle bundle=; else _owl_tar_next || return; fi ;;
          [AcdrtuxGnSkUWOmpsMBiajJzZhPlRvwo?]) ;;
          *) why="-$k is not covered yet"; return ;;
        esac
        _owl_tar_takes "$k"; [[ $why || $job == none ]] && break 2
      done
    else _owl_tar_name "$w"; fi
  done
  [[ $why ]] && return; args=()
  if (( ${#check[@]} )) && ! w=$(_owl_tar_ask "${check[@]}" --version 2>&1 >/dev/null </dev/null); then
    _owl_tar_says "${w%%$'\n'*}"; _owl_fails "tar stops with an error: $err"; return
  fi
  if [[ $jobs == *' '*' '* ]]; then w="it does only one of$jobs at a time"
  elif [[ $zips == *' '*' '* ]]; then w="only one of$zips is possible"
  elif [[ $olds == *' '*' '* ]]; then w="only one of$olds is possible"
  elif [[ $job == none ]]; then return                                      # --help or --version
  elif [[ ! $job ]]; then w="it needs to know what to do, such as -x or -c"
  elif (( files > 1 )); then w="it takes only one archive, but -f comes $files times"
  elif [[ $snap && $newer ]]; then w="-g and $newer do not go together"
  elif _owl_tar_has --clamp-mtime && ! _owl_tar_has "--mtime=*"; then w="--clamp-mtime needs --mtime"
  elif [[ ! $named || $job != @(x|t|d|delete) ]] && _owl_tar_has "--occurrence*"; then w="--occurrence needs names, and -x, -t, -d or --delete"
  elif [[ $top ]] && _owl_tar_has -P; then w="--one-top-level and -P do not go together"
  elif [[ $top == '?' ]] && ! _owl_tar_top; then w="--one-top-level needs a name here"
  elif [[ $verify && $job == [xtd] ]]; then w="-W is only for writing an archive"
  elif [[ $zips && $job == @(A|r|u|delete) ]]; then w="it cannot change a compressed archive"
  elif [[ $job == [Aru] && ( $f == - || $files == 0 && ! $TAPE ) ]]; then w="it needs -f and the name of an archive"
  else w=; fi
  [[ $w && $index ]] && { why="tar stops with an error, but may write $index first"; return; }
  [[ $w ]] && { _owl_fails "tar stops with an error: $w"; return; }
  [[ $job != [td] ]] && _owl_tar_has "-K*" && { why="not every tar does the same with -K here"; return; }
  [[ $top && ( $job != [xt] || $named && ( $moves == 0 || $late ) ) ]] && { why="not every tar does the same with --one-top-level here"; return; }
  (( files )) || { f=-; [[ ${TAPE@a} == *x* && $TAPE ]] && f=$TAPE; }
  [[ $unlink ]] && old=unlink; [[ $out ]] && backup=
  [[ ! $here && ${f%%/*} == ?*:* ]] && { why="tar takes $f for a file on another computer, unless you add --force-local"; return; }
  [[ $incr && $job != [ctd] ]] && { why="an incremental archive is only covered with -c"; return; }
  if [[ $backup ]]; then
    [[ $suffix ]] || suffix=${SIMPLE_BACKUP_SUFFIX:-'~'}; [[ $backup == '?' ]] && backup=${VERSION_CONTROL:-existing}
    case $backup in
      none | off) backup= ;; t | numbered) backup=numbered ;; nil | existing) backup=existing ;; never | simple) backup=simple ;;
      *) why="--backup=$backup is not covered yet"; return ;;
    esac
    [[ $suffix == */* ]] && { why="a suffix with a / in it is not covered yet"; return; }
  fi
  case $job in
    x) _owl_tar_unpack ;;
    c | r | u) _owl_tar_pack ;;
    A | delete) _owl_tar_change ;;
    t) _owl_tar_read ;;
    *) args=("$f"); [[ $job == d && $snap && ! -e $snap ]] && { _owl_tar_out "$snap" || return; }; last=maybe ;;                                           # only reads, and may find a difference
  esac
  [[ $loud && $sep == '|'* && ! $why && $job == @(x|c|r|u) && $last != fail ]] && note+=('tar stops halfway if what comes after the | stops reading')
  [[ $index && ! $why && $job != none ]] || return 0
  for w in "$f" "${make[@]:n[2]}" "${over[@]:n[1]}" "${del[@]:n[0]}"; do
    [[ ${w#./} == "${index#./}" || $w -ef $index ]] && { why="tar would also write its list of names to $index"; return; }
  done
  _owl_tar_out "$index" || why=${why:-"tar cannot write $index, so it may stop"}
  return 0
}
_owl_tar_has() { # pattern : is such an option in pass? A file there stands behind --add-file=, so its name can't be taken for one
  local p; for p in "${pass[@]}"; do [[ $p == $1 ]] && return; done; return 1
}
_owl_tar_top() { # --one-top-level without a name : top becomes that of the archive without its ending
  top=${f%"${f##*[!/]}"}; top=${top##*/}
  case ${top##*.} in
    gz | Z | bz2 | lz | lzma | lzo | xz | zst) top=${top%.*}; [[ $top == ?*.tar ]] && top=${top%.tar} ;;
    tar | tgz | taz | taZ | tbz | tbz2 | tz2 | tlz | txz | tzst) top=${top%.*} ;;
    *) return 1 ;;
  esac
  [[ $top ]]
}
_owl_tar_known() { # --name : o becomes its entry and k its letter. A beginning is enough when only one option starts with it
  local e n=${1#--} hit=; o= k=
  for e in $_owl_tar_long; do
    [[ ${e%%[=:]*} == "$n" ]] && { hit=$e; break; }
    [[ $e == "$n"* ]] || continue
    if [[ ! $hit ]]; then hit=$e; elif [[ ${hit##*:} != "${e##*:}" && ${hit%=*} != "${e##*:}" ]]; then hit=-; fi
  done
  [[ $hit && $hit != - ]] || return
  o=${hit%%:*}; [[ $hit == *:* ]] && k=${hit#*:}; return 0
}
_owl_tar_next() { # v becomes the word after an option
  (( i < ${#all[@]} )) || { _owl_fails "tar needs one more word after $w"; return 1; }
  v=${all[i++]}
}
_owl_tar_name() { # a file to pack or unpack. --add-file means the same, and also works for a name that starts with a dash
  pass+=("--add-file=$1") names+=("$1"); [[ $named && $named != "$dir" ]] && many=1; named=$dir
}
_owl_tar_file() { # a file tar reads names or patterns from
  if [[ $1 == - || -e $1 && ! -f $1 && ! $1 -ef /dev/null ]]; then why="tar reads names from ${1/#-/its input} here, and those are only known once it runs"; fi
}
_owl_tar_takes() { # option : notes what it means. v is its value
  case $1 in
    A | c | d | r | t | u | x | delete | test-label) k=-$1; [[ $1 == ??* ]] && k=--$1; [[ "$jobs " == *" $k "* ]] || jobs+=" $k"; job=$1 ;;
    \? | help | usage | version | show-defaults | show-snapshot-field-ranges) job=none ;;
    f) f=$v; (( files++ )) ;;
    C) [[ $v ]] || { why="-C without a name is not covered yet"; return; }
      if [[ $v == /* || $dir == . ]]; then dir=$v; else dir=${dir%/}/$v; fi; (( moves++ )); [[ $named ]] && late=1; pass+=("--directory=$v") ;;    # each -C starts from the one before it
    add-file) _owl_tar_name "$v" ;;
    T) _owl_tar_file "$v"; [[ $named && $named != "$dir" ]] && many=1; named=$dir picky=-T pass+=("--files-from=$v")
      [[ -r $v ]] && LC_ALL=C command grep -aqE '^[[:space:]]*(-|\\)' -- "$v" && why="options inside $v are not covered yet" ;;
    X) _owl_tar_file "$v"; picky=-X pass+=("--exclude-from=$v") ;;
    k) _owl_tar_old -k keep ;; U) _owl_tar_old -U unlink ;; overwrite-dir) _owl_tar_old "--$1" ;; no-overwrite-dir) _owl_tar_old "--$1"; nodirs=1 ;;
    overwrite) _owl_tar_old "--$1" overwrite ;; skip-old-files) _owl_tar_old "--$1" skip ;; keep-newer-files) _owl_tar_old "--$1" keep-newer ;;
    recursive-unlink) unlink=1 ;; keep-directory-symlink) keep=1 ;;
    z) _owl_tar_zip gzip -z ;; j) _owl_tar_zip bzip2 -j ;; J) _owl_tar_zip xz -J ;; Z) _owl_tar_zip compress -Z ;;
    lzip | lzma | lzop | zstd) _owl_tar_zip "$1" "--$1" ;;
    I) _owl_tar_zip "$v" -I                                                 # only what we know, with options that can't name a file: to read an archive, we start it too
      [[ $v =~ ^(gzip|pigz|bzip2|pbzip2|lbzip2|xz|pixz|zstd|zstdmt|lzip|plzip|lzma|lzop|lz4|compress)(\ +(-[0-9dkqveT]+|--(long|fast|threads|adapt|ultra|best|extreme|rsyncable|decompress)(=[0-9]+)?))*$ ]] ||
        why="-I runs ${v:-another program}, and nobody can know in advance what that does" ;;
    a) auto=1 ;; no-auto-compress) auto= ;;
    backup) backup=${v:-${backup:-?}} ;; suffix) suffix=$v backup=${backup:-?} ;;
    g) snap=$v incr=1 ;; G) incr=1 ;;
    F | L | M | volno-file) why="an archive in several parts is not covered yet" ;;
    to-command) out="--to-command hands every file to another program, and nobody can know in advance what that does" ;;
    checkpoint-action) if [[ $v == exec* ]]; then why="--checkpoint-action runs another program"; else check+=("--$1=$v"); fi ;;
    index-file) index=$v ;; remove-files) remove=1 ;; w) ask=1 ;; O) out=1 ;; W) verify=1 ;; m) touch=1 ;;
    p) perm=1 ;; no-same-permissions) perm=0 ;; force-local) here=1 ;; h) deref=1 pass+=(-h) ;;
    owner-map | group-map) _owl_tar_file "$v"; check+=("--$1=$v") ;;
    atime-preserve | checkpoint | totals | quoting-style | warning | level) check+=("--$1${v:+=$v}") ;;
    K | N | H | V | b) [[ $v ]] || { why="an empty word after -$1 is not covered yet"; return; }
      pass+=("-$1$v"); [[ $1 == K ]] || check+=("-$1$v"); [[ $1 == N ]] && newer=-N; [[ $1 == [KN] ]] && picky=-$1; [[ $1 == V ]] && label=1 ;;
    exclude* | strip-components | transform | newer-mtime | occurrence) picky=--$1 pass+=("--$1${v:+=$v}"); [[ $1 == newer-mtime ]] && newer=--$1; [[ $1 == exclude* ]] || check+=("--$1${v:+=$v}") ;;
    one-top-level) picky=--$1 top=${v:-?}; [[ $v == [./]* || $v == *//* || /$v/ == */@(.|..)/* ]] && why="--$1=$v is not covered yet" ;;
    sort | hole-detection | sparse-version | mode | owner | group | mtime | pax-option | record-size | xattrs-*) pass+=("--$1=$v") check+=("--$1=$v") ;;
    v) loud=1 ;; delay-directory-restore) delay=1 ;; no-delay-directory-restore) delay= ;;
    same-owner) why="--same-owner is not covered yet" ;; no-same-owner) owner=0 ;;
    s | S | i | n | B | o | P) [[ $1 == o ]] && owner=0; pass+=("-$1") ;;
    null | no-null | unquote | no-unquote | *verbatim-files-from | *recursion | *anchored | *ignore-case | *wildcards* | one-file-system | clamp-mtime | old-archive | \
      posix | acls | selinux | xattrs | no-acls | no-selinux | no-xattrs | numeric-owner | no-seek | ignore-failed-read | hard-dereference) pass+=("--$1") ;;
  esac                                                                      # the others change only what it prints, or dates and owners
}
_owl_tar_old() { old=$2; [[ "$olds " == *" $1 "* ]] || olds+=" $1"; }       # what happens to a file that is in the way
_owl_tar_zip() { [[ $zips && $prog == "$1" ]] || zips+=" $2"; prog=$1 zip=$2; [[ $2 == -I ]] && zip+=$1; return 0; }
_owl_tar_ask() { # options... : the real tar. Its messages are in English, its letters are yours, and no variable gives it more options
  TAR_OPTIONS='' LC_CTYPE=${LC_ALL:-${LC_CTYPE:-$LANG}} LC_ALL='' LC_MESSAGES=C LANGUAGE='' TZ=UTC0 command tar "$@"
}
_owl_tar_says() { err=${1#*tar: }; err=${err//[\"\']/}; err=${err%"${err##*[! ]}"}; }    # a message from tar, without its name and without quotes
_owl_tar_lines() { # options... : a list from tar into nm, ty, lk, mt, md and ow. ended says how that went: ok, fail, usage, or part when there are too many
  local m own s d t rest n l; nm=() ty=() lk=() mt=() md=() ow=() says=() ended=part bad= fatal= up= denied=
  while read -r m own s d t rest; do
    case $m in
      =*) [[ $ended == usage ]] || { ended=fail; [[ $m == =0 ]] && ended=ok; }; break ;;
      [-dlhcbpCsDVM][-r][-w]*)
        [[ $m == V* ]] && continue
        (( ${#nm[@]} >= BASHOWL_LIMIT )) && break
        n=${rest#\"}; n=${n%\"}
        case $m in
          d*) if [[ $n == '"/' ]]; then n=; elif [[ $n == *\"/ ]]; then n=${n%\"/}/; fi ;;
          [lh]*) if [[ $m == l* ]]; then l=${n#*\" -> \"} n=${n%%\" -> \"*}; else l=${n#*\" link to \"} n=${n%%\" link to \"*}; fi
            [[ $l == *\\* ]] && printf -v l -- "${l//%/%%}"; lk[${#nm[@]}]=$l ;;
        esac
        [[ $n == *\\* ]] && printf -v n -- "${n//%/%%}"
        [[ $old == keep-newer ]] && { [[ $t == *.* ]] || t+=.; t+=000000000; mt[${#nm[@]}]="$d ${t:0:18}"; }
        nm+=("$n") ty+=("${m:0:1}") md+=("${m:1:9}") ow+=("$own") ;;
      *) m="$m $own $s $d $t $rest"
        case $m in
          ' '*) ;;
          "Try "*--help*) ended=usage ;;
          *"Error is not recoverable"*) fatal=1 ;;
          *"Removing leading "*) [[ $m == *..* ]] && up=1 ;;
          *"Exiting with failure"* | *"Record size ="* | *"lone zero block"* | *"Use --wildcards"* | *"time stamp"* | *"unknown extended header"* | *"Substituting "* | *"Treating date"* | \
            *"socket ignored"* | *"These options are positional"* | *"Terminating zero"*) ;;
          *"Pattern matching"*) says+=("without --wildcards, tar takes * and ? as they are") ;;
          *"has no effect"*) _owl_tar_says "$m"; says+=("$err after the last name, and tar reports an error") ;;
          *": Not found in archive"*) _owl_tar_says "${m%: Not found*}"; says+=("$err is not in ${f/#-/the archive}") ;;
          *": Cannot stat: No such file"* | *": Cannot open: No such file"*) _owl_tar_says "${m%: Cannot *}"
            if [[ $err == *[*?[]* ]]; then says+=("nothing matches $err"); else says+=("$err does not exist"); fi ;;
          *": Cannot "*": Permission denied"*) denied=1; [[ $root ]] || { _owl_tar_says "${m%: Cannot *}"; says+=("you may not read $err"); } ;;
          *) _owl_tar_says "$m"; bad=1 says+=("tar reports: $err") ;;
        esac ;;
    esac
  done < <(_owl_tar_ask "$@" 2>&1 <"${from:-/dev/null}"; printf '\n=%s\n' $?)
  err=
}
_owl_tar_out() { # file : tar writes all of it anew. Fails when it can't
  local p=$1 d=.
  if [[ -d $p ]]; then _owl_fails "$p is a folder, so tar cannot write to it"; return 1; fi
  [[ -L $p ]] && { p=$(realpath -m -- "$p"); p=${p#"$PWD"/}; }
  [[ $p == */* ]] && d=${p%/*} && d=${d:-/}
  if [[ -b $p ]]; then w=($(lsblk -dno SIZE,MODEL -- "$p" 2>/dev/null)); warn+=("writes over the disk $p (${w[*]:-size unknown})")
  elif [[ -c $p || -p $p ]]; then :
  elif [[ -e $p ]]; then [[ -w $p || $root ]] || { _owl_fails "you may not change $p, so tar will stop"; return 1; }; over+=("$p")
  elif [[ ! -d $d ]]; then _owl_fails "there is no folder $d, so tar will stop"; return 1
  elif [[ ! ( -w $d && -x $d || $root ) ]]; then _owl_fails "you may not put a file in $d, so tar will stop"; return 1
  else make+=("$p"); fi
}

_owl_tar_read() { # -t only reads. Whether it ends with an error matters only when more comes after it
  local nm ty lk mt md ow says ended bad fatal up denied from= q u=()
  args=("$f") last=unknown; [[ $sep == @('&&'|'||') ]] || return
  if [[ $f == - || -e $f && ! -f $f && ! -d $f ]]; then last=maybe; return; fi
  for q in "${pass[@]}"; do [[ $q == --directory=* ]] && last=maybe || u+=("$q"); done; [[ $last == maybe ]] && return
  _owl_tar_lines -tv --quoting-style=c --file="$f" --force-local ${zip:+"$zip"} "${u[@]}"
  case $ended in ok) last=ok ;; part) ;; *) last=fail; note+=("${says[@]:0:2}") ;; esac
}

# ---- Packing: asks tar what it would pack, with /dev/null as the archive, where it reads no files and writes nothing ------

_owl_tar_pack() {
  local nm ty lk mt md ow says ended bad fatal up denied from= j p q c there=1 to=$f mark left=
  args=("$f"); [[ $f == - ]] && args=()
  if [[ $job == c ]]; then
    [[ $named ]] || { _owl_fails "tar refuses to make an archive of nothing"; job=none; return; }
    if [[ $auto && $f != - ]]; then
      case ${f##*.} in
        gz | tgz | taz) prog=gzip ;; Z | taZ) prog=compress ;; bz2 | tbz | tbz2 | tz2) prog=bzip2 ;; lz) prog=lzip ;; lzma | tlz) prog=lzma ;; xz | txz) prog=xz ;; lzo) prog=lzop ;; zst | tzst) prog=zstd ;;
      esac
    fi
    [[ $verify && $zips ]] && { _owl_fails "tar stops with an error: -W does not work with a compressed archive"; job=none; return; }
    [[ $verify && $prog ]] && { why="-W with -a is not covered yet"; return; }
    if [[ $f == - ]]; then
      for (( j = 0; j < ${#redir[@]}; j += 2 )); do [[ ${redir[j]} == '>'* ]] && to=${redir[j+1]}; done
      if [[ $to == - && $sep != '|'* ]]; then _owl_fails "tar does not write an archive to the screen; it needs -f and a name"; return; fi
      [[ $to != - ]] && _owl_expand "$to" && to=${reply[0]}; why=
    fi
  else
    [[ $label ]] && { why="-V when changing an archive is not covered yet"; return; }
    [[ $remove && $job == u ]] && { why="--remove-files with -u is not covered yet"; return; }
    _owl_tar_there; there=$?; (( there > 1 )) && return
  fi
  if [[ $job != c ]]; then
    _owl_tar_order; p=; for q in "${pass[@]}"; do [[ $q == --files-from=* && -r ${q#*=} ]] && p=$(<"${q#*=}"); done 2>/dev/null
    [[ "${names[*]}$p" == *[*?[\\]* ]] && { why="not every tar takes a name with * ? [ or \\ in it here"; return; }    # Fedora's looks for it in the archive
  fi
  [[ -e $f ]] || for p in "${names[@]}"; do [[ $(realpath -ms -- "$p") == "$(realpath -ms -- "$f")" ]] && { why="$f is also among the files it packs"; return; }; done
  if [[ $named ]]; then
    _owl_tar_lines -cvv --full-time --quoting-style=c --file=/dev/null --force-local ${incr:+-G} "${pass[@]}"
    if [[ $ended == usage ]]; then _owl_fails "tar stops with an error: ${says[0]#tar reports: }"; job=none; return; fi
    [[ $verify && $ended != ok ]] && { why="-W is not covered yet when something goes wrong: ${says[0]}"; return; }
    [[ $fatal && $job != c ]] && { why="tar will stop halfway: ${says[0]}"; return; }
  else nm=() says=() ended=ok; fi
  if [[ $job == c && $f != - ]]; then
    if [[ $backup && ( -f $f || -L $f ) ]]; then
      q=.; [[ $f == */* ]] && q=${f%/*}/; [[ -w $q && -x $q || $root ]] || { why="you may not change what is in ${q%/}"; return; }
      _owl_tar_aside "$f" || return; over+=("$f")
    else _owl_tar_out "$f" || {
      if [[ $prog && $remove ]]; then why="tar cannot write $f, and --remove-files may delete the files all the same"
      elif [[ $prog && ( $snap || $ask ) ]]; then why="$f: ${note[-1]}"; fi; return; }
    fi
  elif [[ $job != c ]] && (( there )); then _owl_tar_out "$f" || return       # makes a new one
  elif [[ $job != c ]] && (( ${#nm[@]} )); then chg+=("$f"); what='the end of'; [[ $job == u ]] && note+=("-u adds only files that are newer than their copy in it"); fi
  if [[ $snap ]]; then
    [[ $late || $moves -gt 1 ]] && { why="-g with a -C between the names is not covered yet"; return; }
    [[ -f $snap && -s $snap && "$(head -c 8 -- "$snap" | tr -d '\0')" != 'GNU tar-' ]] && { why="$snap is not a list that tar made for -g"; return; }
    _owl_tar_out "$snap" || { [[ $why ]] || why="tar cannot write $snap"; return; }
  fi
  note+=("${says[@]:0:2}")
  [[ $left ]] && note+=("$left has no effect after the last name, and tar reports an error")
  case $ended in fail) last=fail; [[ $root && $denied && ! $says ]] && last=unknown ;; part) last=unknown ;; esac; [[ $left ]] && last=fail
  if [[ $prog && $ask ]] && ! type -P -- "${prog%% *}" >/dev/null; then why="${prog%% *} is not installed, so tar will stop"; return; fi
  if [[ $prog && ! $fatal ]] && ! type -P -- "${prog%% *}" >/dev/null; then
    note+=("${prog%% *} is not installed, so tar will stop"); last=fail; [[ $remove ]] && why="--remove-files without ${prog%% *} is not covered yet"; return
  fi
  c=$named; if [[ ! $c || $c == . ]]; then c=; else c=${c%/}/; fi
  mark=.; [[ $to == */* ]] && mark=${to%/*}/
  for (( j = 0; j < ${#nm[@]}; j++ )); do
    p=${nm[j]}; [[ $p == /* ]] || p=$c$p
    case ${ty[j]} in
      -) if [[ ! $root && -e $p && ! -r $p ]]; then
          [[ $job == u ]] && { why="you may not read $p, and only tar knows if it has to"; return; }
          md[j]=; if [[ $many ]]; then last=maybe; else note+=("you may not read $p, so it will be missing"); _owl_tar_has --ignore-failed-read || last=fail; fi
        elif [[ $to != - && $p -ef $to ]]; then
          [[ $back ]] && { why="$to is also among the files it packs"; return; }; [[ $prog && $last != fail ]] && last=maybe
        fi ;;
      d) [[ $prog || $index ]] && [[ $last != fail && $to != - && $p -ef $mark ]] && last=maybe ;;     # it may see its own archive grow, and call that an error
    esac
  done
  [[ ( $index || $verify ) && $last != fail ]] && last=maybe                # -W compares afterwards, and may find a difference
  [[ $remove ]] && { _owl_tar_remove; [[ $why ]] && return; }
  [[ $ask && $nm$says ]] && note=("${note[@]:0:n[6]}" "it will ask about each file first" "${note[@]:n[6]}")
}
_owl_tar_order() { # -r and -u read all options before the first name, and -c takes each one only for the names after it
  local p first=() rest=() tail=()
  for p in "${pass[@]}"; do
    case $p in
      --add-file=* | --files-from=*) rest+=("${tail[@]}" "$p"); tail=() left= ;;
      --directory=*) tail+=("$p"); left=-C ;;
      --exclude* | --*anchored | --*ignore-case | --*wildcards* | --recursion | --no-recursion) first+=("$p"); left=${p%%=*} ;;
      --null | --no-null | --*unquote | --*verbatim-files-from) tail+=("$p"); left=$p ;;
      *) rest+=("$p") ;;
    esac
  done
  pass=("${first[@]}" "${rest[@]}"); left=${left/#--exclude-from/-X}; [[ $job == u ]] || left=
}
_owl_tar_there() { # may it change the archive f? 0: yes, 1: there is none, so it makes one, 2: no
  local x
  if [[ -d $f ]]; then _owl_fails "$f is a folder, not an archive"; return 2; fi
  [[ -e $f ]] || return 1
  [[ -f $f ]] || { why="$f is not a plain file"; return 2; }
  [[ -r $f && -w $f || $root ]] || { _owl_fails "you may not change $f, so tar will stop"; return 2; }
  [[ -r $f ]] || { why="you may not read $f, so I cannot look inside"; return 2; }
  [[ -s $f ]] || return 0
  x=$(od -An -tx1 -j257 -N5 -- "$f"); [[ $x == ' 75 73 74 61 72' ]] && return
  x=$(od -An -tx1 -N6 -- "$f"); x=${x// /}
  case $x in 1f8b* | 1f9d* | 425a68* | fd377a585a00 | 28b52ffd* | 4c5a4950* | 5d0000* | 894c5a4f*) _owl_fails "$f is compressed, and tar cannot change such an archive"; return 2 ;; esac
  why="$f does not look like an archive"; return 2
}
_owl_tar_aside() { # file : it gets another name before a new one takes its place. b becomes that name
  local x d=. y=0 z e; b=$1$suffix; [[ $1 == */* ]] && d=${1%/*}/
  if [[ $backup != simple ]]; then
    [[ $job == x && "/${nm[*]}" == *.~[0-9]*~* ]] && { why="the archive has backups with numbers in it too, and what --backup does then is not covered yet"; return 1; }
    while IFS= read -r -d '' x; do
      [[ $x == "${1##*/}".~+([0-9])~ ]] || continue
      z=${x%\~} z=${z##*\~}; (( 10#$z > y )) && y=$(( 10#$z ))
    done < <(find "$d" -mindepth 1 -maxdepth 1 -name '*~' -printf '%f\0' 2>/dev/null)
    [[ $backup == numbered || $y -gt 0 ]] && b=$1.~$(( y + 1 ))~
  fi
  [[ -d $b ]] && { why="$b is a folder"; return 1; }
  [[ $back ]] || note+=("the old one stays as $b"); back=1
  [[ $job == x ]] && return
  if [[ -e $b || -L $b ]]; then over+=("$b"); else make+=("$b"); fi
}
_owl_tar_remove() { # --remove-files : what it packed goes away, and folders too when nothing is left in them
  local -A taken=() stay=(); local j p q x folders=() files=() left=
  [[ $many ]] && { why="--remove-files from more than one folder is not covered yet"; return; }
  [[ $deref || $fatal || $ask || $ended == part && $prog ]] && { why="--remove-files is not covered yet here"; return; }
  [[ $ended == part ]] && more=1
  for (( j = 0; j < ${#nm[@]}; j++ )); do
    p=${nm[j]}; [[ $p == /* ]] || p=$c$p
    while [[ $p == *//* ]]; do p=${p//\/\//\/}; done; while [[ $p == ./?* ]]; do p=${p#./}; done; while [[ $p == */./* ]]; do p=${p//\/.\//\/}; done; p=${p%/}
    [[ /$p/ == */@(.|..)/* || ! $p ]] && { why="--remove-files with . or .. in a name is not covered yet"; return; }
    if [[ -e $p && ! -L $p && $p -ef $to ]]; then [[ $prog ]] && { why="$to is also among the files it packs"; return; }; continue; fi
    [[ ${taken[$p]} && ${ty[j]} == d ]] && { why="--remove-files with the same folder twice is not covered yet"; return; }
    [[ ${md[j]} && ! ${taken[$p]} ]] || continue
    taken[$p]=1 x=.; [[ $p == */* ]] && x=${p%/*} && x=${x:-/}
    [[ -w $x && -x $x || $root ]] || { why="you may not change what is in $x"; return; }
    while [[ $x == ?*/* && ! -L $x ]]; do x=${x%/*}; done; [[ -L $x ]] && { why="--remove-files through the link $x is not covered yet"; return; }
    if [[ ${ty[j]} == d ]]; then folders+=("$p") kind[$p]=d; else files+=("$p"); fi
  done
  if (( ${#folders[@]} )); then
    [[ $incr ]] && { why="-g and --remove-files with a folder are not covered yet"; return; }
    for p in "${folders[@]}"; do
      [[ $p -ef $mark ]] || continue
      [[ $prog ]] && { why="the new archive would be in $p, which --remove-files deletes"; return; }
      [[ -e $to ]] || stay[$p]=1 left=$p
    done
    while IFS= read -r -d '' x; do
      x=${x#./}; [[ ${taken[$x]} ]] && continue
      left=${left:-${x%/*}}; while [[ $x == ?*/* ]]; do x=${x%/*}; stay[$x]=1; done
    done < <(find "${folders[@]/#-/./-}" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)
    for p in "${!stay[@]}"; do x=$p; while [[ $x == ?*/* ]]; do x=${x%/*}; stay[$x]=1; done; done
    for p in "${folders[@]}"; do [[ ${stay[$p]} ]] || files+=("$p"); done
    [[ $left ]] && _owl_fails "$left is not empty by then, so tar leaves it and reports an error"
  fi
  _owl_once "${files[@]}" && del+=("${reply[@]}"); args+=("${files[@]}")
}
_owl_tar_change() { # -A and --delete
  local nm ty lk mt md ow says ended bad fatal up denied from= there p good=0
  args=("$f")
  [[ $moves != 0 || $picky || $label ]] && { why="${picky:-$([[ $label ]] && echo -V || echo -C)} with$jobs is not covered yet"; return; }
  if [[ $f == - ]]; then
    args=(); [[ $stdin ]] || { _owl_fails "tar needs -f and the name of an archive"; return; }
    last=maybe; return
  fi
  _owl_tar_there; there=$?; (( there > 1 )) && return; [[ $verify ]] && last=maybe    # -W compares with the files there are now
  (( there )) && { _owl_tar_out "$f" || return; }
  if [[ $job == A ]]; then
    for p in "${names[@]}"; do
      if [[ -d $p ]]; then why="$p is a folder, not an archive"; return
      elif [[ ! -e $p ]]; then _owl_missing "$p"
      elif [[ ! -r $p && ! $root ]]; then _owl_fails "you may not read $p"
      elif [[ $p -ef $f ]]; then why="adding an archive to itself is not covered yet"; return
      elif [[ $(od -An -tx1 -j257 -N5 -- "$p" 2>/dev/null) != ' 75 73 74 61 72' ]]; then why="$p is not a plain archive, and tar may add rubbish or nothing"; return
      else good=1; fi
    done
    (( good && ! there )) && { chg+=("$f"); what='the end of'; }
    [[ $ask && $names ]] && note=("${note[@]:0:n[6]}" "it will ask about each archive first" "${note[@]:n[6]}")
  elif (( there )); then last=fail
  elif (( ${#names[@]} )); then
    _owl_tar_lines -tv --full-time --quoting-style=c --file="$f" --force-local "${pass[@]}"
    [[ $up || $bad || $ended == usage ]] && { why="tar reports a problem with $f: ${says[0]#tar reports: }"; return; }
    note+=("${says[@]:0:2}"); [[ $ended == ok ]] || last=fail; (( ${#nm[@]} )) || return
    [[ $ended == part ]] && last=unknown
    chg+=("$f") what='what is in'; p=${nm[*]:0:4}; (( ${#nm[@]} > 4 )) && p+=" and $(( ${#nm[@]} - 4 )) more"; note+=("takes out of it: $p")
  fi
}

# ---- Unpacking: asks tar for the list, and follows in order what it would do with each name ------------------------------

_owl_tar_unpack() {
  local nm ty lk mt md ow says ended bad fatal up denied from= c real= root_=$root j q P T left= saw= umask_ order=() shut=() u=() b d was= list=()
  local -A at=() new=() gone=() had=() fresh=() kids=() when=() masks=() wrote=()
  (( EUID )) || root_=1; needs=folder args=("$f")
  [[ $out && $out != 1 ]] && { why=$out; return; }
  [[ $many ]] && { why="unpacking into more than one folder at once is not covered yet"; return; }
  dir=${named:-$dir}
  if [[ $f == - ]]; then
    [[ $stdin ]] || { _owl_fails "tar needs -f and the name of an archive"; return; }
    _owl_expand "$stdin" || return; from=${reply[0]} args=("$from")
    [[ -f $from ]] || { [[ $out ]] || why="the archive comes from somewhere else, so what is in it is only known once it runs"; last=unknown; return; }
  elif [[ -d $f ]]; then _owl_fails "$f is a folder, not an archive"; return
  elif [[ ! -e $f ]]; then _owl_missing "$f"; return
  elif [[ ! -f $f ]]; then why="$f is not a plain file, so what is in it is only known once it runs"; return; fi
  [[ -r ${from:-$f} ]] || { if [[ $root ]]; then why="you may not read ${from:-$f}, so I cannot look inside"; else _owl_fails "you may not read ${from:-$f}"; fi; return; }
  for q in "${pass[@]}"; do
    [[ $q == --directory=* ]] || u+=("$q"); done                            # where it goes doesn't change what is in the list
  list=(-tv --full-time --quoting-style=c --show-transformed-names --file="$f" --force-local ${zip:+"$zip"} "${u[@]}"); u=()
  _owl_tar_lines "${list[@]}"
  if (( ! ${#nm[@]} )) && [[ $ended != ok ]]; then
    note+=("${says[@]:0:2}"); (( ${#says[@]} )) || note+=("tar stops with an error"); last=fail; return
  fi
  [[ $up ]] && { why="the archive has unusual paths in it"; return; }
  [[ $bad ]] && { why="${f/#-/the archive} may be damaged: ${says[0]#tar reports: }"; return; }
  note+=("${says[@]:0:2}"); case $ended in fail) last=fail ;; part) more=1 last=unknown ;; esac
  if [[ $out ]] || (( ! ${#nm[@]} )); then [[ -d $dir && -x $dir || $last == fail ]] || last=maybe; return; fi    # only some tars then look for the folder
  [[ -d $dir ]] || { _owl_fails "there is no folder $dir, so tar will stop"; return; }
  [[ -x $dir ]] || { why="you may not look inside $dir"; return; }
  if [[ $dir == . ]]; then c=; else c=${dir%/}/; fi
  at=([/]=$c [//]=/) umask_=$(umask)
  if [[ $old == keep-newer ]]; then
    for q in "${nm[@]}"; do [[ -e $c$q || -L $c$q ]] && u+=("$c$q"); done
    j=0; (( ${#u[@]} )) && while read -r q; do when[${u[j++]}]=${q:0:29}; done < <(TZ=UTC0 stat -c %y -- "${u[@]}" 2>/dev/null)
  fi
  q=; [[ ! $backup && ! $top && ! $old ]] && q=1
  for (( j = 0; j < ${#nm[@]}; j++ )); do
    b=${nm[j]}; d=${b%/*} P=${at[/$d]}                                      # most are plain files in the same folder as the one before. This is _owl_tar_put for those, and takes a third of the time
    if [[ $q && $d == "$was" && ${ty[j]} == - && $P && $P != '!' && ! $shut ]]; then
      b=$P${b##*/}
      if [[ $b != */ && $b != */.. && $b != */. && ! ${new[$b]+x} && ! ${gone[$b]} && ! -L $b && ! -d $b ]]; then
        if [[ ! ${fresh[/$P]} && -e $b ]]; then gone[$b]=1 had[$b]=f; else kids[/$P]=1; fi
        order+=("$b") new[$b]=f; continue
      fi
    fi
    _owl_tar_put "${nm[j]}" "${ty[j]}"; [[ $why ]] && return
    was=; [[ ${nm[j]} == */* && ${ty[j]} != d ]] && was=$d
  done
  for q in "${order[@]}"; do                                                # what was there before, and what is there now?
    T=${new[$q]}; [[ $T ]] || continue
    if [[ ! ${had[$q]} ]]; then if [[ ! ${gone[$q]} ]]; then make+=("$q"); [[ $T == d ]] && kind[$q]=d; elif [[ $T != d || ${kind[$q]} != d ]]; then over+=("$q"); fi
    elif [[ ${had[$q]} != d || $T != d ]]; then over+=("$q"); fi
  done
  over+=("${!wrote[@]}")
  for q in "${!gone[@]}"; do [[ ${new[$q]} ]] || del+=("$q"); done
  args+=("${make[@]:n[2]}" "${over[@]:n[1]}" "${del[@]:n[0]}")
  (( ${#masks[@]} )) && _owl_tar_folders
  [[ $ask ]] && note=("${note[@]:0:n[6]}" "it will ask about each file first" "${note[@]:n[6]}")
}
_owl_tar_fail() { [[ $err ]] || note+=("$1"); err=1 last=fail; }              # one note is enough: tar goes on with the next name
_owl_tar_in() { # folder : P becomes its real place, with a / at the end. What is missing is made, as tar does. Fails when nothing can go there
  if [[ ${at[/$1]+x} ]]; then P=${at[/$1]}; [[ $P != '!' ]]; return; fi
  local q b=${1##*/} d=; [[ $1 == */* ]] && d=${1%/*} && d=${d:-/}
  _owl_tar_in "$d" || { at[/$1]='!'; return 1; }
  b=$P$b; _owl_tar_is "$b"
  case $T in
    d) ;;
    '') _owl_tar_make "$b" d ;;
    l) [[ ${new[$b]} ]] && { why="the archive makes the link $b and then puts files behind it"; return 1; }
      [[ -e $b ]] || { why="$b is a broken link"; return 1; }
      [[ -d $b ]] || { at[/$1]='!'; return 1; }
      [[ $real ]] || real=$(realpath -- "${c:-.}")                          # one name for each file, also behind a link
      q=$(readlink -- "$b"); d=${P#"$c"}; while [[ $q == ../* || $q == .. ]]; do [[ $d ]] || break; d=${d%/}; [[ $d == */* ]] && d=${d%/*}/ || d=; q=${q:3}; done
      if [[ /$q/ == *//?* || /$q/ == */../* || $(realpath -s -- "${real%/}/$d$q") != "$(realpath -- "$b")" ]]; then
        why="not every tar goes through the link $b"; return 1               # Ubuntu's refuses links that lead out of the folder it unpacks into
      fi
      b=$(realpath -- "$b")/; b=$c${b#"${real%/}"/}; at[/$1]=$b P=$b; return ;;
    *) at[/$1]='!'; return 1 ;;
  esac
  P=$b/ at[/$1]=$b/
}
_owl_tar_is() { # path in P : T says what is there by then: d, l, f, or nothing
  T=${new[$1]}; [[ $T || ${gone[$1]} || ${fresh[/$P]} ]] && return
  if [[ -L $1 ]]; then T=l; elif [[ -d $1 ]]; then T=d; elif [[ -e $1 ]]; then T=f; fi
}
_owl_tar_make() { [[ ${new[$1]+x} ]] || order+=("$1"); new[$1]=$2 kids[/$P]=1; [[ $2 == d ]] && fresh[/$1/]=1; }    # path type
_owl_tar_gone() { # path : what is there goes away
  if [[ ${new[$1]} ]]; then new[$1]=; else gone[$1]=1 had[$1]=$T; fi
  [[ $T == [dl] ]] && at=([/]=$c [//]=/); return 0
}
_owl_tar_bare() { # folder : is it empty by then?
  [[ ${kids[/$1/]} ]] && return 1; [[ ${fresh[/$1/]} ]] && return
  local x; while IFS= read -r -d '' x; do [[ ${gone[$1/$x]} ]] || return 1; done < <(find "${1/#-/./-}/" -mindepth 1 -maxdepth 1 -printf '%f\0' 2>/dev/null)
}
_owl_tar_empty() { # folder : --recursive-unlink deletes all that is in it
  local x; _owl_under "${1%/}/"; (( more )) && { why="there are too many files in $1 to follow"; return 1; }
  [[ $root_ ]] || for x in "${found[@]}"; do
    [[ ${kind[$x]} == d && ! ( -r $x && -w $x && -x $x ) ]] && { [[ -r $x ]] && _owl_empty "$x" || { x=${x%/}; why="you may not change what is in ${x#./}"; return 1; }; }
  done
  for x in "${found[@]:1}"; do [[ $1 == ./* ]] || x=${x#./}; [[ ${new[$x]} ]] || gone[$x]=1; done
}
_owl_tar_put() { # name type : one name from the list. j is its number
  local n=$1 t=$2 d= q m was src
  if [[ $top ]]; then                                                       # everything goes into that folder, except what is in one of the same name
    q=$n; while [[ $q == [./]* ]]; do q=${q:1}; done
    [[ ! $q && $delay ]] && { why="not every tar does the same with --one-top-level and --delay-directory-restore"; return; }
    if [[ $q/ == "$top"/* ]]; then :; elif [[ $q ]]; then n=$top/$n; else n=$top; [[ $t == [dD] ]] || { why="--one-top-level leaves no name for a file in the archive"; return; }; fi
  fi
  [[ $n ]] || return 0                                                      # --strip-components left nothing of it
  if [[ /$n/ == */./* || $n == *//* ]]; then
    while [[ $n == *//* ]]; do n=${n//\/\//\/}; done; while [[ $n == */./* ]]; do n=${n/\/.\//\/}; done; while [[ $n == ./* ]]; do n=${n#./}; done; n=${n%/.}; [[ $n == . ]] && n=
  fi
  case $t in C | s) t=- ;; D) t=d ;; M) why="the archive is one of several parts"; return ;; esac
  [[ $n == ?*/ ]] && { n=${n%/}; [[ $t == - ]] && t=d; }
  [[ /$n/ == */../* || $n == / ]] && { why="the archive has unusual paths in it"; return; }
  if [[ ! $root_ ]]; then                                                   # a folder its owner may not write to closes as soon as tar has left it
    for q in "${shut[@]}"; do
      if [[ $n/ != "$q"/* ]]; then left+="|$q|"; elif [[ $left == *"|$q|"* ]]; then why="tar closes $q before $n gets there"; return; fi
    done
    [[ $t == d && ${md[j]} != ?w[xs]* ]] && { [[ $n ]] || { why="the archive closes the folder it goes into"; return; }; shut+=("$n"); }
  fi
  if [[ ! $n ]]; then                                                       # the folder it unpacks into
    if [[ $unlink ]]; then why="not every tar does the same here: with --recursive-unlink, some first delete all that is in ${c:-this folder}"
    elif [[ $old == @(keep-newer|unlink) ]]; then last=maybe                # not every tar calls this an error
    elif [[ $old != @(keep|skip|unlink) && ! $nodirs ]]; then masks[${c:-.}]=$j; fi
    return
  fi
  [[ $n == */* ]] && d=${n%/*} && d=${d:-/}
  _owl_tar_in "$d" || { [[ $why ]] || _owl_tar_fail "$c$d is not a folder, so nothing can go into it"; return; }
  q=$P${n##*/} was=$P; _owl_tar_is "$q"
  if [[ $backup && $T == [lf] ]]; then
    [[ $t == h || $back && $backup != simple && ${had[$q]} ]] && { why="--backup with a second name for a file is not covered yet"; return; }
    [[ $T == l && $deref ]] && { why="-h with the link $q in the way is not covered yet"; return; }
    _owl_tar_aside "$q" || return
    _owl_tar_gone "$q"; _owl_tar_is "$b"; [[ $T ]] && _owl_tar_gone "$b"; _owl_tar_make "$b" f; T=
  fi
  if [[ $T && $old == unlink ]]; then                                       # -U and --recursive-unlink delete first
    if [[ $T == d ]]; then
      m=${P%/}; m=${m:-${P:+/}}; m=${m:-.}; [[ $root_ || ${fresh[/$P]} || -w $m ]] || { why="you may not change what is in $m"; return; }
      if [[ ! $unlink ]]; then _owl_tar_bare "$q" || { _owl_tar_fail "$q is not empty, so tar cannot delete it first and reports an error"; return; }
      else [[ ${fresh[/$q/]} ]] || _owl_tar_empty "$q" || return; fi
      for m in "${!new[@]}"; do [[ $m == "$q"/* ]] && new[$m]=; done; unset -v 'kids[/$q/]'
    fi
    _owl_tar_gone "$q"; T=
  elif [[ $T == [lf] && $old == keep-newer ]]; then
    m=${when[$q]}; [[ $m ]] || { m=$(TZ=UTC0 stat -c %y -- "$q"); m=${m:0:29}; }
    [[ ${mt[j]} > $m ]] || { [[ $saw ]] || note+=("$q is as new or newer, so tar leaves it alone"); saw=1; return; }
  fi
  if [[ $t == d ]]; then
    case $T in
      '') _owl_tar_make "$q" d ;;
      d) if [[ $old == keep-newer ]]; then _owl_tar_bare "$q" || last=maybe       # tar 1.35 calls this an error
        elif [[ $old != @(keep|skip) && ! ${fresh[/$q/]} && ! $nodirs ]]; then masks[$q]=$j; fi ;;
      *) [[ $old == @(keep|skip) || $T == l && $keep && -d $q ]] && return
        if [[ $T == l && -d $q && ! ${new[$q]} ]]; then
          [[ $deref ]] && { why="-h with the link $q in the way is not covered yet"; return; }
          note+=("$q is a link to a folder, and tar puts a real folder in its place")
        fi
        _owl_tar_gone "$q"; _owl_tar_make "$q" d ;;
    esac
    return
  fi
  if [[ $t == h ]]; then                                                    # a second name for a file that must be there already
    [[ $top ]] && { why="with --one-top-level, tar does not treat second names for a file the same on every system"; return; }
    src=${lk[j]}; while [[ $src == ./* ]]; do src=${src#./}; done; m=$T T=
    [[ /$src/ == */../* ]] && { why="the archive has unusual paths in it"; return; }
    d=; [[ $src == */* ]] && d=${src%/*} && d=${d:-/}
    if [[ ${at[/$d]+x} || -d $c$d ]] && _owl_tar_in "$d"; then src=$P${src##*/}; _owl_tar_is "$src"; fi
    [[ $why ]] && return; P=$was
    [[ $T ]] || { _owl_tar_fail "$n is a second name for $src, which is not there, so tar reports an error"; return; }
    [[ $T == d ]] && { why="$src is a folder"; return; }
    [[ $src == "$q" ]] && return
    [[ $m && ! ${new[$q]} && ! ${new[$src]} && $q -ef $src && ! -L $q && ! -L $src ]] && return
    [[ ${when[$src]} ]] && mt[j]=${when[$src]}; T=$m
  elif [[ $t == [cb] && ! $root_ ]]; then
    [[ $T ]] && why="a device is in the way of $q"; _owl_tar_fail "only root may make the device $q"; return
  fi
  if [[ $T ]]; then
    case $old in
      keep) _owl_tar_fail "$q exists, so tar leaves it alone and reports an error"; return ;;
      skip) [[ $saw ]] || note+=("$q exists, so tar leaves it alone"); saw=1; return ;;
    esac
    if [[ $T == d ]]; then
      if [[ $old == overwrite && $t == - ]] || ! _owl_tar_bare "$q"; then _owl_tar_fail "$q is a folder, so tar cannot put a file there"; return; fi
      for m in "${!new[@]}"; do [[ $m == "$q"/* ]] && new[$m]=; done
    elif [[ $old == overwrite && $t == - ]]; then
      [[ $T == l && $deref ]] && { why="-h with the link $q in the way is not covered yet"; return; }
      if [[ $T == f && ! ${new[$q]} && -f $q ]]; then                        # writes into the file instead of replacing it
        [[ $q -ef ${from:-$f} ]] && { why="tar would write over the archive while it reads it"; return; }
        [[ -w $q || $root_ ]] || { why="you may not change $q"; return; }
        wrote[$q]=1; return
      fi
    fi
    _owl_tar_gone "$q"; unset -v 'wrote[$q]'
  fi
  if [[ $t == l ]]; then _owl_tar_make "$q" l; else _owl_tar_make "$q" f; fi
  if [[ $touch && $t != l ]]; then when[$q]=9; else when[$q]=${mt[j]}; fi
}
_owl_tar_folders() { # it also sets the permissions of folders that were there already, and as root their owner
  local q i=0 m o got own want full= k=("${!masks[@]}") hit=() b=() who=() foreign= id _; local -A us=() gs=()
  if [[ $root_ && $owner != 0 ]] && ! _owl_tar_has --numeric-owner; then   # the archive names people. Where one isn't known here, tar takes the number
    while IFS=: read -r o _ id _; do us[/$o]=$id; done </etc/passwd; while IFS=: read -r o _ id _; do gs[/$o]=$id; done </etc/group
    for q in "${k[@]}"; do
      o=${ow[masks[$q]]}; [[ ${us[/${o%%/*}]} && ${gs[/${o#*/}]} || $b ]] && continue
      while read -r m id; do
        [[ $m == @(passwd|group): && "$id " != *([[:space:]]|files|systemd|compat)?(\#*) ]] && { why="$o may be known elsewhere, and bashowl looks only in /etc"; return; }
      done 2>/dev/null </etc/nsswitch.conf                                  # asking further could need the network
      b=("${ow[@]}"); _owl_tar_lines "${list[@]}" --numeric-owner; [[ ${#ow[@]} == "${#b[@]}" ]] || { why="the archive changed just now"; return; }
    done
    for q in "${k[@]}"; do
      i=${masks[$q]} o=${b[masks[$q]]-${ow[masks[$q]]}} id=${ow[masks[$q]]}
      own=${us[/${o%%/*}]:-${id%%/*}}; who[i]=$own/${gs[/${o#*/}]:-${id#*/}}
    done; i=0
    for q in "${!who[@]}"; do ow[q]=${who[q]}; done
  fi
  [[ $perm == 1 || $root_ && $perm != 0 ]] && full=1
  while read -r got own; do
    q=${k[i++]} m=${md[masks[$q]]} want=0
    for (( o = 0; o < 9; o++ )); do [[ ${m:o:1} == [rwxst] ]] && (( want |= 256 >> o )); done
    if [[ $full ]]; then
      [[ ${m:2:1} == [sS] ]] && (( want |= 2048 )); [[ ${m:5:1} == [sS] ]] && (( want |= 1024 )); [[ ${m:8:1} == [tT] ]] && (( want |= 512 ))
    else (( want = want & ~umask_ | 8#$got & ~511 )); fi
    if (( want != 8#$got )) || [[ $root_ && $owner != 0 && $own != "${ow[masks[$q]]}" ]]; then hit+=("${q%/}"); fi
    [[ ! $root_ && ! -O $q ]] && foreign=$q
  done < <(stat -L -c '%a %u/%g' -- "${k[@]}" 2>/dev/null)
  if [[ $foreign ]]; then _owl_fails "${foreign%/} belongs to someone else, so tar reports an error when it sets its date"
  elif (( ${#hit[@]} )); then
    m="sets new permissions on ${#hit[@]} folder"; (( ${#hit[@]} > 1 )) && m+=s; note+=("$m already there: ${hit[*]:0:4}")
  fi
}
END_OF_THIS_PART
cat > "$1/tee.bash" <<'END_OF_THIS_PART' || return
# tee: writes what it reads into files
# kind: 1
# options: -a, -i, -p, --append, --ignore-interrupts
# declined: --output-error, --output-error=warn
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old
# examples:
#   $ echo hi | tee a.log
#   overwrites 1 file (10 B): a.log
#   $ echo hi | tee c.log
#   creates 1 file: c.log
#   $ echo hi | tee -a a.log
#   changes the end of 1 file (10 B): a.log
#   $ echo hi | tee a.log b.log c.log
#   overwrites 2 files (21 B): a.log  b.log
#   creates 1 file: c.log
#   $ echo hi | tee a.log ./a.log
#   overwrites 1 file (10 B): a.log
#   $ echo hi | tee old
#   old is a folder, so tee skips it
#   $ echo hi | tee nofolder/x
#   there is no folder nofolder, so tee skips it
#   $ echo hi | tee /dev/null
#   $ echo hi | tee
#   $ echo hi | tee --output-error a.log
#   no preview: --output-error is not covered yet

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
END_OF_THIS_PART
cat > "$1/touch.bash" <<'END_OF_THIS_PART' || return
# touch: makes empty files, or sets the time of files that are there
# kind: 1
# options: -a, -c, -f, -h, -m, -d yesterday, -r b.log, -t 202001311200, --no-create, --date=yesterday, --no-dereference,
#     --reference=b.log, --time=atime
# declined: -t 01010101 -t 01010102, -t 202001311200.60
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old closed; ln -s a.log link; ln -s old/new lost; chmod 0 closed
# examples:
#   $ touch a.log
#   changes the time of 1 file (10 B): a.log
#   $ touch new
#   creates 1 file: new
#   $ touch a.log new ./new
#   creates 1 file: new
#   changes the time of 1 file (10 B): a.log
#   $ touch .//new
#   creates 1 file: new
#   $ touch "my file" -- -odd
#   creates 2 files: my file  -odd
#   $ touch -c new a.log
#   changes the time of 1 file (10 B): a.log
#   $ touch link
#   changes the time of 1 file (10 B): a.log
#   $ touch -h link
#   changes the time of 1 file (5 B): link
#   $ touch lost
#   creates 1 file: old/new
#   $ touch old
#   changes the time of 1 folder: old
#   $ touch *.txt
#   creates 1 file: *.txt
#   nothing matches *.txt, so that becomes the name
#   $ touch nofolder/x
#   there is no folder nofolder
#   $ touch a.log/x
#   there is no folder a.log
#   $ touch new/
#   there is no folder new/
#   $ touch -d "next friday" a.log
#   changes the time of 1 file (10 B): a.log
#   $ touch -d soon a.log
#   touch cannot read the time soon
#   $ touch -t 02301200 a.log
#   there is no such time as 02301200
#   $ touch -r nofile a.log
#   nofile does not exist
#   $ touch closed/x
#   no preview: you may not look inside closed
#   $ touch -m /etc/passwd
#   /etc/passwd belongs to someone else, so touch will refuse it
#   $ touch -r a.log a.log

# _owl_target NAME REAL : the file that opening this name would lead to, into f: REAL for a link. Sets fresh when it would be a new file, and
# fails with a note when it can't be. made holds what the same command has made by then.
_owl_target() {
  local d; f=$1 fresh=
  if [[ -L $1 ]]; then f=${2#"$PWD"/}; [[ -L $f ]] && { _owl_fails "$1 is a link that leads in a circle"; return 1; }; fi
  [[ ! -e $f ]] || return 0
  [[ $1 ]] || { _owl_missing "$1"; return 1; }; _owl_hidden "$1" && return 1; _owl_hidden "$f" && return 1
  [[ $f == */ ]] && { _owl_fails "there is no folder $1"; return 1; }
  if [[ $f == */* && ! -d ${f%/*}/ ]]; then _owl_fails "there is no folder ${f%/*}"; return 1; fi
  fresh=1; [[ $1 == *[*?]* ]] && note+=("nothing matches $1, so that becomes the name"); return 0
}
_owl_blocked() { # name : with -c a missing name is fine, but not when a file stands where a folder should be
  local d=$1; while [[ ! -e $d && $d == */* ]]; do d=${d%/*}; done; [[ -e $d && ! -d $d ]] && _owl_fails "$d is not a folder"
}

_owl_touch() {
  needs=checked
  local a f fresh w i=-1 l=() opts both= at= real=() keys=(); local -A val=() made=()
  _owl_all "$@" && _owl_options acd:fhmr:t: 'no-create/c date/d: no-dereference/h reference/r: time/T:' "${reply[@]}" || return
  _owl_twice t || _owl_twice T && return
  (( ${#args[@]} )) || { last=fail; return; }
  if [[ $opts == *T* ]]; then
    w=${val[T]}; case $w in ?*) for a in access/a atime/a use/a modify/m mtime/m; do [[ $a == "$w"* ]] && { opts+=${a#*/}; w=; break; }; done ;; esac
    [[ $w || ! ${val[T]} ]] && { _owl_fails "touch does not know --time=${val[T]}"; return; }
  fi
  if [[ $opts == *t* ]]; then
    [[ $opts == *[dr]* ]] && { _owl_fails "touch takes only one of -t, -d and -r"; return; }
    w=${val[t]}; [[ $w =~ ^([0-9]{8}|[0-9]{10}|[0-9]{12})(\.[0-9]{2})?$ ]] || { _owl_fails "touch cannot read the time $w"; return; }
    a=${BASH_REMATCH[1]} w=${BASH_REMATCH[2]#.}; w=${w:-00}; (( 10#$w > 59 )) && { why="a time with $w seconds is not covered yet"; return; }
    case ${#a} in 8) printf -v a '%(%Y)T%s' -1 "$a" ;; 10) if (( 10#${a:0:2} < 69 )); then a=20$a; else a=19$a; fi ;; esac
    command date -d "${a:0:4}-${a:4:2}-${a:6:2} ${a:8:2}:${a:10:2}:$w" &>/dev/null || { _owl_fails "there is no such time as ${val[t]}"; return; }
  elif [[ $opts == *r* ]]; then
    a=${val[r]}; if [[ $opts == *h* && -L $a ]]; then :; elif [[ ! -e $a ]]; then _owl_missing "$a"; return; elif [[ $opts != *d* ]]; then at=$a; fi
  fi
  [[ $opts == *d* ]] && { command date -d "${val[d]}" &>/dev/null || { _owl_fails "touch cannot read the time ${val[d]:-in an empty word}"; return; }; }
  [[ $opts == *[dtr]* ]] || { [[ $opts == *a* && $opts != *m* || $opts == *m* && $opts != *a* ]] || both=1; }   # both times, to now
  _owl_enough; _owl_real "${args[@]}" || return
  for a in "${args[@]}"; do
    (( i++ )); [[ $a == - ]] && continue                                              # this means the output, mostly the terminal
    if [[ $opts == *h* ]]; then
      f=$a fresh=; [[ -e $a || -L $a ]] || { _owl_hidden "$a" && return; [[ $opts == *c* ]] || _owl_missing "$a"; continue; }
    elif [[ $opts == *c* && ! -e $a ]]; then _owl_hidden "$a" && return; _owl_blocked "$a"; continue
    elif [[ -e $a && ! -L $a ]]; then f=$a fresh=                          # the same as _owl_target says, but faster
    else _owl_target "$a" "${real[i]}" || { [[ $why ]] && return; continue; }; fi
    if [[ $fresh ]]; then [[ ${made[${real[i]}]} ]] || make+=("$f"); made[${real[i]}]=1; continue; fi
    if (( EUID )) && [[ ! $root ]]; then
      if [[ $opts == *h* && -L $f ]]; then w=; [[ $(stat -c %u -- "$f") == "$EUID" ]] && w=1; elif [[ -O $f ]]; then w=1; else w=; [[ $both && -w $f ]] && w=1; fi
      [[ $w ]] || { _owl_fails "$f belongs to someone else, so touch will refuse it"; continue; }
    fi
    if [[ ! -w $f && ! -L $f && ! $sudo ]] && (( ! EUID || 8#$(stat -c %a -- "$f") & 0200 )); then why="$f cannot be changed: its disk is read-only, or the file is locked"; return; fi
    [[ $at && $at -ef $f && $opts != *h* || ${made[${real[i]}]} ]] || l+=("$f")
    [[ $opts == *h* ]] || made[${real[i]}]=1
  done
  [[ $opts == *h* ]] && { _owl_once "${l[@]}" || return; l=("${reply[@]}"); }
  chg+=("${l[@]}") what='the time of'
}
END_OF_THIS_PART
cat > "$1/truncate.bash" <<'END_OF_THIS_PART' || return
# truncate: cuts files off, or makes them longer
# kind: 1
# options: -c, -s 9, -r b.log, --no-create, --size=9, --size=+1K, --reference=b.log
# declined: -o, --io-blocks, -s 99T
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; cp b.log c.log; mkdir old closed; ln -s a.log link; ln -s nowhere lost; echo 1 > 'my file'; cp a.log tool; chmod 4755 tool; chmod 444 c.log; chmod 0 closed
# examples:
#   $ truncate -r b.log a.log
#   changes the length of 1 file (10 B): a.log
#   $ truncate -s 4 a.log
#   cuts 6 B off the end of 1 file: a.log
#   $ truncate -s 0 a.log
#   empties 1 file (10 B): a.log
#   $ truncate -s 4 a.log b.log new
#   creates 1 file: new
#   cuts 13 B off the end of 2 files: a.log  b.log
#   $ truncate -s 1M a.log
#   changes the length of 1 file (10 B): a.log
#   $ truncate -s +5 a.log ./a.log
#   changes the length of 1 file (10 B): a.log
#   $ truncate -s -100 "my file"
#   empties 1 file (2 B): my file
#   $ truncate -s "<10" a.log b.log
#   cuts 1 B off the end of 1 file: b.log
#   $ truncate -s %4 a.log
#   changes the length of 1 file (10 B): a.log
#   $ truncate -s 10 tool
#   tool will no longer run with the rights of its owner or group
#   changes permissions on 1 file (10 B): tool
#   $ truncate -s 0 link
#   empties 1 file (10 B): a.log
#   $ truncate -s 0 lost
#   creates 1 file: nowhere
#   $ truncate -c -s 0 new
#   $ truncate -s 0 old
#   old is a folder, so truncate skips it
#   $ truncate -s 5x a.log
#   5x is not a size, so truncate will refuse
#   $ truncate -s 0 nofolder/x
#   there is no folder nofolder
#   $ truncate -s 0 *.txt
#   creates 1 file: *.txt
#   nothing matches *.txt, so that becomes the name
#   $ truncate -s 0 c.log
#   no preview: you may not change c.log
#   $ truncate -s 0 closed/x
#   no preview: you may not look inside closed
#   $ truncate -s 0

_owl_size() { # a size such as 10, 4K or 2MB into size
  local n m=1 b=1024 u i; [[ $1 =~ ^[[:space:]]*([+-]?)([0-9]*)(([EGKMPQRTYZgkmt])(B|D|iB)?)?$ && ( ${BASH_REMATCH[2]} || ${BASH_REMATCH[4]} && ! ${BASH_REMATCH[1]} ) ]] || return
  n=${BASH_REMATCH[2]:-1} u=${BASH_REMATCH[4]^}; [[ ${BASH_REMATCH[5]} == [BD] ]] && b=1000
  n=${n#"${n%%[!0]*}"}; n=${n:-0}
  (( ${#n} < 16 )) || { why="a size of $1 is not covered yet"; return 1; }
  if [[ $u ]]; then
    i=KMGTPEZYRQ; i=${i%%"$u"*}; (( ${#i} < 4 )) || { why="a size of $1 is not covered yet"; return 1; }
    m=$(( b ** (${#i} + 1) ))
  fi
  (( n <= (1 << 44) / m )) || { why="a size of $1 is not covered yet"; return 1; }   # not every disk can hold files of 16 TB
  size=$(( n * m ))
}
_owl_truncate() {
  _owl_load touch || return
  local w f fresh op= size= base= old new i=-1 j=0 ino opts real=() facts=() there=() keep=() cut=0 human
  local -A val=() now=() first=() name=() drop=(); local order=() m g dropped=0 drops= groups=
  _owl_all "$@" && _owl_options cor:s: 'no-create/c io-blocks/o reference/r: size/s:' "${reply[@]}" || return
  _owl_twice s && return
  [[ $opts == *o* ]] && { why="--io-blocks is not covered yet"; return; }
  [[ $opts == *[rs]* && ${#args[@]} -gt 0 ]] || { last=fail; return; }
  if [[ $opts == *s* ]]; then
    w=${val[s]}; w=${w#"${w%%[![:space:]]*}"}
    case $w in ['<>/%']*) op=${w:0:1} w=${w:1}; w=${w#"${w%%[![:space:]]*}"}; [[ $w == [-+]* ]] && w=! ;; [-+]*) op=${w:0:1} ;; esac
    _owl_size "$w" || { [[ $why ]] || _owl_fails "${val[s]:-an empty word} is not a size, so truncate will refuse"; return; }
    [[ $op == [/%] && $size == 0 ]] && { _owl_fails "truncate cannot divide by 0"; return; }
  fi
  if [[ $opts == *r* ]]; then
    [[ $opts == *s* && ! $op ]] && { _owl_fails "with --reference, truncate needs a size that starts with + - < > / or %"; return; }
    w=${val[r]}; [[ -e $w ]] || { _owl_missing "$w"; return; }; [[ -f $w ]] || { why="$w is not a regular file"; return; }
    base=$(stat -L -c %s -- "$w"); [[ $op ]] || size=$base
  fi
  _owl_enough; _owl_real "${args[@]}" || return
  for w in "${args[@]}"; do [[ -f $w ]] && there+=("$w"); done
  (( ${#there[@]} )) && readarray -t facts < <(stat -L -c '%d:%i %s %a %g' -- "${there[@]}" 2>/dev/null)
  for w in "${args[@]}"; do
    (( i++ )); [[ $opts == *c* && ! -e $w ]] && { _owl_hidden "$w" && return; _owl_blocked "$w"; continue; }
    if [[ -e $w && ! -L $w ]]; then f=$w fresh=; else _owl_target "$w" "${real[i]}" || { [[ $why ]] && return; continue; }; fi
    if [[ $fresh ]]; then ino=${real[i]} old=0
    elif [[ -d $f ]]; then _owl_fails "$f is a folder, so truncate skips it"; continue
    elif [[ ! -f $f ]]; then _owl_fails "$f is not a regular file, so truncate skips it"; continue
    elif [[ ! -w $f && ! $sudo ]]; then why="you may not change $f"; return
    else
      read -r ino old m g <<< "${facts[j++]}"; m=$(( 8#$m ))
      if (( m & 06000 )); then                                            # Linux takes these bits away, even when the length stays the same
        _owl_load chmod || return; w=3; [[ ! $root ]] && (( EUID )) || { _owl_can 4; w=$?; }
        if (( ! w )); then :                                               # but not when root writes, outside some containers
        elif (( m & 04000 || (m & 02010) == 02010 )); then drop[$ino]=1
        elif (( w == 2 )) || { (( w == 3 )) && ! _owl_member "$g"; }; then why="$f belongs to a group you are not in"; return; fi
      fi
    fi
    if [[ ! ${first[$ino]} ]]; then order+=("$ino") name[$ino]=$f first[$ino]=$old; [[ $fresh ]] && first[$ino]=new; fi
    old=${now[$ino]:-$old}; (( ${#base} )) && old=$base
    case $op in
      '') new=$size ;; +) new=$(( old + size )) ;; -) new=$(( old > size ? old - size : 0 )) ;;
      '<') new=$(( old < size ? old : size )) ;; '>') new=$(( old > size ? old : size )) ;;
      /) new=$(( old / size * size )) ;; %) new=$(( (old + size - 1) / size * size )) ;;
    esac
    now[$ino]=$new
  done
  for ino in "${order[@]}"; do
    f=${name[$ino]} new=${now[$ino]} old=${first[$ino]}
    [[ ${drop[$ino]} ]] && { (( dropped++ )) || drops=$f; }
    if [[ $old == new ]]; then make+=("$f")
    elif (( new > old )); then chg+=("$f") what='the length of'; _owl_mark
    elif (( new < old && new )); then keep+=("$f") cut=$(( cut + old - new ))
    elif (( new < old )); then chg+=("$f") what=empties; _owl_mark
    elif [[ ${drop[$ino]} ]]; then chg+=("$f") what='permissions on'; _owl_mark; fi
  done
  (( ${#keep[@]} )) && { _owl_human $cut; chg+=("${keep[@]}") what="cuts $human off the end of"; _owl_mark; }
  (( dropped )) && _owl_dropped
}
END_OF_THIS_PART
cat > "$1/unlink.bash" <<'END_OF_THIS_PART' || return
# unlink: deletes one file
# kind: 1
# options: --help, --version
# declined: none
# folder: echo 'GET / 200' > a.log; echo x > b.log; mkdir old; ln -s old link; ln -s nowhere lost; echo x > 'my file'; echo x > ./-odd
# examples:
#   $ unlink a.log
#   deletes 1 file (10 B): a.log
#   $ unlink 'my file'
#   deletes 1 file (2 B): my file
#   $ unlink link
#   deletes 1 file (3 B): link
#   $ unlink lost
#   deletes 1 file (7 B): lost
#   $ unlink -- -odd
#   deletes 1 file (2 B): -odd
#   $ unlink old
#   old is a folder, so unlink refuses it
#   $ unlink a.log b.log
#   unlink takes only one name
#   $ unlink nofile
#   nofile does not exist
#   $ unlink link/
#   link/ is a folder, so unlink refuses it
#   $ unlink $(ls)
#   no preview: $(ls) is only known once it runs

_owl_unlink() {
  _owl_getopt '' "$@" || return
  local p=${args[0]}
  (( ${#args[@]} )) || { last=fail; return; }
  (( ${#args[@]} == 1 )) || { _owl_fails "unlink takes only one name"; return; }
  if [[ ! -e $p && ! -L $p ]]; then _owl_missing "$p"
  elif [[ -d $p && ! -L $p ]]; then _owl_fails "$p is a folder, so unlink refuses it"
  else flat=1; _owl_under "$p"; flat=; del+=("$p"); fi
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
  mkdir "$1/rules" && file_rules "$1/rules" && file_engine > "$1/engine.bash" && file_loader > "$1/bashowl.bash" || return 1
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
  # Shells that are open notice the new engine.bash, and stop before they mix the old one with new rules.
  rm -rf "$home/.rules.new" && cp -r "$folder/tool/rules" "$home/.rules.new" && rm -rf "$home/rules" &&
    mv "$home/.rules.new" "$home/rules" || fail "Could not write to $home."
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
